#Requires -Version 7.0
<#
.SYNOPSIS
    Read-only status probe of the working side (and, with -Reasoning, of the reasoning side).

.DESCRIPTION
    Changes nothing. Prints one line per check:
        [ OK ] id          detail
        [FAIL] id          detail
               fix: <what to run>
    Status is ok | fail | warn | skip | info. -Json prints the same as a JSON array.
    Exit code: 0 when no check failed, 1 otherwise.

    -Reasoning adds checks that run over `ssh <reasoningHost>` (one connection): tools,
    Claude Code, the skill checkout, reasoning.env, tunnel listeners, reasoning -> working side
    key auth, and the browser MCP registration.

.EXAMPLE
    pwsh -NoProfile -File .\working\probe.ps1
    pwsh -NoProfile -File .\working\probe.ps1 -Reasoning -Json
#>
[CmdletBinding()]
param(
    [Alias('Remote')][switch]$Reasoning,   # -Remote: name before the working/reasoning rename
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
Add-Result 'role' 'info' "working side (Windows $([Environment]::OSVersion.Version), user $env:USERNAME, repo $repo)"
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
    # The tunnel reaches sshd on 127.0.0.1:22; any other address is open to the network.
    $listen = @(Get-SshdListenAddress)
    if ($listen.Count -eq 0) { Add-Result 'sshd-listen' 'skip' 'sshd does not listen on port 22' }
    elseif (Test-LoopbackOnly -Address $listen) { Add-Result 'sshd-listen' 'ok' 'port 22 on loopback only' }
    else { Add-Result 'sshd-listen' 'warn' 'port 22 is open on other interfaces; the bridge needs 127.0.0.1 only' "pwsh -NoProfile -File `"$setupHost`" -SshdLoopbackOnly -Elevate  (not when the user wants SSH from the LAN)" }
}

# The network proxy (working/proxy.ps1). Only its state: the details are private.
$proxyScript = Join-Path $PSScriptRoot 'proxy.ps1'
switch (Get-ProxyState) {
    'direct' {
        if (Test-SshProxyBlock) { Add-Result 'proxy' 'warn' 'direct, but ~/.ssh/config still has the proxy block' "pwsh -NoProfile -File `"$proxyScript`" apply" }
        else { Add-Result 'proxy' 'info' 'direct (default)' }
    }
    'set' {
        if (-not (Get-ConnectExecutable)) { Add-Result 'proxy' 'fail' 'set, but connect.exe (Git for Windows) not found: ssh cannot use it' 'install Git for Windows, or set LOCAL_OFFLOAD_CONNECT' }
        elseif (-not (Test-SshProxyBlock)) { Add-Result 'proxy' 'warn' 'set, but ssh connects directly: no proxy block in ~/.ssh/config' "pwsh -NoProfile -File `"$proxyScript`" apply, then restart the bridge" }
        else { Add-Result 'proxy' 'info' 'set, ssh included' }
    }
    default { Add-Result 'proxy' 'fail' "$(Get-ProxyFilePath) is not a valid proxy URL" "ask the user to run: pwsh -NoProfile -File `"$proxyScript`" set (or clear)" }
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
        Add-Result 'schtask' 'fail' "points elsewhere: $arguments" "pwsh -NoProfile -File `"$(Join-Path $here 'run-task.ps1')`" -Task host-repair  (re-points it at this checkout; reasoning side: work-task.sh host-repair)"
    } elseif (-not $headless) {
        Add-Result 'schtask' 'warn' 'starts with a visible console that takes focus for a moment' "pwsh -NoProfile -File `"$(Join-Path $here 'run-task.ps1')`" -Task host-repair  (reasoning side: work-task.sh host-repair)"
    } else {
        Add-Result 'schtask' 'ok' "$($task.State), runs $expected"
    }
}

# The bridge runs from the installed skill, %USERPROFILE%\.claude\skills\local-offload. A
# checkout anywhere else (a development clone) must not run it: two copies with their own
# config.local.json and .state\ drift apart.
$skillLink = Join-Path $env:USERPROFILE '.claude\skills\local-offload'
$moveFix = "move the bridge there: README 'Moving the working-side checkout'"
if (Test-Path -LiteralPath (Join-Path $skillLink 'SKILL.md')) {
    $target = (Get-Item -LiteralPath $skillLink).Target
    $resolved = if ($target) { [string]@($target)[0] } else { $skillLink }
    $same = [System.IO.Path]::GetFullPath($resolved).TrimEnd('\') -ieq [System.IO.Path]::GetFullPath($repo).TrimEnd('\')
    if ($same) { Add-Result 'skill' 'ok' "bridge runs from the installed skill $skillLink" }
    else { Add-Result 'skill' 'warn' "this checkout ($repo) is not the installed skill ($skillLink)" "$moveFix" }
} else {
    $origin = (& git -C $repo remote get-url origin 2>$null)
    Add-Result 'skill' 'warn' "skill not installed at $skillLink; the bridge runs from $repo" "git clone $(if ($origin) { $origin } else { '<repository URL>' }) '$skillLink', then pwsh -NoProfile -File '$skillLink\working\run-task.ps1' -Task self-update, then $moveFix"
}

# ---------------------------------------------------------------- config + bridge
if (-not $config) {
    Add-Result 'config' 'fail' 'working/config.local.json missing' "pwsh -NoProfile -File `"$(Join-Path $here 'init-config.ps1')`" -ReasoningHost <host> -WorkingDevRoot <windows dir> -ReasoningDevRoot <linux dir>"
} else {
    $missing = @()
    if (-not $config.reasoningHost) { $missing += 'reasoningHost' }
    if (-not $config.workingDevRoot -or -not (Test-Path -LiteralPath $config.workingDevRoot)) { $missing += 'workingDevRoot' }
    if (-not $config.reasoningDevRoot) { $missing += 'reasoningDevRoot' }
    foreach ($project in $config.projects) {
        if (-not (Test-Path -LiteralPath $project.workingPath)) { $missing += "project $($project.name): $($project.workingPath) does not exist" }
    }
    if ($missing.Count) {
        Add-Result 'config' 'fail' "missing: $($missing -join ', ')" "pwsh -NoProfile -File `"$(Join-Path $here 'init-config.ps1')`" -<Field> <value>"
    } else {
        Add-Result 'config' 'ok' "$($config.reasoningHost); dev folders $($config.workingDevRoot) <-> $($config.reasoningDevRoot)"
    }
    if ($config.projects.Count -eq 0) {
        Add-Result 'projects' 'info' 'no project paired yet; run reasoning/pair.sh in a project folder on the reasoning side'
    } else {
        Add-Result 'projects' 'ok' (($config.projects | ForEach-Object { "$($_.name) ($($_.reasoningPath) <-> $($_.workingPath))" }) -join '; ')
        # Every paired folder belongs in the mirror root, apart from the user's own checkouts.
        $sep = [IO.Path]::DirectorySeparatorChar
        $root = if ($config.mirrorRoot) { [IO.Path]::GetFullPath($config.mirrorRoot).TrimEnd($sep) + $sep } else { '' }
        $outside = @($config.projects | Where-Object {
                -not $root -or -not ([IO.Path]::GetFullPath($_.workingPath).TrimEnd($sep) + $sep).StartsWith($root, [StringComparison]::OrdinalIgnoreCase) })
        if ($outside.Count) {
            Add-Result 'mirror-root' 'warn' "outside the mirror root $($config.mirrorRoot): $(($outside | ForEach-Object { $_.name }) -join ', ')" 'reasoning/pair.sh --relocate in each project folder on the reasoning side'
        }
    }
}

$remoteOk = $false
if ($config -and $config.reasoningHost -and $ssh) {
    $probe = Invoke-SshCapture -ReasoningHost $config.reasoningHost -Command 'echo local-offload-ok' -Sentinel 'local-offload-ok' -TimeoutSec 20
    if ($probe.Ok) {
        $remoteOk = $true
        Add-Result 'reasoning-ssh' 'ok' "ssh $($config.reasoningHost) works without a password"
    } else {
        $reason = if ($probe.TimedOut) { 'timed out' } else { (($probe.Error + $probe.Output) -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) }
        Add-Result 'reasoning-ssh' 'fail' "ssh $($config.reasoningHost): $reason" 'the user must install this machine''s public key on the reasoning side once (needs their password); see references/deploy-working.md'
    }
} else {
    Add-Result 'reasoning-ssh' 'skip' 'needs config.reasoningHost'
}

$state = Read-StateJson -Name 'ssh-tunnel.json'
if (Get-TrackedProcess -State $state) {
    Add-Result 'tunnel' 'ok' "PID $($state.pid) -> $($state.reasoningHost)"
} else {
    Add-Result 'tunnel' 'fail' 'reverse tunnel not running' "double-click $(Join-Path $here 'start-bridge.cmd')  (an agent runs: pwsh -NoProfile -File `"$(Join-Path $here 'start-bridge.ps1')`")"
}

# Bridge processes that no state file tracks (left over by an interrupted start or stop):
# they hold ports and logs, so start-bridge cannot replace them. stop-bridge stops them;
# Stop-Process from a desktop PowerShell often cannot (see references/recovery.md).
$untracked = @()
$processTable = Get-ProcessTable
$trackedMain = Get-TrackedProcess -State $state
$trackedExt = (Get-ExtensionTunnel).Process
$trackedWatchdog = Get-BridgeWatchdog
foreach ($kind in 'main', 'ext', 'watchdog') {
    $trackedId = switch ($kind) {
        'main' { if ($trackedMain) { $trackedMain.Id } else { 0 } }
        'ext' { if ($trackedExt) { $trackedExt.Id } else { 0 } }
        default { if ($trackedWatchdog) { $trackedWatchdog.Id } else { 0 } }
    }
    $label = @{ main = 'tunnel'; ext = 'extension tunnel'; watchdog = 'watchdog' }[$kind]
    foreach ($process in @(Find-UntrackedBridgeProcess -Kind $kind -Config $config -TrackedId $trackedId -Processes $processTable)) {
        $untracked += "$label PID $($process.Id)$(if ($process.Specs.Count) { " ($($process.Specs -join ' '))" })"
    }
}
$stopBridge = "double-click $(Join-Path $here 'stop-bridge.cmd'), then the start shortcut  (an agent runs: pwsh -NoProfile -File `"$(Join-Path $here 'stop-bridge.ps1')`")"
if ($untracked.Count) { Add-Result 'untracked' 'warn' "running without a state file: $($untracked -join '; ')" $stopBridge }
else { Add-Result 'untracked' 'ok' 'no bridge process runs untracked' }

# The projects an extension keeps in sync (syncProjects) -> the extension's name.
$syncNeededBy = @{}
if ($config) {
    foreach ($ext in (Get-Extensions -Config $config)) {
        if (-not $ext.enabled -or $ext.error) { continue }
        foreach ($name in $ext.syncProjects) { $syncNeededBy[$name] = $ext.name }
    }
    if (Get-LegacySyncWarning -Config $config) {
        $legacy = @($config.projects | Where-Object { $null -ne $_.legacySyncOnStart } | ForEach-Object { $_.name })
        Add-Result 'sync-on-start' 'warn' "syncOnStart is no longer used and resumes nothing: $($legacy -join ', ')" "list the project in syncProjects of the extension that needs it (docs/extending.md), then delete syncOnStart from $($config.configPath)"
    }
}

if ($mutagen -and $config -and $config.projects.Count) {
    foreach ($project in $config.projects) {
        $id = "sync:$($project.name)"
        $session = Get-MutagenSessionName -WorkingProjectPath $project.workingPath
        $listing = (& $mutagen sync list $session 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0) {
            # Normal until the project's first init: the bridge creates no project session.
            Add-Result $id $(if ($syncNeededBy[$project.name]) { 'warn' } else { 'info' }) "no Mutagen session $session yet$(if ($syncNeededBy[$project.name]) { ", though extension $($syncNeededBy[$project.name]) needs it" })" "reasoning side, in the project folder: pair.sh --init"
            continue
        }
        $status = ([regex]::Match($listing, '(?m)^\s*Status:\s*(.+)$')).Groups[1].Value.Trim()
        $conflicts = $listing -match '(?m)^\s*Conflicts:'
        if ($status -match 'Watching' -and -not $conflicts) { Add-Result $id 'ok' "$session $status" }
        elseif ($conflicts) { Add-Result $id 'fail' "$session has conflicts" "mutagen sync list $session  (resolve, then mutagen sync flush $session)" }
        elseif ($status -match 'Paused' -and $syncNeededBy[$project.name]) { Add-Result $id 'warn' "$session paused, though extension $($syncNeededBy[$project.name]) needs it" "run-task.ps1 -Task sync-resume -Project $($project.name)" }
        elseif ($status -match 'Paused') { Add-Result $id 'info' "$session paused (resumed by the project init)" "reasoning side, in the project folder: pair.sh --init" }
        else { Add-Result $id 'fail' "$session status: $status" "run-task.ps1 -Task sync-resume -Project $($project.name)" }
    }
} else {
    Add-Result 'sync' 'skip' 'needs mutagen and at least one paired project'
}

if ($config) {
    $extensions = Get-Extensions -Config $config   # a List already; @() would nest it
    $invalid = @($extensions | Where-Object { $_.error })
    $forwarding = @(Get-ExtensionForwardSpecs -Config $config)
    $extTunnel = Get-ExtensionTunnel
    $unpaired = @($syncNeededBy.Keys | Where-Object { -not (Select-ConfigProject -Config $config -Name $_) } | Sort-Object)
    if (-not $extensions.Count) {
        Add-Result 'extensions' 'info' "none (add tools under $($config.extensionsPath); see docs/extending.md)"
    } elseif ($invalid.Count) {
        Add-Result 'extensions' 'fail' (($invalid | ForEach-Object { "$($_.name): $($_.error)" }) -join '; ') "fix the extension.json under $($config.extensionsPath), then run-task.ps1 -Task ext-reload"
    } elseif ($forwarding.Count -and -not $extTunnel.Process) {
        Add-Result 'extensions' 'warn' "extension tunnel not running ($($forwarding -join ' '))" 'run-task.ps1 -Task ext-reload'
    } elseif ($unpaired.Count) {
        Add-Result 'extensions' 'warn' "syncProjects names projects that are not paired: $(($unpaired | ForEach-Object { "$_ (extension $($syncNeededBy[$_]))" }) -join ', ')" 'fix the name in extension.json, or pair the project: reasoning side, in the project folder: pair.sh --init'
    } else {
        Add-Result 'extensions' 'ok' (($extensions | ForEach-Object { "$($_.name)$(if (-not $_.enabled) { ' (disabled)' })" }) -join ', ')
    }
}

$cdpPort = if ($config) { $config.cdpPort } else { 9222 }
$version = Get-CdpVersion -Port $cdpPort
if ($version) { Add-Result 'cdp' 'ok' "$($version.Browser) on 127.0.0.1:$cdpPort" }
else { Add-Result 'cdp' 'info' "debug Chrome not running; the reasoning side starts it when it needs the browser (or: run-task.ps1 -Task chrome-start)" }

# ---------------------------------------------------------------- reasoning side
if ($Reasoning) {
    if (-not $remoteOk) {
        Add-Result 'reasoning' 'skip' 'reasoning-ssh must pass first'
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
if [ -d "`$s/.git" ]; then echo "skill=`$(git -C "`$s" describe --tags --always --match 'v[0-9]*' 2>/dev/null)"; elif [ -e "`$s" ]; then echo "skill=not-a-git-checkout"; else echo "skill="; fi
echo "protocol=`$(tr -d '[:space:]' < "`$s/PROTOCOL" 2>/dev/null)"
[ -f "`$HOME/.config/local-offload/reasoning.env" ] && echo "env=present" || echo "env="
l=`$(ss -Hltn 2>/dev/null | awk '{print `$4}')
echo "listen.ssh=`$(printf '%s\n' "`$l" | grep -cx '127.0.0.1:$sshPort')"
echo "listen.cdp=`$(printf '%s\n' "`$l" | grep -cx '127.0.0.1:$cdpPort')"
echo "mcp=`$(jq -r '.mcpServers["chrome-devtools"].args // [] | join(" ")' "`$HOME/.claude.json" 2>/dev/null)"
r=`$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p $sshPort $user@127.0.0.1 echo win-ok 2>&1 | tr -d '\r' | tail -1)
echo "towin=`$r"
echo __LOCAL_OFFLOAD_END__
"@
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script.Replace("`r`n", "`n")))
        $capture = Invoke-SshCapture -ReasoningHost $config.reasoningHost -Command "bash -c `"`$(echo $b64 | base64 -d)`"" -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec 40
        $raw = $capture.Output
    }
    if ($remoteOk -and -not $capture.Ok) {
        Add-Result 'reasoning' 'fail' "reasoning-side probe incomplete: $(if ($capture.TimedOut) { 'timed out' } else { $capture.Error.Trim() })" "ssh $($config.reasoningHost) and run ~/.claude/skills/local-offload/reasoning/probe.sh by hand"
    } elseif ($remoteOk) {
        $kv = @{}
        foreach ($line in ($raw -split "`r?`n")) {
            if ($line -match '^([a-z.\-]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] }
        }
        $get = { param($k) if ($kv.ContainsKey($k)) { $kv[$k] } else { '' } }

        $absent = @('git', 'jq', 'curl', 'ss', 'node', 'npm' | Where-Object { -not (& $get "cmd.$_") })
        $nodeVersion = & $get 'node'
        $nodeOld = $nodeVersion -and ([int]($nodeVersion.TrimStart('v').Split('.')[0]) -lt 20)
        if ($absent.Count -eq 0 -and -not $nodeOld) { Add-Result 'reasoning-tools' 'ok' "git jq curl ss, node $nodeVersion" }
        else { Add-Result 'reasoning-tools' 'fail' "missing: $($absent -join ' ')$(if ($nodeOld) { " node $nodeVersion < 20" })" 'install with the reasoning side''s package manager (ask the user first), e.g. apt-get install -y git jq curl iproute2 nodejs npm' }

        $claudeVersion = & $get 'claude'
        if ($claudeVersion) { Add-Result 'reasoning-claude' 'ok' $claudeVersion }
        else { Add-Result 'reasoning-claude' 'fail' 'Claude Code not installed on the reasoning side' 'ask the user, then: ssh <reasoningHost> "curl -fsSL https://claude.ai/install.sh | bash"; the user logs in once by running claude there' }

        # Versions for display, from git describe: the release tag (v1.0.0), commits past it
        # (v1.0.0-2-gabc1234), or before the first release the short commit, marked.
        $releaseLabel = { param($rev) if ($rev -match '^v\d') { $rev } elseif ($rev -and $rev -ne 'not-a-git-checkout') { "$rev (no release tag)" } else { $rev } }
        $skillRev = & $releaseLabel (& $get 'skill')
        $localRev = (& git -C $repo describe --tags --always --match 'v[0-9]*' 2>$null)
        $localRev = if ($localRev) { & $releaseLabel $localRev } else { 'unknown' }
        if (-not $skillRev) { Add-Result 'reasoning-skill' 'fail' 'not installed at ~/.claude/skills/local-offload' "ssh <reasoningHost> `"git clone $((& git -C $repo remote get-url origin 2>$null)) ~/.claude/skills/local-offload && ~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning`"" }
        else {
            Add-Result 'reasoning-skill' 'ok' "installed at $skillRev"
            # The sides must speak the same protocol (the PROTOCOL file); commits may differ.
            $localProtocolFile = Join-Path $repo 'PROTOCOL'
            $localProtocol = if (Test-Path -LiteralPath $localProtocolFile) { (Get-Content -LiteralPath $localProtocolFile -Raw).Trim() } else { '0' }
            $reasoningProtocol = & $get 'protocol'
            if ($reasoningProtocol -notmatch '^\d+$') { $reasoningProtocol = '0' }
            if (-not ($localProtocol -match '^\d+$')) { $localProtocol = '0' }
            $detail = "reasoning side $reasoningProtocol ($skillRev), working side $localProtocol ($localRev)"
            if ([int]$reasoningProtocol -eq [int]$localProtocol) { Add-Result 'protocol' 'ok' "$localProtocol; reasoning side at $skillRev, working side at $localRev" }
            elseif ([int]$reasoningProtocol -lt [int]$localProtocol) { Add-Result 'protocol' 'fail' $detail 'on the reasoning side: ~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning (an install without it: git -C ~/.claude/skills/local-offload pull --ff-only)' }
            else { Add-Result 'protocol' 'fail' $detail 'update the working-side checkout: run-task.ps1 -Task self-update' }
        }

        if (& $get 'env') { Add-Result 'reasoning-env' 'ok' '~/.config/local-offload/reasoning.env present' }
        else { Add-Result 'reasoning-env' 'fail' 'reasoning.env missing' "pwsh -NoProfile -File `"$(Join-Path $here 'handoff.ps1')`" -Format env | ssh <reasoningHost> ...  (see references/deploy-working.md)" }

        $listenSsh = (& $get 'listen.ssh') -eq '1'
        $listenCdp = (& $get 'listen.cdp') -eq '1'
        if ($listenSsh -and $listenCdp) { Add-Result 'reasoning-listen' 'ok' "127.0.0.1:$sshPort and :$cdpPort listen on the reasoning side" }
        else { Add-Result 'reasoning-listen' 'fail' "ssh port $(if ($listenSsh) { 'up' } else { 'down' }), cdp port $(if ($listenCdp) { 'up' } else { 'down' })" "double-click $(Join-Path $here 'start-bridge.cmd')  (an agent runs: pwsh -NoProfile -File `"$(Join-Path $here 'start-bridge.ps1')`")" }

        $towin = & $get 'towin'
        if ($towin -eq 'win-ok') { Add-Result 'reasoning-to-working' 'ok' "the reasoning side can ssh -p $sshPort $user@127.0.0.1" }
        elseif (-not $listenSsh) { Add-Result 'reasoning-to-working' 'skip' 'tunnel not listening' }
        else { Add-Result 'reasoning-to-working' 'fail' "reasoning -> working side ssh: $towin" 'authorize the reasoning side''s key: see phase 4 of references/deploy-working.md' }

        $mcp = & $get 'mcp'
        if ($mcp -match "127\.0\.0\.1:$cdpPort") { Add-Result 'reasoning-mcp' 'ok' "chrome-devtools -> $mcp" }
        else { Add-Result 'reasoning-mcp' 'fail' 'chrome-devtools MCP not registered (user scope)' 'ssh <reasoningHost> ~/.claude/skills/local-offload/reasoning/setup-claude.sh' }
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
