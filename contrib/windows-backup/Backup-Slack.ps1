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
    [ValidateRange(1,1000)][int]$BatchSize = 50,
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
    if ($result.ExitCode -ne 0 -or (Test-SbNativeError $result.Stdout $result.Stderr)) {
        $failure = [InvalidOperationException]::new(('SlackDump failed; inspect {0} (exit {1}).' -f $LogName,$result.ExitCode))
        $failure.Data['RetryKind'] = Get-SbNativeRetryKind $result.ExitCode $result.Stdout $result.Stderr
        throw $failure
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
        $identity = $session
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
        Write-SbJson (Join-Path $runDirectory 'scope.json') @{channel_ids=$plan.ChannelIds; ranges=$plan.Ranges; pagination_complete=$session.PaginationComplete}
        $batches = @(Get-SbBatches $active $BatchSize)
        $report.batch_size=$BatchSize; $report.total_batches=$batches.Count; $report.completed_batches=0
        $report.completed_conversations=0; $report.native_session_ids=@(); $report.auth_refresh_retries=0; $report.transport_retries=0
        $report.observed_rows_this_run=[long]0; $report.parent_context_rows=[long]0
        # An empty native archive is still an archive. Never overwrite its saved
        # sessions just because its selected conversations contained no messages.
        $report.mode = if ([IO.File]::Exists($database)) { 'resume' } else { 'archive' }
        foreach ($batch in $batches) {
            $report.current_batch=$batch.Index
            for ($attempt=0; $attempt -le 1; $attempt++) {
                $prefix = 'batch-{0:D4}-attempt-{1}' -f $batch.Index,($attempt+1)
                if ($batch.Index -gt 1 -or $attempt -gt 0) {
                    Save-Progress 'authentication'
                    $cache = Join-Path $scratch ($prefix + '-auth')
                    $session = Initialize-SbSlackSession -WorkspaceUrl $WorkspaceUrl -ProfileDirectory $ProfileDirectory `
                        -CacheDirectory $cache -ScratchDirectory (Join-Path $scratch ($prefix + '-import')) -SlackDumpPath $SlackDumpPath `
                        -BrowserPath $BrowserPath -TeamId $identity.TeamId -SsoButtonText $SsoButtonText -LoginTimeoutSeconds $LoginTimeoutSeconds
                    if ($session.TeamId -ne $identity.TeamId -or $session.UserId -ne $identity.UserId) {
                        throw 'The authenticated workspace/account changed between batches.'
                    }
                }
                Save-Progress 'planning'
                $batchBefore = Get-SbArchiveInfo $database (ConvertTo-SbUnixMicroseconds $windowStart)
                $batchPlan = Get-SbEntityPlan -ChannelIds $batch.ChannelIds -DatabasePath $database -Checkpoints $checkpoints `
                    -WindowStart $windowStart -WindowEnd $windowEnd -OverlapHours $OverlapHours
                $planPath = Join-Path $runDirectory ($prefix + '-entities.txt')
                [IO.File]::WriteAllText($planPath, (($batchPlan.Lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
                $mode = if ([IO.File]::Exists($database)) { 'resume' } else { 'archive' }
                $arguments = @($mode,'-files=false','-avatars=false','-canvases=false','-channel-users','-fail-hard',
                    '-cache-dir',$cache,'-workspace',$session.Alias,
                    ('-enterprise=' + ([bool]$session.EnterpriseId).ToString().ToLowerInvariant()),
                    ('-time-from=' + $windowStart.ToString('yyyy-MM-ddTHH:mm:ss')),
                    ('-time-to=' + $windowEnd.ToString('yyyy-MM-ddTHH:mm:ss')))
                if ($mode -eq 'archive') { $arguments += @('-legacy=false','-y','-o',$archive) }
                else {
                    # Explicit ranges override native lookback; exclusions keep
                    # previously saved conversations outside this batch untouched.
                    $arguments += @('-refresh=false','-threads=false','-lookback=PT0S',$archive)
                }
                $arguments += '@' + $planPath
                Save-Progress 'capture'
                try { $null = Invoke-Engine $arguments ($prefix + '-capture.log') }
                catch {
                    if ($attempt -eq 0 -and $_.Exception.Data['RetryKind']) {
                        if ($_.Exception.Data['RetryKind'] -eq 'authentication') { $report.auth_refresh_retries++ }
                        else { $report.transport_retries++; Start-Sleep -Seconds 2 }
                        continue
                    }
                    throw
                }
                Save-Progress 'verification'
                $capture = Test-SbCapture $database $batchBefore.SessionId $mode $windowStart $windowEnd $batchPlan.ChannelIds
                Save-Progress 'deduplication'
                $null = Invoke-Engine @('tools','dedupe','-execute','-mode=exact',$archive) ($prefix + '-dedupe.log')
                $afterBatch = Get-SbArchiveInfo $database (ConvertTo-SbUnixMicroseconds $windowStart)
                if ($afterBatch.HistoricalMessages -lt $batchBefore.HistoricalMessages) { throw 'Previously archived historical message keys were lost.' }
                # Commit only verified batches. Later authentication failures leave
                # their data/checkpoints usable; full-run success still needs all.
                foreach ($entity in $batchPlan.EntityIds) { $checkpoints[$entity] = $windowEnd.ToString('o') }
                Write-SbJson $checkpointPath @{team_id=$identity.TeamId; entities=$checkpoints}
                $report.native_session_id=$capture.SessionId
                $report.native_session_ids += $capture.SessionId
                $report.observed_rows_this_run += $capture.MessageRows
                $report.parent_context_rows += $capture.ParentContextRows
                $report.completed_batches++
                $report.completed_conversations += $batch.ChannelIds.Count
                Write-SbJson (Join-Path $runDirectory ($prefix + '-result.json')) @{
                    status='completed'; native_session_id=$capture.SessionId; channel_ids=$batchPlan.ChannelIds
                    ranges=$batchPlan.Ranges; observed_rows=$capture.MessageRows
                }
                Save-Progress 'batch_completed'
                break
            }
        }
        if ($report.completed_conversations -ne $active.Count) { throw 'Not every selected conversation completed.' }
        foreach ($folder in @('__uploads','__avatars')) {
            if (Get-ChildItem -LiteralPath (Join-Path $archive $folder) -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1) {
                throw 'Unexpected attachment/avatar binaries exist in this text-only archive.'
            }
        }
        $after = Get-SbArchiveInfo $database (ConvertTo-SbUnixMicroseconds $windowStart)
        if ($after.HistoricalMessages -lt $before.HistoricalMessages) { throw 'Previously archived historical message keys were lost.' }
        $report.unique_messages=$after.UniqueMessages
        $report.new_message_keys=$after.UniqueMessages-$before.UniqueMessages
        $report.archive_path=$database
        if (-not $NoJsonExport) {
            Save-Progress 'json_export'
            $jsonl = Join-Path $OutputDirectory 'messages.jsonl'
            $exported = Export-SbJsonl $database $jsonl
            if ($exported -ne $after.UniqueMessages) { throw 'The readable export did not contain every unique stored message.' }
            $report.jsonl_path=$jsonl
        }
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
