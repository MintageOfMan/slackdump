# Shared planning and verification for the Windows SlackDump wrapper.
Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'NativeSqlite.psm1') -Force

function ConvertTo-SbConversationId {
    param([Parameter(Mandatory=$true)][string]$Value)
    $Value = $Value.Trim()
    if ($Value -match '^[CDG][A-Z0-9]{8,}$') { return $Value }
    $uri = $null
    if ([uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -and $uri.Scheme -eq 'https' -and $uri.DnsSafeHost -match '(^|\.)slack\.com$') {
        $parts = $uri.AbsolutePath.Trim('/').Split('/')
        $candidate = if ($parts.Length -ge 2 -and $parts[0] -eq 'archives') { $parts[1] }
                     elseif ($parts.Length -ge 3 -and $parts[0] -eq 'client') { $parts[2] } else { '' }
        if ($candidate -match '^[CDG][A-Z0-9]{8,}$') { return $candidate }
    }
    throw 'A channel selector must be a Slack conversation ID or a normal HTTPS conversation link.'
}

function ConvertTo-SbUnixMicroseconds {
    param([datetime]$Utc)
    $epoch = [datetime]::new(1970,1,1,0,0,0,[DateTimeKind]::Utc)
    return [long](($Utc.ToUniversalTime().Ticks - $epoch.Ticks) / 10)
}

function ConvertFrom-SbNativeTime {
    param([Parameter(Mandatory=$true)][string]$Value)
    # Go's SQLite driver stores time.String(), e.g. "... +0000 UTC", not only ISO.
    $normalized = $Value.Trim() -replace '\s+(UTC|GMT)$',''
    $normalized = $normalized -replace '([+-][0-9]{2})([0-9]{2})$','$1:$2'
    return [DateTimeOffset]::Parse($normalized, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
}

function Test-SbCanvasOption {
    param([AllowEmptyString()][string]$Stdout, [AllowEmptyString()][string]$Stderr)
    # The native Go flag package prints its help-option list to stderr.
    return [bool](($Stdout + "`n" + $Stderr) -match '(?m)^\s*-canvases\b')
}

function Get-SbBatches {
    param([string[]]$ChannelIds, [ValidateRange(1,1000)][int]$BatchSize = 50)
    $ids = @($ChannelIds | ForEach-Object { ConvertTo-SbConversationId $_ } | Sort-Object -Unique)
    if (-not $ids.Count) { throw 'Cannot batch an empty selection.' }
    for ($offset=0; $offset -lt $ids.Count; $offset+=$BatchSize) {
        $last = [math]::Min($offset + $BatchSize, $ids.Count) - 1
        [pscustomobject]@{Index=([int]($offset / $BatchSize) + 1); ChannelIds=@($ids[$offset..$last])}
    }
}

function Get-SbEntityPlan {
    param(
        [string[]]$ChannelIds,
        [string]$DatabasePath,
        [hashtable]$Checkpoints,
        [datetime]$WindowStart,
        [datetime]$WindowEnd,
        [int]$OverlapHours = 24
    )
    if ($WindowStart.Kind -ne [DateTimeKind]::Utc -or $WindowEnd.Kind -ne [DateTimeKind]::Utc -or
        $WindowStart -ge $WindowEnd -or ($WindowEnd - $WindowStart).TotalDays -gt 90) {
        throw 'The request window must be ordered UTC timestamps, at most 90 days apart.'
    }
    if ($OverlapHours -lt 0 -or $OverlapHours -gt 2160) { throw 'OverlapHours must be between 0 and 2160.' }
    $active = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($id in $ChannelIds) { $null = $active.Add((ConvertTo-SbConversationId $id)) }
    if ($active.Count -eq 0) { throw 'Empty selection; refusing to archive the workspace.' }
    $entities = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($id in $active) { $null = $entities.Add($id) }
    $exclusions = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    if ([IO.File]::Exists($DatabasePath)) {
        $query = @'
SELECT DISTINCT m.CHANNEL_ID, m.THREAD_TS
FROM MESSAGE m JOIN CHUNK c ON c.ID=m.CHUNK_ID
WHERE c.TYPE_ID IN (0,1)
'@
        foreach ($row in @(Invoke-SbSqliteRead $DatabasePath $query)) {
            if (-not $active.Contains([string]$row.CHANNEL_ID)) {
                $null = $exclusions.Add('^' + $row.CHANNEL_ID)
                continue
            }
            if ($row.THREAD_TS -and [string]$row.THREAD_TS -match '^[0-9]+\.[0-9]+$' -and [decimal]$row.THREAD_TS -gt 0) {
                $null = $entities.Add($row.CHANNEL_ID + ':' + $row.THREAD_TS)
            }
        }
    }
    $lines = New-Object 'Collections.Generic.List[string]'
    $ranges = New-Object 'Collections.Generic.List[object]'
    foreach ($entity in @($entities | Sort-Object)) {
        $from = $WindowStart
        if ($Checkpoints.ContainsKey($entity)) {
            $checkpoint = [DateTimeOffset]::Parse([string]$Checkpoints[$entity], [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
            if ($checkpoint -gt $WindowEnd) { throw 'A saved checkpoint is in the future. Check the clock/output directory.' }
            $candidate = $checkpoint.AddHours(-$OverlapHours)
            if ($candidate -gt $from) { $from = $candidate }
        }
        # Whole seconds match the native entity syntax; rounding down only widens
        # overlap inside the fixed lower bound, never beyond the 90-day window.
        $from = [datetime]::new($from.Ticks - ($from.Ticks % [TimeSpan]::TicksPerSecond), [DateTimeKind]::Utc)
        if ($from -lt $WindowStart) { $from = $WindowStart }
        $fromText = $from.ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        $toText = $WindowEnd.ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        $lines.Add($entity + ',' + $fromText + ',' + $toText)
        $ranges.Add([pscustomobject]@{id=$entity; from_utc=$fromText; to_utc=$toText})
    }
    foreach ($exclude in @($exclusions | Sort-Object)) { $lines.Add($exclude) }
    return [pscustomobject]@{Lines=$lines.ToArray(); Ranges=$ranges.ToArray(); EntityIds=@($entities | Sort-Object); ChannelIds=@($active | Sort-Object)}
}

function Get-SbArchiveInfo {
    param([string]$DatabasePath, [long]$WindowStartUs)
    if (-not [IO.File]::Exists($DatabasePath)) { return [pscustomobject]@{SessionId=[long]0; UniqueMessages=[long]0; HistoricalMessages=[long]0; MessageRows=[long]0} }
    $last = @(Invoke-SbSqliteRead $DatabasePath 'SELECT COALESCE(MAX(ID),0) AS SESSION_ID FROM SESSION')[0]
    $counts = @(Invoke-SbSqliteRead $DatabasePath @'
SELECT COUNT(*) AS UNIQUE_MESSAGES, COALESCE(SUM(HISTORICAL),0) AS HISTORICAL_MESSAGES
FROM (
 SELECT m.CHANNEL_ID,m.ID,MAX(CASE WHEN m.ID < __WINDOW__ THEN 1 ELSE 0 END) AS HISTORICAL
 FROM MESSAGE m JOIN CHUNK c ON c.ID=m.CHUNK_ID JOIN SESSION s ON s.ID=c.SESSION_ID
 WHERE c.TYPE_ID IN (0,1) AND s.FINISHED=1
 GROUP BY m.CHANNEL_ID,m.ID
)
'@.Replace('__WINDOW__', $WindowStartUs.ToString([Globalization.CultureInfo]::InvariantCulture)))[0]
    $rows = @(Invoke-SbSqliteRead $DatabasePath 'SELECT COUNT(*) AS N FROM MESSAGE')[0]
    return [pscustomobject]@{SessionId=[long]$last.SESSION_ID; UniqueMessages=[long]$counts.UNIQUE_MESSAGES; HistoricalMessages=[long]$counts.HISTORICAL_MESSAGES; MessageRows=[long]$rows.N}
}

function Test-SbCapture {
    param([string]$DatabasePath, [long]$PreviousSessionId, [string]$Mode, [datetime]$WindowStart, [datetime]$WindowEnd, [string[]]$ChannelIds)
    $sessions = @(Invoke-SbSqliteRead $DatabasePath ('SELECT ID,MODE,FINISHED,FILES_ENABLED,AVATARS_ENABLED,FROM_TS,TO_TS FROM SESSION WHERE ID>' + $PreviousSessionId + ' ORDER BY ID'))
    if ($sessions.Count -ne 1) { throw 'The capture did not create exactly one new native session.' }
    $session = $sessions[0]
    if ($session.FINISHED -ne 1 -or $session.MODE -ne $Mode -or $session.FILES_ENABLED -ne 0 -or $session.AVATARS_ENABLED -ne 0) {
        throw 'The native session was unfinished, unexpected, or enabled binary downloads.'
    }
    $from = ConvertFrom-SbNativeTime ([string]$session.FROM_TS)
    $to = ConvertFrom-SbNativeTime ([string]$session.TO_TS)
    if ($from -ne $WindowStart -or $to -ne $WindowEnd) { throw 'The recorded native request window does not match this run.' }
    $id = [long]$session.ID
    $canvas = @(Invoke-SbSqliteRead $DatabasePath ("SELECT COUNT(*) AS N FROM CHUNK WHERE SESSION_ID=$id AND TYPE_ID IN (12,13)"))[0]
    if ($canvas.N -ne 0) { throw 'Canvas chunks were unexpectedly captured.' }
    $finished = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($row in @(Invoke-SbSqliteRead $DatabasePath ("SELECT DISTINCT CHANNEL_ID FROM CHUNK WHERE SESSION_ID=$id AND TYPE_ID=0 AND FINAL=1"))) {
        $null = $finished.Add([string]$row.CHANNEL_ID)
    }
    foreach ($channel in $ChannelIds) {
        if (-not $finished.Contains($channel)) { throw ('No final history page was recorded for selected conversation ' + $channel) }
    }
    foreach ($channel in $finished) {
        if ($ChannelIds -notcontains $channel) { throw ('An unselected conversation was captured: ' + $channel) }
    }
    $low = ConvertTo-SbUnixMicroseconds $WindowStart
    $high = ConvertTo-SbUnixMicroseconds $WindowEnd
    $outside = @(Invoke-SbSqliteRead $DatabasePath @"
SELECT COUNT(*) AS N FROM MESSAGE m JOIN CHUNK c ON c.ID=m.CHUNK_ID
WHERE c.SESSION_ID=$id AND c.TYPE_ID IN (0,1) AND (m.ID<$low OR m.ID>$high)
AND NOT (m.IS_PARENT=1 OR (m.THREAD_TS IS NOT NULL AND m.THREAD_TS=m.TS))
"@)[0]
    if ($outside.N -ne 0) { throw 'Ordinary messages outside the fixed request window were returned.' }
    $counts = @(Invoke-SbSqliteRead $DatabasePath @"
SELECT COUNT(*) AS MESSAGE_ROWS,
 COALESCE(SUM(CASE WHEN m.ID<$low OR m.ID>$high THEN 1 ELSE 0 END),0) AS PARENT_CONTEXT_ROWS
FROM MESSAGE m JOIN CHUNK c ON c.ID=m.CHUNK_ID WHERE c.SESSION_ID=$id AND c.TYPE_ID IN (0,1)
"@)[0]
    return [pscustomobject]@{SessionId=$id; MessageRows=[long]$counts.MESSAGE_ROWS; ParentContextRows=[long]$counts.PARENT_CONTEXT_ROWS}
}

function Export-SbJsonl {
    param([string]$DatabasePath, [string]$OutputPath)
    $query = @'
WITH ranked AS (
 SELECT m.CHANNEL_ID,m.ID,m.TS,m.THREAD_TS,m.TXT,m.DATA,
 ROW_NUMBER() OVER(PARTITION BY m.CHANNEL_ID,m.ID ORDER BY
  CASE WHEN instr(CAST(m.DATA AS TEXT),'"type"')>0 OR COALESCE(m.TXT,'')<>'' OR m.NUM_FILES>0 THEN 1 ELSE 0 END DESC,
  m.CHUNK_ID DESC) AS POSITION
 FROM MESSAGE m JOIN CHUNK c ON c.ID=m.CHUNK_ID JOIN SESSION s ON s.ID=c.SESSION_ID
 WHERE c.TYPE_ID IN (0,1) AND s.FINISHED=1
)
SELECT CHANNEL_ID,TS,THREAD_TS,TXT,DATA FROM ranked WHERE POSITION=1 ORDER BY CHANNEL_ID,ID
'@
    $writer = [IO.StreamWriter]::new($OutputPath, $false, [Text.UTF8Encoding]::new($false))
    $count = [long]0
    try {
        Invoke-SbSqliteRead $DatabasePath $query | ForEach-Object {
            $row = $_
            $prefix = [ordered]@{channel_id=$row.CHANNEL_ID; ts=$row.TS; thread_ts=$row.THREAD_TS; text=$row.TXT} | ConvertTo-Json -Compress -Depth 5
            $raw = if ($row.DATA -is [byte[]]) { [Text.Encoding]::UTF8.GetString($row.DATA) } else { [string]$row.DATA }
            # Keep original message JSON byte semantics instead of a lossy PS JSON round-trip.
            $writer.WriteLine($prefix.Substring(0,$prefix.Length-1) + ',"message":' + $raw + '}')
            $count++
        }
    } finally { $writer.Dispose() }
    return $count
}

function Write-SbJson {
    param([string]$Path, $Value)
    [IO.File]::WriteAllText($Path, (($Value | ConvertTo-Json -Depth 30) + "`n"), [Text.UTF8Encoding]::new($false))
}

Export-ModuleMember -Function ConvertTo-SbConversationId, ConvertTo-SbUnixMicroseconds, ConvertFrom-SbNativeTime, Test-SbCanvasOption, Get-SbBatches, Get-SbEntityPlan, Get-SbArchiveInfo, Test-SbCapture, Export-SbJsonl, Write-SbJson
