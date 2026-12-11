# Windows PowerShell 5.1+ helpers for the caller's authenticated Slack browser.
# Only metadata/credentials pass through the browser; SlackDump captures history.
Set-StrictMode -Version 2.0
$script:SbRedactions = @()

function ConvertTo-SbArgument {
    param([AllowEmptyString()][string]$Value)
    $escaped = [regex]::Replace($Value, '(\\*)"', '${1}${1}\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '${1}${1}')
    return '"' + $escaped + '"'
}

function Protect-SbLogText {
    param([AllowEmptyString()][string]$Text)
    foreach ($secret in $script:SbRedactions) {
        if ($secret -and $secret.Length -gt 7) { $Text = $Text.Replace($secret, '[REDACTED]') }
    }
    return [regex]::Replace($Text, '\bxox[bapcrds]-[^\s"''<>]+', '[REDACTED_SLACK_CREDENTIAL]')
}

function Test-SbNativeError {
    param([AllowEmptyString()][string]$Stdout, [AllowEmptyString()][string]$Stderr)
    foreach ($line in (($Stdout + "`n" + $Stderr) -split '\r?\n')) {
        $text = $line.Trim()
        # Inspect severity, not message text: a WARN may say "not an error".
        if ($text -match '(?i)^(?:[0-9]{4}[/-][0-9]{2}[/-][0-9]{2}[T ]+[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:?[0-9]{2})?\s+)?ERROR\b') { return $true }
        if ($text.StartsWith('{')) {
            try {
                $entry = $text | ConvertFrom-Json -ErrorAction Stop
                if ($entry.PSObject.Properties['level'] -and [string]$entry.level -eq 'ERROR') { return $true }
            } catch { # Ordinary non-JSON console output is allowed.
            }
        }
    }
    return $false
}

function Invoke-SbProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory=$true)][string]$WorkingDirectory,
        [hashtable]$Environment = @{},
        [int]$TimeoutSeconds = 21600
    )
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    $start.Arguments = (($Arguments | ForEach-Object { ConvertTo-SbArgument $_ }) -join ' ')
    $start.WorkingDirectory = $WorkingDirectory
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.RedirectStandardInput = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    # Never inherit another program's credentials, tracing, or disabled encryption.
    foreach ($key in @('SLACK_TOKEN','SLACK_COOKIE','SLACK_WORKSPACE','DEBUG','TRACE_FILE','LOG_FILE','DISABLE_ENCRYPTION','MACHINE_ID_OVERRIDE')) {
        $start.EnvironmentVariables.Remove($key)
    }
    $start.EnvironmentVariables['NOCOLOR'] = 'true'
    foreach ($key in $Environment.Keys) { $start.EnvironmentVariables[$key] = [string]$Environment[$key] }
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw 'Unable to start the requested executable.' }
        $process.StandardInput.Close()
        # Drain both streams concurrently so a long stderr stream cannot deadlock.
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill()
            $process.WaitForExit()
            throw ('Process timed out after {0} seconds.' -f $TimeoutSeconds)
        }
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout = (Protect-SbLogText $stdout.GetAwaiter().GetResult())
            Stderr = (Protect-SbLogText $stderr.GetAwaiter().GetResult())
        }
    } finally { $process.Dispose() }
}

function Invoke-SbCdp {
    param($Connection, [string]$Method, [hashtable]$Parameters = @{}, [int]$TimeoutSeconds = 30)
    $Connection.Serial++
    $id = $Connection.Serial
    $message = @{id=$id; method=$Method; params=$Parameters} | ConvertTo-Json -Depth 30 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($message)
    $cancel = [Threading.CancellationTokenSource]::new($TimeoutSeconds * 1000)
    try {
        $null = $Connection.Socket.SendAsync([ArraySegment[byte]]::new($bytes), [Net.WebSockets.WebSocketMessageType]::Text, $true, $cancel.Token).GetAwaiter().GetResult()
        while ($true) {
            $buffer = New-Object byte[] 65536
            $stream = New-Object IO.MemoryStream
            try {
                do {
                    $received = $Connection.Socket.ReceiveAsync([ArraySegment[byte]]::new($buffer), $cancel.Token).GetAwaiter().GetResult()
                    if ($received.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { throw 'The authentication browser closed its connection.' }
                    $stream.Write($buffer, 0, $received.Count)
                } while (-not $received.EndOfMessage)
                $response = [Text.Encoding]::UTF8.GetString($stream.ToArray()) | ConvertFrom-Json
            } finally { $stream.Dispose() }
            if ($response.PSObject.Properties['id'] -and $response.id -eq $id) {
                if ($response.PSObject.Properties['error']) { throw ('Browser protocol error: ' + $response.error.code) }
                return $response.result
            }
            # Ignore asynchronous events. Do not log network events containing secrets.
        }
    } finally { $cancel.Dispose() }
}

function Invoke-SbJavaScript {
    param($Connection, [string]$Expression, [int]$TimeoutSeconds = 30)
    $result = Invoke-SbCdp $Connection 'Runtime.evaluate' @{expression=$Expression; returnByValue=$true; awaitPromise=$true} $TimeoutSeconds
    if ($result.PSObject.Properties['exceptionDetails']) { throw 'The browser metadata operation failed.' }
    if ($result.result.PSObject.Properties['value']) { return $result.result.value }
    return $null
}

function Get-SbBrowserPages {
    param([string]$ProfileDirectory)
    try {
        $portFile = Join-Path $ProfileDirectory 'DevToolsActivePort'
        if (-not [IO.File]::Exists($portFile)) { return $null }
        $port = [int][IO.File]::ReadAllLines($portFile)[0]
        if ($port -lt 1 -or $port -gt 65535) { return $null }
        $pages = Invoke-RestMethod -Uri ('http://127.0.0.1:{0}/json/list' -f $port) -TimeoutSec 2
        return [pscustomobject]@{Port=$port; Pages=@($pages)}
    } catch { return $null }
}

function Open-SbBrowser {
    param([string]$ProfileDirectory, [string]$BrowserPath, [int]$TimeoutSeconds)
    $browser = Get-SbBrowserPages $ProfileDirectory
    if (-not $browser) {
        if (-not $BrowserPath) {
            $candidates = @()
            foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
                if ($base) {
                    $candidates += Join-Path $base 'Google\Chrome\Application\chrome.exe'
                    $candidates += Join-Path $base 'Microsoft\Edge\Application\msedge.exe'
                }
            }
            $BrowserPath = $candidates | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
        }
        if (-not $BrowserPath -or -not [IO.File]::Exists($BrowserPath)) { throw 'Install an approved Chrome/Edge browser or supply -BrowserPath.' }
        $null = [IO.Directory]::CreateDirectory($ProfileDirectory)
        $arguments = @('--remote-debugging-address=127.0.0.1','--remote-debugging-port=0',
            ('--user-data-dir=' + $ProfileDirectory),'--no-first-run','--no-default-browser-check','about:blank')
        $quoted = ($arguments | ForEach-Object { ConvertTo-SbArgument $_ }) -join ' '
        $null = Start-Process -FilePath $BrowserPath -ArgumentList $quoted -PassThru
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        do {
            Start-Sleep -Milliseconds 400
            $browser = Get-SbBrowserPages $ProfileDirectory
        } while (-not $browser -and [DateTime]::UtcNow -lt $deadline)
    }
    if (-not $browser) { throw 'The dedicated authentication browser did not become available.' }
    $page = $browser.Pages | Where-Object { $_.type -eq 'page' -and $_.url -match '^https://[^/]*slack\.com/' } | Select-Object -First 1
    if (-not $page) { $page = $browser.Pages | Where-Object { $_.type -eq 'page' } | Select-Object -First 1 }
    if (-not $page) { throw 'No page is available in the dedicated browser profile.' }
    $socket = New-Object Net.WebSockets.ClientWebSocket
    $cancel = [Threading.CancellationTokenSource]::new(15000)
    try { $null = $socket.ConnectAsync([uri]$page.webSocketDebuggerUrl, $cancel.Token).GetAwaiter().GetResult() }
    finally { $cancel.Dispose() }
    return [pscustomobject]@{Socket=$socket; Serial=0; Port=$browser.Port}
}

function Initialize-SbSlackSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][uri]$WorkspaceUrl,
        [Parameter(Mandatory=$true)][string]$ProfileDirectory,
        [Parameter(Mandatory=$true)][string]$CacheDirectory,
        [Parameter(Mandatory=$true)][string]$ScratchDirectory,
        [Parameter(Mandatory=$true)][string]$SlackDumpPath,
        [string]$BrowserPath,
        [string]$TeamId,
        [string]$SsoButtonText,
        [switch]$AllDms,
        [switch]$AllGroupDms,
        [switch]$Starred,
        [int]$LoginTimeoutSeconds = 120
    )
    $connection = Open-SbBrowser $ProfileDirectory $BrowserPath $LoginTimeoutSeconds
    try {
        $null = Invoke-SbCdp $connection 'Network.enable'
        $null = Invoke-SbCdp $connection 'Network.setBlockedURLs' @{urls=@('*://files.slack.com/*','*://*.slack-files.com/*','*://avatars.slack-edge.com/*','*://emoji.slack-edge.com/*','*://*.slack-imgs.com/*')}
        $settings = @{url=$WorkspaceUrl.AbsoluteUri; host=$WorkspaceUrl.DnsSafeHost; teamId=$TeamId; ssoButtonText=$SsoButtonText} | ConvertTo-Json -Compress
        $authScript = @'
(async function(){
  const options=__SETTINGS__;
  if(location.hostname==='app.slack.com'&&location.pathname.startsWith('/client/')){
    const teams=JSON.parse(localStorage.getItem('localConfig_v2')||'{}').teams||{};
    const found=options.teamId&&teams[options.teamId]?[options.teamId,teams[options.teamId]]:
      Object.entries(teams).find(([id,t])=>{try{return new URL(t.url).hostname===options.host;}catch{return false;}});
    if(found&&found[1].token){
      const response=await fetch('/api/auth.test',{method:'POST',credentials:'include',
        headers:{'Content-Type':'application/x-www-form-urlencoded'},body:new URLSearchParams({token:found[1].token})});
      if(response.ok){const j=await response.json();if(j.ok)return {ready:true,teamId:found[0],enterpriseId:j.enterprise_id||'',userId:j.user_id,user:j.user,teamName:j.team};}
    }
    return {ready:false};
  }
  const buttons=Array.from(document.querySelectorAll('button,a,input[type=submit]'));
  const choices=buttons.filter(e=>{const text=(e.innerText||e.value||'').trim();
    return options.ssoButtonText?text===options.ssoButtonText:/^sign in with /i.test(text)&&!/password/i.test(text);});
  if(choices.length===1){choices[0].click();return {ready:false,clicked:true};}
  const web=buttons.find(e=>(e.innerText||'').trim()==='open this link in your browser');
  if(web){web.click();return {ready:false,clicked:true};}
  // Enterprise front doors can land on a workspace directory after SSO. The
  // caller's explicit team/org ID selects the client without guessing a card.
  if(options.teamId&&/^[TE][A-Z0-9]+$/.test(options.teamId)&&location.hostname===options.host&&
     Array.from(document.querySelectorAll('button,[role=button]')).some(e=>(e.innerText||'').trim()==='Launch in Slack')){
    location.href='https://app.slack.com/client/'+encodeURIComponent(options.teamId);
    return {ready:false,clicked:true};
  }
  return {ready:false};
})()
'@
        $authScript = $authScript.Replace('__SETTINGS__', $settings)
        $deadline = [DateTime]::UtcNow.AddSeconds($LoginTimeoutSeconds)
        # A valid Slack token does not prove short-lived SSO/proxy cookies are
        # fresh. Revisit the caller's front door through normal browser SSO.
        $oldLoader = (Invoke-SbCdp $connection 'Page.getFrameTree').frameTree.frame.loaderId
        $null = Invoke-SbCdp $connection 'Page.navigate' @{url=$WorkspaceUrl.AbsoluteUri}
        $freshNavigation = $false
        $ready = $null
        do {
            try {
                if (-not $freshNavigation) {
                    $loader = (Invoke-SbCdp $connection 'Page.getFrameTree').frameTree.frame.loaderId
                    if ($loader -eq $oldLoader) { Start-Sleep -Milliseconds 200; continue }
                    $freshNavigation = $true
                }
                $ready = Invoke-SbJavaScript $connection $authScript
                if ($ready -and $ready.ready) { break }
            } catch { # Normal SSO redirects can destroy the previous JS context.
                Write-Verbose 'Waiting for the browser navigation to settle.'
            }
            Start-Sleep -Milliseconds 1000
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not $ready -or -not $ready.ready) { throw 'AUTH_REQUIRED: Complete SSO/MFA in the dedicated browser window, then rerun. Supply -TeamId if the workspace URL is ambiguous.' }

        $catalogOptions = @{teamId=$ready.teamId; enterpriseId=$ready.enterpriseId; dms=[bool]$AllDms; groupDms=[bool]$AllGroupDms; starred=[bool]$Starred} | ConvertTo-Json -Compress
        $catalogScript = @'
(async function(){try{
  const options=__OPTIONS__;
  const teams=JSON.parse(localStorage.localConfig_v2).teams;
  const catalogTeam=options.enterpriseId||options.teamId;
  const token=teams[catalogTeam]?.token;
  if(!token)throw new Error('No matching authenticated personal catalog');
  async function read(method, fields={}){
    const response=await fetch('/api/'+method,{method:'POST',credentials:'include',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:new URLSearchParams({token,...fields})});
    if(!response.ok)throw new Error(method+' HTTP '+response.status);
    const body=await response.json();if(!body.ok)throw new Error(method+': '+body.error);return body;
  }
  async function list(method,key,flag){
    const ids=new Set(), seen=new Set();let cursor='',pages=0;
    do {
      if(seen.has(cursor))throw new Error(method+' repeated a cursor');seen.add(cursor);
      const body=await read(method,{cursor,limit:'1000',get_latest:'false',get_read_state:'false'});
      if(!Array.isArray(body[key]))throw new Error(method+' returned an unexpected schema');
      for(const item of body[key])if(item[flag]===true)ids.add(item.id);
      cursor=body.response_metadata?.next_cursor||'';
      if(body.has_more===true&&!cursor)throw new Error(method+' has incomplete pagination');
      if(++pages>10000)throw new Error('Excessive catalog pagination');
      if(cursor)await new Promise(resolve=>setTimeout(resolve,3000));
    }while(cursor);
    return Array.from(ids).sort();
  }
  const dms=options.dms?await list('im.list','ims','is_im'):[];
  const groupDms=options.groupDms?await list('mpim.list','groups','is_mpim'):[];
  let starred=[];
  if(options.starred){
    const body=await read('client.channels',{org_wide_aware:'true'});
    const sections=body.sections?.channel_sections;
    if(!Array.isArray(sections))throw new Error('Unexpected section schema');
    const matches=sections.filter(section=>section.type==='stars');
    if(matches.length!==1||matches[0].is_redacted||!Array.isArray(matches[0].channel_ids))throw new Error('Starred section unavailable or ambiguous');
    starred=matches[0].channel_ids;
  }
  const ids=Array.from(new Set([...dms,...groupDms,...starred])).sort();
  if(ids.some(id=>!(/^[CDG][A-Z0-9]{8,}$/).test(id||'')))throw new Error('Invalid conversation identifier');
  return {ok:true,ids,dms:dms.length,groupDms:groupDms.length,starred:starred.length,paginationComplete:true};
}catch(error){return {ok:false,error:error.message};}})()
'@
        $catalog = Invoke-SbJavaScript $connection ($catalogScript.Replace('__OPTIONS__', $catalogOptions)) 120
        if (-not $catalog -or -not $catalog.ok) {
            $reason = if ($catalog -and $catalog.PSObject.Properties['error']) { $catalog.error } else { 'no response' }
            throw ('SCOPE_FAILED: ' + $reason)
        }

        # Only this local process receives the token/cookies. Never return them.
        $teamLiteral = ConvertTo-Json ([string]$ready.teamId) -Compress
        $token = Invoke-SbJavaScript $connection ('JSON.parse(localStorage.localConfig_v2).teams[' + $teamLiteral + '].token')
        $cookieResult = Invoke-SbCdp $connection 'Network.getCookies' @{urls=@('https://app.slack.com/', $WorkspaceUrl.AbsoluteUri)}
        $cookies = @($cookieResult.cookies)
        if (-not $token -or -not ($cookies | Where-Object { $_.name -eq 'd' })) { throw 'AUTH_REQUIRED: The complete browser session is not available.' }
        $script:SbRedactions = @([string]$token) + @($cookies | ForEach-Object { [string]$_.value })
        $lines = @('# Netscape HTTP Cookie File')
        foreach ($cookie in $cookies) {
            # CookieMonster maps Netscape expiry 0 to 1970. Go's actual zero Time
            # preserves session semantics, without inventing persistent validity.
            $expires = if ($cookie.expires -gt 0) { ([long][math]::Floor($cookie.expires)).ToString([Globalization.CultureInfo]::InvariantCulture) } else { '-62135596800' }
            $domainFlag = if ($cookie.domain.StartsWith('.')) { 'TRUE' } else { 'FALSE' }
            $secureFlag = if ($cookie.secure) { 'TRUE' } else { 'FALSE' }
            $lines += (@($cookie.domain,$domainFlag,$cookie.path,$secureFlag,$expires,$cookie.name,$cookie.value) -join "`t")
        }
        $text = ($lines -join "`n") + "`n"
        Add-Type -AssemblyName System.Security
        $protected = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($text), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $null = [IO.Directory]::CreateDirectory($ScratchDirectory)
        $null = [IO.Directory]::CreateDirectory($CacheDirectory)
        $inputFile = Join-Path $ScratchDirectory 'cookies.input'
        if ([IO.File]::Exists($inputFile)) { throw 'Refusing to replace an existing credential import input.' }
        [IO.File]::WriteAllText($inputFile, $text, [Text.UTF8Encoding]::new($false))
        $enterprise = if ($ready.enterpriseId) { 'true' } else { 'false' }
        try {
            $import = Invoke-SbProcess -FilePath $SlackDumpPath -Arguments @('workspace','new','-cache-dir',$CacheDirectory,('-enterprise=' + $enterprise),'backup') -WorkingDirectory $ScratchDirectory -Environment @{SLACK_TOKEN=$token;SLACK_COOKIE=$inputFile;TEMP=$ScratchDirectory;TMP=$ScratchDirectory} -TimeoutSeconds 90
        } finally {
            # Retain only DPAPI ciphertext after the short-lived native import.
            [IO.File]::WriteAllText($inputFile, "DPAPI CurrentUser`n" + [Convert]::ToBase64String($protected) + "`n", [Text.UTF8Encoding]::new($false))
        }
        if ($import.ExitCode -ne 0 -or (Test-SbNativeError $import.Stdout $import.Stderr)) { throw ('AUTH_REQUIRED: Credential import failed. ' + $import.Stderr) }
        return [pscustomobject]@{
            TeamId=$ready.teamId; EnterpriseId=$ready.enterpriseId; UserId=$ready.userId
            User=$ready.user; TeamName=$ready.teamName; Alias='backup'; CacheDirectory=$CacheDirectory
            ConversationIds=@($catalog.ids); DmCount=$catalog.dms; GroupDmCount=$catalog.groupDms
            StarredCount=$catalog.starred; PaginationComplete=$catalog.paginationComplete
        }
    } finally {
        if ($connection -and $connection.Socket) { $connection.Socket.Dispose() }
    }
}

Export-ModuleMember -Function Initialize-SbSlackSession, Invoke-SbProcess, Protect-SbLogText, Test-SbNativeError
