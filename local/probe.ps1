#Requires -Version 7.0
<#
.SYNOPSIS
    Read-only status probe of the Windows side (and, with -Remote, of the remote host).

.DESCRIPTION
    Changes nothing. Prints one line per check:
        [ OK ] id          detail
        [FAIL] id          detail
               fix: <what to run>
    Status is ok | fail | warn | skip | info. -Json prints the same as a JSON array.
    Exit code: 0 when no check failed, 1 otherwise.

    -Remote adds checks that run over `ssh <remoteHost>` (one connection): tools,
    Claude Code, the skill checkout, remote.env, tunnel listeners, remote -> Windows
    key auth, and the browser MCP registration.

.EXAMPLE
    pwsh -NoProfile -File .\local\probe.ps1
    pwsh -NoProfile -File .\local\probe.ps1 -Remote -Json
#>
[CmdletBinding()]
param(
    [switch]$Remote,
    [switch]$Json,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console
Sync-SessionPath

$results = New-Object System.Collections.Generic.List[object]
$here = Get-LocalOffloadDir
$repo = Split-Path -Parent $here
$setupHost = Join-Path $here 'setup-host.ps1'

function Add-Result {
    param([string]$Id, [ValidateSet('ok', 'fail', 'warn', 'skip', 'info')][string]$Status, [string]$Detail = '', [string]$Fix = '')
    $results.Add([pscustomobject]@{ id = $Id; status = $Status; detail = $Detail; fix = $Fix })
}

# ---------------------------------------------------------------- this machine
Add-Result 'role' 'info' "local (Windows $([Environment]::OSVersion.Version), user $env:USERNAME, repo $repo)"
Add-Result 'elevated' 'info' ([string](Test-IsElevated))

$pwsh = $null
try { $pwsh = Get-PwshExecutable } catch { }
if (-not $pwsh) {
    Add-Result 'pwsh' 'fail' 'PowerShell 7 not found' 'winget install --id Microsoft.PowerShell --source winget'
} elseif ($pwsh -match '\\WindowsApps\\') {
    Add-Result 'pwsh' 'fail' "Store alias $pwsh (sshd cannot run it)" 'winget install --id Microsoft.PowerShell --source winget  (MSI), then put it first on the machine PATH'
} else {
    Add-Result 'pwsh' 'ok' "$($PSVersionTable.PSVersion) $pwsh"
}

$ssh = Get-Command ssh -ErrorAction SilentlyContinue
if ($ssh) { Add-Result 'ssh-client' 'ok' $ssh.Source }
else { Add-Result 'ssh-client' 'fail' 'ssh.exe not on PATH' 'Settings > System > Optional features > OpenSSH Client' }

$service = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $service) {
    Add-Result 'sshd' 'fail' 'OpenSSH Server not installed' "pwsh -NoProfile -File `"$setupHost`" -Install -Elevate"
} else {
    $mode = (Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction SilentlyContinue).StartMode
    if ($service.Status -eq 'Running' -and $mode -eq 'Auto') { Add-Result 'sshd' 'ok' "Running, $mode" }
    else { Add-Result 'sshd' 'fail' "Status=$($service.Status), StartMode=$mode" "pwsh -NoProfile -File `"$setupHost`" -Install -Elevate" }
}

$mutagen = Get-MutagenExecutable
if ($mutagen) { Add-Result 'mutagen' 'ok' "$((& $mutagen version 2>&1 | Select-Object -First 1)) $mutagen" }
else { Add-Result 'mutagen' 'fail' 'not installed' "pwsh -NoProfile -File `"$setupHost`" -Install -Elevate" }

$config = $null
try { $config = Read-LocalOffloadConfig -Path $ConfigPath -AllowMissing } catch { Add-Result 'config' 'fail' $_.Exception.Message 'fix the JSON by hand' }

$chrome = Find-ChromeExecutable -ConfiguredPath $(if ($config) { $config.chromePath } else { '' })
if ($chrome) { Add-Result 'chrome' 'ok' $chrome }
else { Add-Result 'chrome' 'fail' 'Chrome not found' 'winget install --id Google.Chrome --source winget' }

$task = Get-ScheduledTask -TaskName (Get-ScheduledTaskName) -ErrorAction SilentlyContinue
if (-not $task) {
    Add-Result 'schtask' 'fail' "$(Get-ScheduledTaskName) not registered" "pwsh -NoProfile -File `"$setupHost`""
} else {
    $expected = Join-Path $here 'chrome-cdp.ps1'
    $arguments = [string]$task.Actions[0].Arguments
    $headless = ([string]$task.Actions[0].Execute) -match 'conhost(\.exe)?$' -and $arguments -match '--headless'
    if ($arguments.IndexOf($expected, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        Add-Result 'schtask' 'fail' "points elsewhere: $arguments" "pwsh -NoProfile -File `"$setupHost`"  (re-registers it for this checkout)"
    } elseif (-not $headless) {
        Add-Result 'schtask' 'warn' 'starts with a visible console that takes focus for a moment' "pwsh -NoProfile -File `"$(Join-Path $here 'run-task.ps1')`" -Task chrome-task-repair  (remote: win-task.sh chrome-task-repair)"
    } else {
        Add-Result 'schtask' 'ok' "$($task.State), runs $expected"
    }
}

$skillLink = Join-Path $env:USERPROFILE '.claude\skills\local-offload'
if (Test-Path -LiteralPath (Join-Path $skillLink 'SKILL.md')) {
    $target = (Get-Item -LiteralPath $skillLink).Target
    $resolved = if ($target) { [string]@($target)[0] } else { $skillLink }
    $same = [System.IO.Path]::GetFullPath($resolved).TrimEnd('\') -ieq [System.IO.Path]::GetFullPath($repo).TrimEnd('\')
    if ($same) { Add-Result 'skill' 'ok' "$skillLink -> $repo" }
    else { Add-Result 'skill' 'warn' "$skillLink is a different copy than $repo" "keep one copy: Remove-Item '$skillLink' -Recurse; New-Item -ItemType Junction -Path '$skillLink' -Target '$repo'" }
} else {
    Add-Result 'skill' 'info' "not installed for Claude Code on Windows (optional: only lets Claude Code here deploy or repair the bridge; add it with New-Item -ItemType Junction -Path '$skillLink' -Target '$repo')"
}

# ---------------------------------------------------------------- config + bridge
if (-not $config) {
    Add-Result 'config' 'fail' 'local/config.local.json missing' "pwsh -NoProfile -File `"$(Join-Path $here 'init-config.ps1')`" -RemoteHost <host> -RemoteProjectPath <linux path> -LocalProjectPath <windows path>"
} else {
    $missing = @()
    if (-not $config.remoteHost) { $missing += 'remoteHost' }
    if (-not $config.remoteProjectPath) { $missing += 'remoteProjectPath' }
    if (-not $config.localProjectPath) { $missing += 'localProjectPath' }
    elseif (-not (Test-Path -LiteralPath $config.localProjectPath)) { $missing += 'localProjectPath (path does not exist)' }
    if ($missing.Count) {
        Add-Result 'config' 'fail' "missing: $($missing -join ', ')" "pwsh -NoProfile -File `"$(Join-Path $here 'init-config.ps1')`" -<Field> <value>"
    } else {
        Add-Result 'config' 'ok' "$($config.remoteHost):$($config.remoteProjectPath) <-> $($config.localProjectPath)"
    }
}

$remoteOk = $false
if ($config -and $config.remoteHost -and $ssh) {
    $probe = Invoke-SshCapture -RemoteHost $config.remoteHost -Command 'echo local-offload-ok' -Sentinel 'local-offload-ok' -TimeoutSec 20
    if ($probe.Ok) {
        $remoteOk = $true
        Add-Result 'remote-ssh' 'ok' "ssh $($config.remoteHost) works without a password"
    } else {
        $reason = if ($probe.TimedOut) { 'timed out' } else { (($probe.Error + $probe.Output) -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) }
        Add-Result 'remote-ssh' 'fail' "ssh $($config.remoteHost): $reason" 'the user must install this machine''s public key on the remote once (needs their password); see references/deploy-local.md'
    }
} else {
    Add-Result 'remote-ssh' 'skip' 'needs config.remoteHost'
}

$tunnelUp = $false
$state = Read-StateJson -Name 'ssh-tunnel.json'
if ($state -and $state.pid -and (Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue)) {
    $tunnelUp = $true
    Add-Result 'tunnel' 'ok' "PID $($state.pid) -> $($state.remoteHost)"
} else {
    Add-Result 'tunnel' 'fail' 'reverse tunnel not running' "double-click $(Join-Path $here 'start-bridge.cmd')  (an agent runs: pwsh -NoProfile -File `"$(Join-Path $here 'start-bridge.ps1')`")"
}

if ($mutagen -and $config -and $config.localProjectPath) {
    $session = Get-MutagenSessionName -LocalProjectPath $config.localProjectPath
    $listing = (& $mutagen sync list $session 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        Add-Result 'sync' 'fail' "no Mutagen session $session" "pwsh -NoProfile -File `"$(Join-Path $here 'start-bridge.ps1')`""
    } else {
        $status = ([regex]::Match($listing, '(?m)^\s*Status:\s*(.+)$')).Groups[1].Value.Trim()
        $conflicts = $listing -match '(?m)^\s*Conflicts:'
        if ($status -match 'Watching' -and -not $conflicts) { Add-Result 'sync' 'ok' "$session $status" }
        elseif ($conflicts) { Add-Result 'sync' 'fail' "$session has conflicts" "mutagen sync list $session  (resolve, then mutagen sync flush $session)" }
        else { Add-Result 'sync' 'fail' "$session status: $status" "pwsh -NoProfile -File `"$(Join-Path $here 'start-bridge.ps1')`"" }
    }
} else {
    Add-Result 'sync' 'skip' 'needs mutagen and config'
}

$cdpPort = if ($config) { $config.cdpPort } else { 9222 }
$version = Get-CdpVersion -Port $cdpPort
if ($version) { Add-Result 'cdp' 'ok' "$($version.Browser) on 127.0.0.1:$cdpPort" }
else { Add-Result 'cdp' 'fail' "nothing answers on 127.0.0.1:$cdpPort" "pwsh -NoProfile -File `"$(Join-Path $here 'run-task.ps1')`" -Task chrome-start" }

# ---------------------------------------------------------------- remote host
if ($Remote) {
    if (-not $remoteOk) {
        Add-Result 'remote' 'skip' 'remote-ssh must pass first'
    } else {
        $sshPort = $config.sshReversePort
        $user = $env:USERNAME
        # One SSH round trip. Base64 keeps bash/cmd quoting and CRLF out of the way.
        $script = @"
export PATH="`$HOME/.local/bin:`$HOME/.npm-global/bin:`$PATH"
s="`$HOME/.claude/skills/local-offload"
echo "user=`$(id -un) home=`$HOME"
for c in git jq curl ss node npm claude chrome-devtools-mcp; do echo "cmd.`$c=`$(command -v `$c 2>/dev/null)"; done
echo "node=`$(node --version 2>/dev/null)"
echo "claude=`$(claude --version 2>/dev/null | head -1)"
if [ -d "`$s/.git" ]; then echo "skill=`$(git -C "`$s" rev-parse --short HEAD 2>/dev/null)"; elif [ -e "`$s" ]; then echo "skill=not-a-git-checkout"; else echo "skill="; fi
[ -f "`$HOME/.config/local-offload/remote.env" ] && echo "env=present" || echo "env="
l=`$(ss -Hltn 2>/dev/null | awk '{print `$4}')
echo "listen.ssh=`$(printf '%s\n' "`$l" | grep -cx '127.0.0.1:$sshPort')"
echo "listen.cdp=`$(printf '%s\n' "`$l" | grep -cx '127.0.0.1:$cdpPort')"
echo "mcp=`$(jq -r '.mcpServers["chrome-devtools"].args // [] | join(" ")' "`$HOME/.claude.json" 2>/dev/null)"
r=`$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p $sshPort $user@127.0.0.1 echo win-ok 2>&1 | tr -d '\r' | tail -1)
echo "towin=`$r"
echo __LOCAL_OFFLOAD_END__
"@
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script.Replace("`r`n", "`n")))
        $capture = Invoke-SshCapture -RemoteHost $config.remoteHost -Command "bash -c `"`$(echo $b64 | base64 -d)`"" -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec 40
        $raw = $capture.Output
    }
    if ($remoteOk -and -not $capture.Ok) {
        Add-Result 'remote' 'fail' "remote probe incomplete: $(if ($capture.TimedOut) { 'timed out' } else { $capture.Error.Trim() })" "ssh $($config.remoteHost) and run ~/.claude/skills/local-offload/remote/probe.sh by hand"
    } elseif ($remoteOk) {
        $kv = @{}
        foreach ($line in ($raw -split "`r?`n")) {
            if ($line -match '^([a-z.\-]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] }
        }
        $get = { param($k) if ($kv.ContainsKey($k)) { $kv[$k] } else { '' } }

        $absent = @('git', 'jq', 'curl', 'ss', 'node', 'npm' | Where-Object { -not (& $get "cmd.$_") })
        $nodeVersion = & $get 'node'
        $nodeOld = $nodeVersion -and ([int]($nodeVersion.TrimStart('v').Split('.')[0]) -lt 20)
        if ($absent.Count -eq 0 -and -not $nodeOld) { Add-Result 'remote-tools' 'ok' "git jq curl ss, node $nodeVersion" }
        else { Add-Result 'remote-tools' 'fail' "missing: $($absent -join ' ')$(if ($nodeOld) { " node $nodeVersion < 20" })" 'install with the remote package manager (ask the user first), e.g. apt-get install -y git jq curl iproute2 nodejs npm' }

        $claudeVersion = & $get 'claude'
        if ($claudeVersion) { Add-Result 'remote-claude' 'ok' $claudeVersion }
        else { Add-Result 'remote-claude' 'fail' 'Claude Code not installed on the remote' 'ask the user, then: ssh <remoteHost> "curl -fsSL https://claude.ai/install.sh | bash"; the user logs in once by running claude there' }

        $skillRev = & $get 'skill'
        $localRev = (& git -C $repo rev-parse --short HEAD 2>$null)
        if (-not $localRev) { $localRev = 'unknown (not a git checkout)' }
        if (-not $skillRev) { Add-Result 'remote-skill' 'fail' 'not installed at ~/.claude/skills/local-offload' "ssh <remoteHost> `"git clone $((& git -C $repo remote get-url origin 2>$null)) ~/.claude/skills/local-offload`"" }
        elseif ($skillRev -eq 'not-a-git-checkout') { Add-Result 'remote-skill' 'warn' 'installed, but not a git checkout (cannot compare versions)' }
        elseif ($skillRev -ne $localRev) { Add-Result 'remote-skill' 'warn' "remote at $skillRev, Windows at $localRev" 'git pull --ff-only on the side that is behind' }
        else { Add-Result 'remote-skill' 'ok' "at $skillRev (same as Windows)" }

        if (& $get 'env') { Add-Result 'remote-env' 'ok' '~/.config/local-offload/remote.env present' }
        else { Add-Result 'remote-env' 'fail' 'remote.env missing' "pwsh -NoProfile -File `"$(Join-Path $here 'handoff.ps1')`" -Format env | ssh <remoteHost> ...  (see references/deploy-local.md)" }

        $listenSsh = (& $get 'listen.ssh') -eq '1'
        $listenCdp = (& $get 'listen.cdp') -eq '1'
        if ($listenSsh -and $listenCdp) { Add-Result 'remote-listen' 'ok' "127.0.0.1:$sshPort and :$cdpPort listen on the remote" }
        else { Add-Result 'remote-listen' 'fail' "ssh port $(if ($listenSsh) { 'up' } else { 'down' }), cdp port $(if ($listenCdp) { 'up' } else { 'down' })" "double-click $(Join-Path $here 'start-bridge.cmd')  (an agent runs: pwsh -NoProfile -File `"$(Join-Path $here 'start-bridge.ps1')`")" }

        $towin = & $get 'towin'
        if ($towin -eq 'win-ok') { Add-Result 'remote-to-win' 'ok' "remote can ssh -p $sshPort $user@127.0.0.1" }
        elseif (-not $listenSsh) { Add-Result 'remote-to-win' 'skip' 'tunnel not listening' }
        else { Add-Result 'remote-to-win' 'fail' "remote -> Windows ssh: $towin" 'authorize the remote key: see phase L4 in references/deploy-local.md' }

        $mcp = & $get 'mcp'
        if ($mcp -match "127\.0\.0\.1:$cdpPort") { Add-Result 'remote-mcp' 'ok' "chrome-devtools -> $mcp" }
        else { Add-Result 'remote-mcp' 'fail' 'chrome-devtools MCP not registered (user scope)' 'ssh <remoteHost> ~/.claude/skills/local-offload/remote/setup-mcp.sh' }
    }
}

# ---------------------------------------------------------------- output
$failed = @($results | Where-Object { $_.status -eq 'fail' }).Count
if ($Json) {
    $results | ConvertTo-Json -Depth 4
} else {
    $labels = @{ ok = '[ OK ]'; fail = '[FAIL]'; warn = '[WARN]'; skip = '[ -- ]'; info = '[INFO]' }
    foreach ($result in $results) {
        Write-Host ('{0} {1,-14} {2}' -f $labels[$result.status], $result.id, $result.detail)
        if ($result.fix -and $result.status -in @('fail', 'warn')) { Write-Host ("       fix: {0}" -f $result.fix) }
    }
    Write-Host ''
    Write-Host $(if ($failed) { "$failed check(s) failed." } else { 'All checks passed.' })
}
exit $(if ($failed) { 1 } else { 0 })
