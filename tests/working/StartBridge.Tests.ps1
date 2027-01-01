# start-bridge.ps1 says the bridge is up only when the reasoning side reached this computer
# through the tunnel. Most tests run the whole script, from a copy of working\ (its .state\ and
# logs stay in $TestDrive), with a fake ssh and a fake mutagen first on PATH.
BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    $script:SavedProfile = $env:USERPROFILE
    $script:SavedPath = $env:PATH
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    New-Item -ItemType Directory -Path $env:USERPROFILE -Force | Out-Null
    . (Join-Path $script:WorkingDir 'common.ps1')

    # Appended to the copy of common.ps1: short waits, no WMI, and a local sshd the test decides on.
    $script:Overrides = @'

# The fake ssh of Windows starts a pwsh for each call.
$script:TunnelVerifySec = if ($IsWindows) { 15 } else { 4 }
$script:RunningTunnelVerifySec = if ($IsWindows) { 10 } else { 2 }
$script:ExtensionVerifySec = if ($IsWindows) { 10 } else { 2 }
function Test-LocalSshd { return -not (Test-Path -LiteralPath (Join-Path $env:LO_FAKE_DIR 'sshd-down')) }
function Start-DetachedCommand {
    param([string]$Name, [string]$Command, [string]$WorkingDirectory, [string]$LogPath, [ref]$LogPathUsed)
    Add-Content -LiteralPath (Join-Path $env:LO_FAKE_DIR 'detached.log') -Value $Name
    if (Test-Path -LiteralPath (Join-Path $env:LO_FAKE_DIR "no-$Name")) { return 0 }
    $process = Invoke-WithoutInheritedStdHandles { Start-HeadlessProcess -FilePath (Get-Command ssh).Source -ArgumentList @('-N', "detached-$Name") }
    return [int]$process.Id
}
'@
    # kernel32 and CIM exist on Windows only.
    $script:PortableOverrides = @'

function Invoke-WithoutInheritedStdHandles { param([scriptblock]$Action) & $Action }
function Get-ProcessTable { return @() }
foreach ($name in 'Get-Service', 'Get-CimInstance', 'Get-ScheduledTask', 'Get-NetTCPConnection') { Set-Item -Path "function:$name" -Value { } }
function Test-IsElevated { return $false }
function Stop-ProcessTree {
    param([int]$ProcessId)
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 50 -and (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 100 }
    return (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue))
}
'@

    # The fake ssh, by files in its folder. As a tunnel (-N) it stays alive without ever
    # connecting, or prints tunnel-exit as its error and ends. As a one-off call it fails with
    # `down`; otherwise a port check prints `ports` (`ports-after` once a new tunnel started)
    # and the proxy check prints `proxy`.
    $script:FakeSshUnix = @'
#!/bin/sh
d=$(dirname "$0")
log= previous=
for a; do [ "$previous" != -E ] || log=$a; previous=$a; done
case " $* " in
  *" -N "*)
    echo $$ >>"$d/pids"
    case "$*" in *detached-*) exec sleep 90 ;; esac
    echo "$*" >>"$d/tunnels.log"
    [ ! -e "$d/tunnel-exit" ] || { cat "$d/tunnel-exit" >"$log"; exit 255; }
    exec sleep 90 ;;
esac
[ ! -e "$d/down" ] || { echo 'ssh: connect to host reasoning.example port 22: Connection timed out' >&2; exit 255; }
case "$*" in
  */dev/tcp/*) if [ -e "$d/ports-after" ] && [ -e "$d/tunnels.log" ]; then cat "$d/ports-after"; else cat "$d/ports"; fi ;;
  *proxy.sh*) [ ! -e "$d/proxy-down" ] || exit 255; cat "$d/proxy" ;;
esac
echo __LOCAL_OFFLOAD_END__
'@
    $script:FakeSshWindows = @'
$d = $PSScriptRoot
$all = $args -join ' '
$index = [Array]::IndexOf($args, '-E')
if ($args -ccontains '-N') {
    Add-Content -LiteralPath "$d\pids" -Value $PID
    if ($all -match 'detached-') { Start-Sleep -Seconds 90; exit 0 }
    Add-Content -LiteralPath "$d\tunnels.log" -Value $all
    if (Test-Path -LiteralPath "$d\tunnel-exit") { Copy-Item -LiteralPath "$d\tunnel-exit" -Destination $args[$index + 1] -Force; exit 255 }
    Start-Sleep -Seconds 90
    exit 0
}
if (Test-Path -LiteralPath "$d\down") { [Console]::Error.WriteLine('ssh: connect to host reasoning.example port 22: Connection timed out'); exit 255 }
if ($all -match '/dev/tcp/') {
    if ((Test-Path -LiteralPath "$d\ports-after") -and (Test-Path -LiteralPath "$d\tunnels.log")) { Get-Content -LiteralPath "$d\ports-after" } else { Get-Content -LiteralPath "$d\ports" }
} elseif ($all -match 'proxy\.sh') {
    if (Test-Path -LiteralPath "$d\proxy-down") { exit 255 }
    Get-Content -LiteralPath "$d\proxy"
}
'__LOCAL_OFFLOAD_END__'
'@

    # A fresh copy and fake folder. $script:Bridge: Dir (the copy), Fake (the fakes' folder).
    function script:New-Bridge {
        $root = Join-Path $TestDrive ('bridge-' + [guid]::NewGuid().ToString('N'))
        $dir = Join-Path $root 'working'
        $fake = Join-Path $root 'fake'
        New-Item -ItemType Directory -Path $dir, $fake, (Join-Path $dir '.state') -Force | Out-Null
        Copy-Item -Path (Join-Path $script:WorkingDir '*.ps1') -Destination $dir
        $extra = $script:Overrides + $(if (-not $IsWindows) { $script:PortableOverrides })
        [System.IO.File]::AppendAllText((Join-Path $dir 'common.ps1'), $extra)
        if ($IsWindows) {
            [System.IO.File]::WriteAllText((Join-Path $fake 'fake-ssh.ps1'), $script:FakeSshWindows)
            [System.IO.File]::WriteAllText((Join-Path $fake 'ssh.cmd'), "@echo off`r`n`"$(Get-PwshExecutable)`" -NoProfile -NonInteractive -File `"%~dp0fake-ssh.ps1`" %*`r`n")
            $lines = '@echo off', 'if "%2"=="list" echo Status: [Paused]', 'if "%2"=="resume" >>"%~dp0resumed.log" echo %3', 'exit /b 0'
            [System.IO.File]::WriteAllText((Join-Path $fake 'mutagen.cmd'), ($lines -join "`r`n") + "`r`n")
        } else {
            [System.IO.File]::WriteAllText((Join-Path $fake 'ssh'), $script:FakeSshUnix.Replace("`r`n", "`n") + "`n")
            $lines = '#!/bin/sh', '[ "$2" != list ] || echo "Status: [Paused]"', '[ "$2" != resume ] || echo "$3" >>"$(dirname "$0")/resumed.log"'
            [System.IO.File]::WriteAllText((Join-Path $fake 'mutagen'), ($lines -join "`n") + "`n")
            chmod +x (Join-Path $fake 'ssh') (Join-Path $fake 'mutagen')
        }
        $script:Bridge = [pscustomobject]@{ Dir = $dir; Fake = $fake }
        Set-Fake ports "OPEN=2222`nBANNER=1`nOPEN=9222"
        Set-Fake proxy 'PROXY=direct'
        $env:LO_FAKE_DIR = $fake
        $env:PATH = $fake + [System.IO.Path]::PathSeparator + $script:SavedPath
    }
    function script:Set-Fake {
        param([string]$Name, [string]$Text = '')
        [System.IO.File]::WriteAllText((Join-Path $script:Bridge.Fake $Name), $Text + "`n")
    }
    function script:Get-FakeLines {
        param([string]$Name)
        $path = Join-Path $script:Bridge.Fake $Name
        if (Test-Path -LiteralPath $path) { @(Get-Content -LiteralPath $path) } else { @() }
    }
    # A process that runs until the test ends, recorded as the main tunnel.
    function script:Start-OldTunnel {
        $info = [System.Diagnostics.ProcessStartInfo]::new((Get-Command ssh).Source)
        foreach ($argument in '-N', 'detached-old') { $info.ArgumentList.Add($argument) }
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $process = [System.Diagnostics.Process]::Start($info)
        Set-BridgeState ([pscustomobject]@{ pid = $process.Id; reasoningHost = 'reasoning.example'; startedAt = $process.StartTime.ToString('o') })
        return $process
    }
    function script:Set-BridgeState {
        param($Value)
        [System.IO.File]::WriteAllText((Join-Path $script:Bridge.Dir '.state/ssh-tunnel.json'), (ConvertTo-Json $Value))
    }
    function script:Get-BridgeState {
        param([string]$Name = 'ssh-tunnel.json')
        $path = Join-Path $script:Bridge.Dir ".state/$Name"
        if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json }
    }
    function script:Test-Running {
        param($State)
        return ($null -ne $State -and $null -ne (Get-Process -Id $State.pid -ErrorAction SilentlyContinue))
    }
    # Runs the copy's start-bridge.ps1 and returns ExitCode and Output.
    function script:Invoke-StartBridge {
        param([string]$ConfigPath = (New-TestConfig), [string[]]$Arguments = @())
        $lines = @(& (Get-PwshExecutable) -NoProfile -NonInteractive -File (Join-Path $script:Bridge.Dir 'start-bridge.ps1') -Headless -ConfigPath $ConfigPath @Arguments 2>&1 | ForEach-Object { "$_" })
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($lines -join "`n") }
    }
    function script:New-ExtensionConfig {
        param([hashtable]$Manifest, [hashtable[]]$Projects = @())
        $path = New-TestConfig -Projects $Projects
        $dir = Join-Path (Split-Path -Parent $path) 'extensions/tool'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'extension.json'), (ConvertTo-Json -InputObject (@{ schema = 1 } + $Manifest) -Depth 5))
        return $path
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
    $env:PATH = $script:SavedPath
    Remove-Item Env:LO_FAKE_DIR -ErrorAction SilentlyContinue
}

Describe 'start-bridge.ps1' {
    BeforeEach { New-Bridge }
    AfterEach {
        foreach ($id in (Get-FakeLines pids)) { Stop-Process -Id ([int]$id) -Force -ErrorAction SilentlyContinue }
    }

    It 'is green when the local sshd answers through the tunnel' {
        $result = Invoke-StartBridge
        $result.Output | Should -Match 'OK  桥接已就绪'
        $result.ExitCode | Should -Be 0
        Test-Running (Get-BridgeState) | Should -BeTrue
        (Get-BridgeState 'bridge.json').pid | Should -Be (Get-BridgeState).pid
    }

    It 'fails while ssh stays alive but never connects, and leaves a lost tunnel to the watchdog' {
        Set-Fake down
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Not -Match '就绪'
        $result.Output | Should -Match '失败  桥接未连通'
        $result.Output | Should -Match '连不上推理端 reasoning\.example：.*Connection timed out'
        $result.Output | Should -Match '网络恢复后会自动重连'
        # State file without a running process: what the watchdog takes for a lost connection.
        Get-BridgeState | Should -Not -BeNullOrEmpty
        Test-Running (Get-BridgeState) | Should -BeFalse
        Test-Running (Get-BridgeState 'watchdog.json') | Should -BeTrue
        Get-BridgeState 'bridge.json' | Should -Not -BeNullOrEmpty
    }

    It 'leaves the state file too when ssh ends at once (no DNS), and shows its error' {
        Set-Fake down
        Set-Fake tunnel-exit 'ssh: Could not resolve hostname reasoning.example: Name or service not known'
        $config = New-TestConfig
        $result = Invoke-StartBridge -ConfigPath $config
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Not -Match '就绪'
        $result.Output | Should -Match '连不上推理端 reasoning\.example：ssh: Could not resolve hostname'
        $result.Output | Should -Match '网络恢复后会自动重连'
        Get-BridgeState | Should -Not -BeNullOrEmpty
        (Get-BridgeState 'bridge.json').pid | Should -Be (Get-BridgeState).pid
        Get-FakeLines detached.log | Should -Be @('watchdog')
        # The real watchdog, on what this start left behind.
        & (Get-PwshExecutable) -NoProfile -NonInteractive -File (Join-Path $script:Bridge.Dir 'bridge-watchdog.ps1') -ConfigPath $config -DryRun *> $null
        Get-Content -LiteralPath (Join-Path $script:Bridge.Dir '.state/watchdog.log') -Raw | Should -Match 'would reconnect the tunnel'
    }

    It 'does not promise to reconnect when the watchdog did not start' {
        Set-Fake down
        Set-Fake tunnel-exit 'ssh: Could not resolve hostname'
        Set-Fake no-watchdog
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Not -Match '网络恢复后会自动重连'
        $result.Output | Should -Match '不会自动重连'
    }

    It 'starts no watchdog and leaves no state file of a dead tunnel with tunnelReconnect off' {
        Set-Fake down
        Set-Fake tunnel-exit 'ssh: Could not resolve hostname'
        $result = Invoke-StartBridge -ConfigPath (New-TestConfig -Extra @{ tunnelReconnect = $false })
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Not -Match '网络恢复后会自动重连'
        Get-FakeLines detached.log | Should -BeNullOrEmpty
        Get-BridgeState | Should -BeNullOrEmpty
    }

    It 'starts no watchdog for a configuration error' {
        $result = Invoke-StartBridge -ConfigPath (New-TestConfig -Extra @{ reasoningHost = '' })
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'reasoningHost'
        $result.Output | Should -Not -Match '自动重连'
        Get-FakeLines detached.log | Should -BeNullOrEmpty
    }

    It 'fails when only one of the two ports is forwarded, and names the other' {
        Set-Fake ports "OPEN=2222`nBANNER=1"
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Not -Match '就绪'
        $result.Output | Should -Match '能连上推理端，但端口 9222 没有转发到本机'
    }

    It 'fails when the forwards work but the local sshd does not answer, and keeps the tunnel' {
        Set-Fake ports "OPEN=2222`nOPEN=9222"
        Set-Fake sshd-down
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Not -Match '桥接已就绪|就绪，有警告'
        $result.Output | Should -Match '本机 sshd（127\.0\.0\.1:22）没有应答'
        Test-Running (Get-BridgeState) | Should -BeTrue
    }

    It 'replaces a running tunnel that does not work, once' {
        $old = Start-OldTunnel
        # A listener that leads nowhere: a stale session on the reasoning side.
        Set-Fake ports "OPEN=2222`nOPEN=9222"
        Set-Fake ports-after "OPEN=2222`nBANNER=1`nOPEN=9222"
        $result = Invoke-StartBridge
        $result.Output | Should -Match 'OK  桥接已就绪'
        $result.ExitCode | Should -Be 0
        $old.WaitForExit(5000) | Should -BeTrue
        (Get-BridgeState).pid | Should -Not -Be $old.Id
        Test-Running (Get-BridgeState) | Should -BeTrue
        @(Get-FakeLines tunnels.log).Count | Should -Be 1
    }

    It 'leaves a running tunnel alone while the reasoning side cannot be reached' {
        $old = Start-OldTunnel
        Set-Fake down
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Not -Match '就绪'
        $old.HasExited | Should -BeFalse
        (Get-BridgeState).pid | Should -Be $old.Id
        Get-FakeLines tunnels.log | Should -BeNullOrEmpty
    }

    It 'leaves a running tunnel alone when it is the local sshd that does not answer' {
        $old = Start-OldTunnel
        Set-Fake ports "OPEN=2222`nOPEN=9222"
        Set-Fake sshd-down
        (Invoke-StartBridge).ExitCode | Should -Be 1
        $old.HasExited | Should -BeFalse
        Get-FakeLines tunnels.log | Should -BeNullOrEmpty
    }

    It 'promises no reconnect for a running tunnel it leaves alone with a port missing' {
        $old = Start-OldTunnel
        Set-Fake ports 'OPEN=2222'
        Set-Fake sshd-down
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 1
        $old.HasExited | Should -BeFalse
        $result.Output | Should -Match '端口 9222 没有转发到本机.*本机 sshd（127\.0\.0\.1:22）也没有应答'
        $result.Output | Should -Not -Match '恢复后会自动重连'
    }

    It 'waits for another start, then gives up with an error, and touches nothing' {
        $lock = [System.IO.File]::Open((Join-Path $script:Bridge.Dir '.state/start-bridge.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        try { $result = Invoke-StartBridge -Arguments '-LockWaitSec', '1' } finally { $lock.Dispose() }
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match '另一个 start-bridge\.ps1 正在启动桥接'
        $result.Output | Should -Not -Match '就绪'
        Get-FakeLines tunnels.log | Should -BeNullOrEmpty
        Get-FakeLines detached.log | Should -BeNullOrEmpty
    }

    It 'warns when the reasoning side does not answer the proxy check' {
        Set-Fake proxy-down
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 3
        $result.Output | Should -Match '就绪，有警告'
        $result.Output | Should -Match '警告：推理端代理状态未知'
    }

    It 'does not warn about a reasoning side without the proxy check' {
        Set-Fake proxy '  proxy.sh status        prints PROXY=direct, PROXY=set or PROXY=invalid'
        $result = Invoke-StartBridge
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match '推理端 未知'
    }

    It 'is yellow, with a text of its own, when only an extension has a problem' {
        $result = Invoke-StartBridge -ConfigPath (New-ExtensionConfig @{ forwards = @(@{ port = 4000 }) })
        $result.ExitCode | Should -Be 3
        $result.Output | Should -Match '桥接已就绪，扩展有问题'
        $result.Output | Should -Match '扩展：tool（有问题）'
        $result.Output | Should -Match '(?m)^扩展 tool：.*4000'
        Test-Running (Get-BridgeState 'ext-tunnel.json') | Should -BeTrue
    }

    It 'lists the extensions in one line, and resumes the projects they need' {
        Set-Fake ports "OPEN=2222`nBANNER=1`nOPEN=9222`nOPEN=4000"
        $config = New-ExtensionConfig @{ forwards = @(@{ port = 4000 }); syncProjects = @('site') } -Projects @{ name = 'site'; workingPath = (Join-Path $TestDrive 'site'); reasoningPath = '/srv/site' }
        $result = Invoke-StartBridge -ConfigPath $config
        $result.Output | Should -Match 'OK  桥接已就绪'
        $result.Output | Should -Match '扩展：tool（端口 4000 已转发，同步 site）'
        $result.Output | Should -Not -Match '(?m)^  (扩展隧道|同步)：'
        $result.ExitCode | Should -Be 0
        @(Get-FakeLines resumed.log).Count | Should -Be 1
    }

    It 'resumes them on a reconnect, but not with -SkipMutagen alone' {
        $config = New-ExtensionConfig @{ syncProjects = @('site') } -Projects @{ name = 'site'; workingPath = (Join-Path $TestDrive 'site'); reasoningPath = '/srv/site' }
        (Invoke-StartBridge -ConfigPath $config -Arguments '-SkipMutagen').ExitCode | Should -Be 0
        Get-FakeLines resumed.log | Should -BeNullOrEmpty
        (Invoke-StartBridge -ConfigPath $config -Arguments '-SkipMutagen', '-Reconnect').ExitCode | Should -Be 0
        @(Get-FakeLines resumed.log).Count | Should -Be 1
    }

    It 'warns about the dropped project field syncOnStart' {
        $config = New-TestConfig -Projects @{ name = 'site'; workingPath = (Join-Path $TestDrive 'site'); reasoningPath = '/srv/site'; syncOnStart = $true }
        $result = Invoke-StartBridge -ConfigPath $config
        $result.ExitCode | Should -Be 3
        $result.Output | Should -Match '警告：项目 site 的 syncOnStart .*syncProjects'
        Get-FakeLines resumed.log | Should -BeNullOrEmpty
    }

    It 'is not green without a tunnel to verify (-SkipTunnel)' {
        $result = Invoke-StartBridge -Arguments '-SkipTunnel'
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match '隧道未启动（-SkipTunnel）'
        $result.Output | Should -Not -Match '桥接已就绪'
    }
}

Describe 'probe.ps1 and the projects extensions need' {
    BeforeEach { New-Bridge }

    It 'warns about a paused one, an unpaired one and the dropped field; other paused projects are normal' {
        $projects = @(foreach ($name in 'site', 'other') { @{ name = $name; workingPath = (Join-Path $TestDrive $name); reasoningPath = "/srv/$name" } })
        $projects[1].syncOnStart = $true
        $config = New-ExtensionConfig @{ syncProjects = @('site', 'nobody') } -Projects $projects
        $json = & (Get-PwshExecutable) -NoProfile -NonInteractive -File (Join-Path $script:Bridge.Dir 'probe.ps1') -Json -ConfigPath $config 2>$null | Out-String
        $results = $json | ConvertFrom-Json
        $one = { param($Id) $results | Where-Object id -EQ $Id }
        (& $one 'sync:site').status | Should -Be 'warn'
        (& $one 'sync:site').detail | Should -Match 'extension tool needs it'
        (& $one 'sync:other').status | Should -Be 'info'
        (& $one 'sync-on-start').status | Should -Be 'warn'
        (& $one 'sync-on-start').detail | Should -Match 'other'
        (& $one 'extensions').status | Should -Be 'warn'
        (& $one 'extensions').detail | Should -Match 'nobody \(extension tool\)'
    }
}

Describe 'Get-ForwardProbeCommand' {
    It 'has no double quotes and single quotes only around the script' {
        $command = Get-ForwardProbeCommand -Ports 2222, 9222 -SshPort 2222
        $command | Should -Not -Match '"'
        $command | Should -Match "^bash -c '[^']*'$"
    }

    It 'tells an SSH server, a port that only accepts, and a closed port apart' -Skip:(-not $IsLinux) {
        $listeners = @(foreach ($i in 1..4) { $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $l })
        $ports = @($listeners | ForEach-Object { $_.LocalEndpoint.Port })
        $listeners[3].Stop()
        $server = [powershell]::Create().AddScript({
                param($Ssh, $Other)
                foreach ($pair in @(@($Ssh, "SSH-2.0-Test`r`n"), @($Other, "HTTP/1.1 400`r`n"))) {
                    $client = $pair[0].AcceptTcpClient()
                    $bytes = [System.Text.Encoding]::ASCII.GetBytes($pair[1])
                    $client.GetStream().Write($bytes, 0, $bytes.Length)
                    $client.Dispose()
                }
            }).AddArgument($listeners[0]).AddArgument($listeners[1])
        $running = $server.BeginInvoke()
        try {
            $run = { param($Ssh, $All) @(sh -c (Get-ForwardProbeCommand -Ports $All -SshPort $Ssh) 2>&1 | ForEach-Object { "$_" }) }
            & $run $ports[0] @($ports[0], $ports[2], $ports[3]) | Should -Be @("OPEN=$($ports[0])", 'BANNER=1', "OPEN=$($ports[2])", '__LOCAL_OFFLOAD_END__')
            & $run $ports[1] @($ports[1]) | Should -Be @("OPEN=$($ports[1])", '__LOCAL_OFFLOAD_END__')
        } finally {
            foreach ($listener in $listeners) { $listener.Stop() }
            [void]$running.AsyncWaitHandle.WaitOne(3000)
            $server.Dispose()
        }
    }
}

Describe 'Wait-ReasoningForward' {
    BeforeEach {
        Mock Start-Sleep { }
        Mock Test-LocalSshd { $true }
        $script:Config = [pscustomobject]@{ reasoningHost = 'reasoning' }
        $script:Answers = [System.Collections.Generic.Queue[string]]::new()
        Mock Invoke-SshCapture {
            $text = $script:Answers.Dequeue()
            [pscustomobject]@{ Ok = ($text -ne 'down'); ExitCode = 255; TimedOut = $false; Error = $(if ($text -eq 'down') { 'no route' } else { '' }); Output = $text }
        }
    }

    It 'goes on until a new tunnel works' {
        foreach ($answer in 'down', 'none', "OPEN=2222`nBANNER=1`nOPEN=9222") { $script:Answers.Enqueue($answer) }
        $health = Wait-ReasoningForward -Config $script:Config -Ports 2222, 9222 -SshPort 2222 -ProcessId $PID -TimeoutSec 30
        $health.State | Should -Be 'ok'
        $script:Answers.Count | Should -Be 0
    }

    It 'ends with the tunnel''s process, and never trusts another tunnel''s listener' {
        foreach ($answer in "OPEN=2222`nBANNER=1`nOPEN=9222", 'unused') { $script:Answers.Enqueue($answer) }
        $health = Wait-ReasoningForward -Config $script:Config -Ports 2222, 9222 -SshPort 2222 -ProcessId 2147480000 -TimeoutSec 30
        $health.Exited | Should -BeTrue
        $health.State | Should -Be 'not-forwarded'
        $script:Answers.Count | Should -Be 1
    }

    It 'takes an accepting port without a banner for a stale listener when the local sshd works' {
        $script:Answers.Enqueue("OPEN=2222`nOPEN=9222")
        $health = Test-ReasoningForward -Config $script:Config -Ports 2222, 9222 -SshPort 2222
        $health.State | Should -Be 'not-forwarded'
        $health.Ports | Should -Be @(2222)
    }
}

Describe 'Test-LocalSshd' {
    It 'is false without a listener and with one that is silent' {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        try { Test-LocalSshd -Port $port -TimeoutMs 300 | Should -BeFalse } finally { $listener.Stop() }
        Test-LocalSshd -Port $port -TimeoutMs 2000 | Should -BeFalse
    }

    It 'is true for an SSH banner' {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $server = [powershell]::Create().AddScript({
                param($Listener)
                $client = $Listener.AcceptTcpClient()
                $client.GetStream().Write([System.Text.Encoding]::ASCII.GetBytes("SSH-2.0-Test`r`n"), 0, 14)
                $client.Dispose()
            }).AddArgument($listener)
        $running = $server.BeginInvoke()
        try { Test-LocalSshd -Port $listener.LocalEndpoint.Port | Should -BeTrue }
        finally {
            $listener.Stop()
            [void]$running.AsyncWaitHandle.WaitOne(3000)
            $server.Dispose()
        }
    }
}
