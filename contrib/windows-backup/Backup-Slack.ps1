#Requires -Version 5.1
<#
.SYNOPSIS
Runs a deterministic, text-only SlackDump backup with caller-supplied scope.
.DESCRIPTION
No scheduling or organization configuration is embedded here. Requires SlackDump
with the -canvases option, an installed Chrome/Edge browser, and Windows SQLite.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][uri]$WorkspaceUrl,
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    [Parameter(Mandatory=$true)][string]$SlackDumpPath,
    [string[]]$Channels = @(),
    [switch]$AllDms,
    [switch]$AllGroupDms,
    [switch]$Starred,
    [ValidateRange(1,90)][int]$Days = 90,
    [ValidateRange(0,2160)][int]$OverlapHours = 24,
    [string]$BrowserPath,
    [string]$ProfileDirectory,
    [string]$TeamId,
    [string]$SsoButtonText,
    [ValidateRange(15,600)][int]$LoginTimeoutSeconds = 120,
    [ValidateRange(60,21600)][int]$CaptureTimeoutSeconds = 21600,
    [switch]$NoJsonExport,
    [switch]$PlanOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'SlackBrowser.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BackupCore.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'NativeSqlite.psm1') -Force

$now = [DateTime]::UtcNow
$windowEnd = [datetime]::new($now.Ticks - ($now.Ticks % [TimeSpan]::TicksPerSecond), [DateTimeKind]::Utc)
$windowStart = $windowEnd.AddDays(-$Days)
$runId = $windowEnd.ToString('yyyyMMddTHHmmssZ') + '-' + [Guid]::NewGuid().ToString('N').Substring(0,8)
$exitCode = 1
$lock = $null
$runDirectory = $null
$latestResultPath = $null
$report = [ordered]@{
    schema_version=1; run_id=$runId; status='starting'; phase='validation'; process_id=$PID
    started_utc=$now.ToString('o'); window_from_utc=$windowStart.ToString('o'); window_to_utc=$windowEnd.ToString('o')
    files_downloaded=$false; avatars_downloaded=$false; canvases_included=$false
    ai_or_mcp_dependency=$false; error=$null
}

function Save-Progress {
    param([string]$Phase)
    $report.phase = $Phase
    if ($runDirectory) { Write-SbJson (Join-Path $runDirectory 'result.json') $report }
    if ($latestResultPath) { Write-SbJson $latestResultPath $report }
}

function Invoke-Engine {
    param([string[]]$Arguments, [string]$LogName)
    $result = Invoke-SbProcess -FilePath $SlackDumpPath -Arguments $Arguments -WorkingDirectory $OutputDirectory `
        -Environment @{TEMP=$scratch;TMP=$scratch} -TimeoutSeconds $CaptureTimeoutSeconds
    [IO.File]::WriteAllText((Join-Path $runDirectory $LogName), ($result.Stdout + $result.Stderr), [Text.UTF8Encoding]::new($false))
    # Some native commands can print ERROR while returning 0. Treat either signal
    # as failure and verify native session state separately after acquisition.
    if ($result.ExitCode -ne 0 -or ($result.Stdout + $result.Stderr) -match '(?im)^.*\bERROR\b') {
        throw ('SlackDump failed; inspect {0} (exit {1}).' -f $LogName,$result.ExitCode)
    }
    return $result
}

try {
    if ($WorkspaceUrl.Scheme -ne 'https' -or $WorkspaceUrl.DnsSafeHost -notmatch '(^|\.)slack\.com$') {
        throw 'WorkspaceUrl must be the HTTPS URL of the selected Slack workspace or organization.'
    }
    $explicit = @($Channels | ForEach-Object { $_ -split ',' } | Where-Object { $_.Trim() } | ForEach-Object { ConvertTo-SbConversationId $_ } | Sort-Object -Unique)
    if (-not $explicit.Count -and -not $AllDms -and -not $AllGroupDms -and -not $Starred) {
        throw 'Specify -Channels, -AllDms, -AllGroupDms, or -Starred. Empty scope never means the whole workspace.'
    }
    $OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
    $SlackDumpPath = [IO.Path]::GetFullPath($SlackDumpPath)
    if (-not $ProfileDirectory) { $ProfileDirectory = Join-Path $OutputDirectory '.state\browser' }
    $ProfileDirectory = [IO.Path]::GetFullPath($ProfileDirectory)
    # Keep private runtime state out of the shareable source tree, even if the
    # caller accidentally chooses a folder inside its checkout.
    $sourceRoot = $PSScriptRoot
    $cursor = [IO.DirectoryInfo]::new($PSScriptRoot)
    while ($cursor) {
        if (Test-Path -LiteralPath (Join-Path $cursor.FullName '.git')) { $sourceRoot=$cursor.FullName; break }
        $cursor = $cursor.Parent
    }
    foreach ($privatePath in @($OutputDirectory,$ProfileDirectory)) {
        if ($privatePath.Equals($sourceRoot,[StringComparison]::OrdinalIgnoreCase) -or
            $privatePath.StartsWith($sourceRoot.TrimEnd('\') + '\',[StringComparison]::OrdinalIgnoreCase)) {
            throw 'OutputDirectory and ProfileDirectory must be outside the source checkout.'
        }
    }
    $report.workspace_url = $WorkspaceUrl.AbsoluteUri
    $report.selection = [ordered]@{channels=$explicit; all_dms=[bool]$AllDms; all_group_dms=[bool]$AllGroupDms; starred=[bool]$Starred}
    $report.output_directory = $OutputDirectory
    if ($PlanOnly) {
        $report.status='plan_only'; $report.phase='planned'; $exitCode=0
    } else {
        if (-not [IO.File]::Exists($SlackDumpPath)) { throw 'SlackDump executable not found. Supply -SlackDumpPath after building/installing the compatible executable.' }
        $null = [IO.Directory]::CreateDirectory($OutputDirectory)
        $stateDirectory = Join-Path $OutputDirectory '.state'
        $null = [IO.Directory]::CreateDirectory($stateDirectory)
        try { $lock = [IO.File]::Open((Join-Path $stateDirectory 'backup.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch [IO.IOException] { $report.status='already_running'; $exitCode=10; throw 'Another backup is already running for this output directory.' }
        $runDirectory = Join-Path $OutputDirectory ('runs\' + $runId)
        $scratch = Join-Path $runDirectory 'temp'
        $cache = Join-Path $scratch 'auth'
        $null = [IO.Directory]::CreateDirectory($scratch)
        $latestResultPath = Join-Path $OutputDirectory 'latest-result.json'
        $report.status='running'
        Save-Progress 'engine_check'
        $help = Invoke-Engine @('help','archive') 'engine-help.log'
        if (-not (Test-SbCanvasOption $help.Stdout $help.Stderr)) { throw 'This executable lacks -canvases. Build the compatible SlackDump source; stock v4.6.0 cannot enforce Canvas exclusion.' }

        Save-Progress 'authentication'
        $session = Initialize-SbSlackSession -WorkspaceUrl $WorkspaceUrl -ProfileDirectory $ProfileDirectory `
            -CacheDirectory $cache -ScratchDirectory (Join-Path $scratch 'import') -SlackDumpPath $SlackDumpPath `
            -BrowserPath $BrowserPath -TeamId $TeamId -SsoButtonText $SsoButtonText `
            -AllDms:$AllDms -AllGroupDms:$AllGroupDms -Starred:$Starred -LoginTimeoutSeconds $LoginTimeoutSeconds
        $active = @(@($explicit) + @($session.ConversationIds) | Sort-Object -Unique)
        if (-not $active.Count) { throw 'The requested selectors resolved to no conversations. No fallback is permitted.' }
        $report.user=$session.User; $report.team_id=$session.TeamId
        $report.selected_conversations=$active.Count
        $report.discovered_counts=@{dms=$session.DmCount; group_dms=$session.GroupDmCount; starred=$session.StarredCount}
        $archive = Join-Path $OutputDirectory 'archive'
        $database = Join-Path $archive 'slackdump.sqlite'
        $checkpointPath = Join-Path $stateDirectory 'checkpoints.json'
        $checkpoints = @{}
        if ([IO.File]::Exists($checkpointPath)) {
            $saved = [IO.File]::ReadAllText($checkpointPath) | ConvertFrom-Json
            if ($saved.team_id -ne $session.TeamId) { throw 'This output directory belongs to a different workspace.' }
            foreach ($property in $saved.entities.PSObject.Properties) {
                # PowerShell editions differ in automatic JSON date conversion.
                $checkpoints[$property.Name] = if ($property.Value -is [datetime]) {
                    $property.Value.ToUniversalTime().ToString('o')
                } else { [string]$property.Value }
            }
        }
        if ([IO.File]::Exists($database)) {
            $workspace = @(Invoke-SbSqliteRead $database 'SELECT TEAM_ID FROM WORKSPACE ORDER BY ID DESC LIMIT 1')
            if ($workspace.Count -and $workspace[0].TEAM_ID -ne $session.TeamId) { throw 'The existing archive belongs to a different workspace.' }
        }
        Save-Progress 'planning'
        $before = Get-SbArchiveInfo $database (ConvertTo-SbUnixMicroseconds $windowStart)
        $plan = Get-SbEntityPlan -ChannelIds $active -DatabasePath $database -Checkpoints $checkpoints `
            -WindowStart $windowStart -WindowEnd $windowEnd -OverlapHours $OverlapHours
        $planPath = Join-Path $runDirectory 'entities.txt'
        [IO.File]::WriteAllText($planPath, (($plan.Lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
        Write-SbJson (Join-Path $runDirectory 'scope.json') @{channel_ids=$plan.ChannelIds; ranges=$plan.Ranges; pagination_complete=$session.PaginationComplete}
        $mode = if ($before.MessageRows -gt 0) { 'resume' } else { 'archive' }
        $common = @('-files=false','-avatars=false','-canvases=false','-channel-users','-fail-hard',
            '-cache-dir',$cache,'-workspace',$session.Alias,
            ('-enterprise=' + ([bool]$session.EnterpriseId).ToString().ToLowerInvariant()),
            ('-time-from=' + $windowStart.ToString('yyyy-MM-ddTHH:mm:ss')),
            ('-time-to=' + $windowEnd.ToString('yyyy-MM-ddTHH:mm:ss')))
        $arguments = @($mode) + $common
        if ($mode -eq 'archive') { $arguments += @('-legacy=false','-y','-o',$archive) }
        else {
            # Disable implicit old-thread dispatch. Every known approved thread is
            # added explicitly with a clamped range in the plan, including on retry.
            $arguments += @('-refresh=false','-threads=false','-lookback=PT0S',$archive)
        }
        $arguments += '@' + $planPath
        $report.mode=$mode
        Save-Progress 'capture'
        $null = Invoke-Engine $arguments 'capture.log'
        Save-Progress 'verification'
        $capture = Test-SbCapture $database $before.SessionId $mode $windowStart $windowEnd $plan.ChannelIds
        foreach ($folder in @('__uploads','__avatars')) {
            if (Get-ChildItem -LiteralPath (Join-Path $archive $folder) -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1) {
                throw 'Unexpected attachment/avatar binaries exist in this text-only archive.'
            }
        }
        Save-Progress 'deduplication'
        # Exact dedupe preserves edited versions and prevents a synthetic missing-
        # thread parent from deleting the only saved full parent text.
        $null = Invoke-Engine @('tools','dedupe','-execute','-mode=exact',$archive) 'dedupe.log'
        $after = Get-SbArchiveInfo $database (ConvertTo-SbUnixMicroseconds $windowStart)
        if ($after.HistoricalMessages -lt $before.HistoricalMessages) { throw 'Previously archived historical message keys were lost.' }
        $report.native_session_id=$capture.SessionId
        $report.unique_messages=$after.UniqueMessages
        $report.new_message_keys=$after.UniqueMessages-$before.UniqueMessages
        $report.observed_rows_this_run=$capture.MessageRows
        $report.parent_context_rows=$capture.ParentContextRows
        $report.archive_path=$database
        if (-not $NoJsonExport) {
            Save-Progress 'json_export'
            $jsonl = Join-Path $OutputDirectory 'messages.jsonl'
            $exported = Export-SbJsonl $database $jsonl
            if ($exported -ne $after.UniqueMessages) { throw 'The readable export did not contain every unique stored message.' }
            $report.jsonl_path=$jsonl
        }
        # Advance only after all phases succeed. Empty channels get checkpoints
        # too, so repeated runs do not keep scanning their original 90-day range.
        foreach ($entity in $plan.EntityIds) { $checkpoints[$entity] = $windowEnd.ToString('o') }
        Write-SbJson $checkpointPath @{team_id=$session.TeamId; entities=$checkpoints}
        $report.status='completed'; $exitCode=0
        Save-Progress 'completed'
    }
} catch {
    if ($exitCode -ne 10) { $report.status='failed'; $exitCode=1 }
    $report.error = Protect-SbLogText $_.Exception.Message
} finally {
    $report.finished_utc=[DateTime]::UtcNow.ToString('o')
    $report.exit_code=$exitCode
    if ($runDirectory) { Write-SbJson (Join-Path $runDirectory 'result.json') $report }
    if ($latestResultPath) { Write-SbJson $latestResultPath $report }
    if ($lock) { $lock.Dispose() }
    $report | ConvertTo-Json -Depth 30
}
exit $exitCode
