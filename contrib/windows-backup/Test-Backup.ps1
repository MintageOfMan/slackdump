#Requires -Version 5.1
<# Synthetic local acceptance checks. No real Slack calls or credentials. #>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$SlackDumpPath,
    [Parameter(Mandatory=$true)][string]$WorkDirectory
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'BackupCore.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SlackBrowser.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'NativeSqlite.psm1') -Force
$SlackDumpPath=[IO.Path]::GetFullPath($SlackDumpPath)
$WorkDirectory=[IO.Path]::GetFullPath($WorkDirectory)
if (Test-Path -LiteralPath $WorkDirectory) { throw 'Use a NEW test directory; existing files will not be replaced.' }
$null=[IO.Directory]::CreateDirectory($WorkDirectory)
$fixture=Join-Path $WorkDirectory 'fixture'
$null=[IO.Directory]::CreateDirectory((Join-Path $fixture 'example-a'))
$null=[IO.Directory]::CreateDirectory((Join-Path $fixture 'example-b'))
$scratch=Join-Path $WorkDirectory 'temp'
$null=[IO.Directory]::CreateDirectory($scratch)

function Assert-True { param([bool]$Condition,[string]$Message); if(-not $Condition){throw $Message} }
function Save-Fixture { param([string]$Path,$Value); [IO.File]::WriteAllText($Path,((ConvertTo-Json -InputObject $Value -Depth 30)+"`n"),[Text.UTF8Encoding]::new($false)) }
function Timestamp { param([datetime]$Time); return ((ConvertTo-SbUnixMicroseconds $Time) / [decimal]1000000).ToString('0.000000',[Globalization.CultureInfo]::InvariantCulture) }

$end=[datetime]::new(2030,4,10,12,0,0,[DateTimeKind]::Utc)
$start=$end.AddDays(-90)
Assert-True ((ConvertFrom-SbNativeTime '2030-04-10 12:00:00 +0000 UTC') -eq $end) 'Native Go timestamp parsing failed.'
Assert-True ((ConvertFrom-SbNativeTime '2030-04-10T12:00:00Z') -eq $end) 'ISO timestamp parsing failed.'
Assert-True (Test-SbCanvasOption 'help text' "  -canvases`n    include canvases") 'Native help options on stderr were missed.'
Assert-True (-not (Test-SbCanvasOption 'old engine' '')) 'An incompatible engine was accepted.'
Assert-True (-not (Test-SbNativeError '' '2030/04/10 12:00:00 WARN user collector: no users collected, possibly not an error')) 'Harmless warning was treated as an error.'
Assert-True (Test-SbNativeError '' '2030/04/10 12:00:00 ERROR 006 (Application Error): capture failed') 'Native error severity was missed.'
Assert-True (Test-SbNativeError '' '{"level":"ERROR","msg":"capture failed"}') 'JSON error severity was missed.'
$parent=Timestamp $end.AddDays(-100)
$reply=Timestamp $end.AddDays(-2)
$other=Timestamp $end.AddDays(-1)
$a='C0123456789'; $b='C0987654321'; $user='U0123456789'
Save-Fixture (Join-Path $fixture 'channels.json') @(
    @{id=$a;name='example-a';is_channel=$true;is_private=$true;created=1600000000;members=@($user)},
    @{id=$b;name='example-b';is_channel=$true;is_private=$false;created=1600000000;members=@($user)})
Save-Fixture (Join-Path $fixture 'users.json') @(@{id=$user;team_id='T0123456789';name='example-user';real_name='Example User';profile=@{display_name='Example User'}})
foreach($name in @('dms.json','mpims.json','groups.json')) {Save-Fixture (Join-Path $fixture $name) @()}
Save-Fixture (Join-Path $fixture 'example-a\2030-04-08.json') @(
    @{type='message';user=$user;ts=$parent;thread_ts=$parent;reply_count=1;latest_reply=$reply;text='Synthetic older parent retained locally.'},
    @{type='message';user=$user;ts=$reply;thread_ts=$parent;text='Synthetic recent reply: caf' + [char]0xE9 + '.'})
Save-Fixture (Join-Path $fixture 'example-b\2030-04-09.json') @(@{type='message';user=$user;ts=$other;text='Synthetic other channel.'})
$archive=Join-Path $WorkDirectory 'archive'
$converted=Invoke-SbProcess -FilePath $SlackDumpPath -Arguments @('convert','-f','database','-files=false','-avatars=false','-o',$archive,$fixture) -WorkingDirectory $WorkDirectory -Environment @{TEMP=$scratch;TMP=$scratch} -TimeoutSeconds 60
Assert-True ($converted.ExitCode -eq 0) ('Offline conversion failed: '+$converted.Stderr)
$db=Join-Path $archive 'slackdump.sqlite'
Assert-True ([IO.File]::Exists($db)) 'Native synthetic database was not created.'

$checkpoints=@{}
$checkpoints[$a]=$end.AddDays(-1).ToString('o')
$checkpoints[$a+':'+$parent]=$end.AddDays(-150).ToString('o')
$plan=Get-SbEntityPlan -ChannelIds @($a) -DatabasePath $db -Checkpoints $checkpoints -WindowStart $start -WindowEnd $end -OverlapHours 24
Assert-True ($plan.Lines -contains ('^'+$b)) 'An unselected prior channel was not excluded.'
Assert-True (@($plan.EntityIds | Where-Object {$_ -like ($a+':*')}).Count -gt 0) 'Known thread was not explicitly planned.'
foreach($range in $plan.Ranges) {
    $from=[datetime]::ParseExact($range.from_utc,'yyyy-MM-ddTHH:mm:ss',[Globalization.CultureInfo]::InvariantCulture)
    Assert-True ($from.Ticks -ge $start.Ticks -and $from.Ticks -le $end.Ticks) 'A range escaped the fixed 90-day window.'
}
$rejected=$false
try { $null=Get-SbEntityPlan -ChannelIds @() -DatabasePath $db -Checkpoints @{} -WindowStart $start -WindowEnd $end } catch {$rejected=$true}
Assert-True $rejected 'Empty selection did not fail closed.'
$future=@{}; $future[$a]=$end.AddDays(1).ToString('o'); $rejected=$false
try {$null=Get-SbEntityPlan @($a) $db $future $start $end} catch {$rejected=$true}
Assert-True $rejected 'Future checkpoint was accepted.'
$info=Get-SbArchiveInfo $db (ConvertTo-SbUnixMicroseconds $start)
Assert-True ($info.UniqueMessages -eq 3) 'Unique synthetic message count is wrong.'
Assert-True ($info.HistoricalMessages -eq 1) 'Older local history was not preserved.'
$jsonl=Join-Path $WorkDirectory 'messages.jsonl'
$count=Export-SbJsonl $db $jsonl
Assert-True ($count -eq 3) 'Readable export count is wrong.'
$lines=[IO.File]::ReadAllLines($jsonl,[Text.Encoding]::UTF8)
foreach($line in $lines){$row=$line|ConvertFrom-Json; Assert-True ([bool]$row.message.ts) 'Original message JSON missing.'}
Assert-True ([IO.File]::ReadAllText($jsonl,[Text.Encoding]::UTF8).Contains(('caf'+[char]0xE9))) 'UTF-8 text did not survive export.'

# A lock refusal must happen before authentication or any Slack request.
$lockedOutput=Join-Path $WorkDirectory 'locked-output'
$null=[IO.Directory]::CreateDirectory((Join-Path $lockedOutput '.state'))
$lock=[IO.File]::Open((Join-Path $lockedOutput '.state\backup.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
try {
    $hostExe=(Get-Process -Id $PID).Path
    $attempt=Invoke-SbProcess -FilePath $hostExe -Arguments @('-NoProfile','-File',(Join-Path $PSScriptRoot 'Backup-Slack.ps1'),'-WorkspaceUrl','https://example.slack.com','-OutputDirectory',$lockedOutput,'-SlackDumpPath',$SlackDumpPath,'-Channels',$a) -WorkingDirectory $WorkDirectory -TimeoutSeconds 30
    Assert-True ($attempt.ExitCode -eq 10) ('Concurrent run was not refused: '+$attempt.Stderr+$attempt.Stdout)
    $status=$attempt.Stdout|ConvertFrom-Json
    Assert-True ($status.status -eq 'already_running') 'Lock refusal status is wrong.'
} finally {$lock.Dispose()}

[pscustomobject]@{passed=$true; synthetic_only=$true; network_slack_calls=0; checks=@('bounded channel/thread plan','empty/future-checkpoint rejection','old-history preservation','unique counts','raw JSON/UTF-8 export','non-overlapping process lock'); artifacts=$WorkDirectory}|ConvertTo-Json -Depth 5
