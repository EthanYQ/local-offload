BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    New-Item -ItemType Directory -Path $env:USERPROFILE -Force | Out-Null
    . (Join-Path $script:WorkingDir 'common.ps1')
    # State files, launchers and logs go to $TestDrive, never to the checkout's .state\: the
    # suite may run inside a live install, whose tunnels it must not see or stop.
    $script:LocalOffloadDir = Join-Path $TestDrive 'working'
    New-Item -ItemType Directory -Path $script:LocalOffloadDir -Force | Out-Null
    $script:StateDir = Get-StateDirectory
    if (-not $script:StateDir.StartsWith($TestDrive, [StringComparison]::OrdinalIgnoreCase)) {
        throw "the state directory is not under TestDrive: $script:StateDir"
    }
    # The parameters stop-bridge.ps1's functions read from its script scope.
    $script:ConfigPath = $null; $script:StopChrome = $false; $script:TerminateMutagen = $false; $script:KeepSync = $false
    # stop-bridge.ps1 runs its main part when dot-sourced: load only the functions under test.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WorkingDir 'stop-bridge.ps1'), [ref]$null, [ref]$null)
    foreach ($name in 'Stop-ReverseTunnel', 'Stop-BridgeProcesses', 'Stop-MutagenSync', 'Invoke-StopBridge') {
        $function = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
        if (-not $function) { throw "$name not found in working/stop-bridge.ps1 (renamed or moved?)" }
        . ([scriptblock]::Create($function.Extent.Text))
    }

    # A Win32_Process-like record.
    function New-Proc {
        param([int]$Id, [int]$Parent, [string]$Name, [string]$CommandLine)
        [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $Parent; Name = $Name; CreationDate = [datetime]'2026-12-09T15:59:00'; CommandLine = $CommandLine }
    }
    function Wait-Gone {
        param([int]$ProcessId, [int]$Seconds = 10)
        $deadline = (Get-Date).AddSeconds($Seconds)
        while ((Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        return -not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'Get-SshForwardInfo' {
    It 'reads the -R specs and the destination of a quoted ssh.exe command line' {
        $info = Get-SshForwardInfo '"C:\Program Files\OpenSSH\ssh.exe" -N -o ExitOnForwardFailure=yes -R 127.0.0.1:2222:127.0.0.1:22 -R 127.0.0.1:9222:127.0.0.1:9222 reasoning'
        $info.Specs | Should -Be @('127.0.0.1:2222:127.0.0.1:22', '127.0.0.1:9222:127.0.0.1:9222')
        $info.Host | Should -Be 'reasoning'
    }

    It 'handles an empty command line (a process this session may not read)' {
        $info = Get-SshForwardInfo ''
        $info.Specs.Count | Should -Be 0
        $info.Host | Should -Be ''
    }
}

Describe 'Find-UntrackedBridgeProcess' {
    BeforeAll {
        $script:Config = [pscustomobject]@{ reasoningHost = 'reasoning'; sshReversePort = 2222; cdpPort = 9222; extensionsPath = (Join-Path $TestDrive 'ext') }
        $dir = Join-Path $script:Config.extensionsPath 'blender'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'extension.json') -Value '{ "schema": 1, "forwards": [ { "port": 9876 } ] }'
        $launcher = Join-Path $script:StateDir 'ext-tunnel.ps1'
        $other = 'C:\elsewhere\working\.state\ext-tunnel.ps1'
        $ssh = '"C:\Program Files\OpenSSH\ssh.exe"'
        $script:Table = @(
            (New-Proc 10 1 'conhost.exe' "conhost.exe --headless pwsh.exe -File `"$launcher`""),
            (New-Proc 11 10 'pwsh.exe' "pwsh.exe -File $launcher"),
            (New-Proc 12 11 'ssh.exe' "$ssh -N -R 127.0.0.1:9876:127.0.0.1:9876 reasoning"),
            (New-Proc 20 1 'ssh.exe' "$ssh -N -R 127.0.0.1:2222:127.0.0.1:22 -R 127.0.0.1:9222:127.0.0.1:9222 reasoning"),
            (New-Proc 30 1 'conhost.exe' "conhost.exe --headless pwsh.exe -File `"$other`""),
            (New-Proc 31 30 'pwsh.exe' "pwsh.exe -File $other"),
            (New-Proc 32 31 'ssh.exe' "$ssh -N -R 127.0.0.1:7000:127.0.0.1:7000 reasoning"),
            (New-Proc 40 1 'ssh.exe' "$ssh -N -R 127.0.0.1:2222:127.0.0.1:22 elsewhere"),
            (New-Proc 50 1 'ssh.exe' '')
        )
    }

    It 'finds the extension tunnel tree by its launcher and reports its root and forwards' {
        $found = @(Find-UntrackedBridgeProcess -Kind ext -Config $script:Config -Processes $script:Table)
        $found.Count | Should -Be 1
        $found[0].Id | Should -Be 10
        $found[0].Specs | Should -Be @('127.0.0.1:9876:127.0.0.1:9876')
        $found[0].Host | Should -Be 'reasoning'
    }

    It 'ignores another checkout''s launcher whose forwards are not this config''s' {
        $found = @(Find-UntrackedBridgeProcess -Kind ext -Config $script:Config -Processes $script:Table)
        $found.Id | Should -Not -Contain 30
        $found.Id | Should -Not -Contain 32
    }

    It 'finds the launcher without a config (stop-bridge with no config.local.json)' {
        $found = @(Find-UntrackedBridgeProcess -Kind ext -Config $null -Processes $script:Table)
        $found.Id | Should -Be @(10)
    }

    It 'skips the tracked tree' {
        @(Find-UntrackedBridgeProcess -Kind ext -Config $script:Config -TrackedId 10 -Processes $script:Table).Count | Should -Be 0
    }

    It 'finds the main tunnel by its forwards to reasoningHost only' {
        $found = @(Find-UntrackedBridgeProcess -Kind main -Config $script:Config -Processes $script:Table)
        $found.Id | Should -Be @(20)
        Test-SameForwards $found[0].Specs @('127.0.0.1:9222:127.0.0.1:9222', '127.0.0.1:2222:127.0.0.1:22') | Should -BeTrue
    }

    It 'never returns the tree that runs this process' {
        $launcher = Join-Path $script:StateDir 'watchdog.ps1'
        $table = @(
            (New-Proc 60 1 'conhost.exe' "conhost.exe --headless pwsh.exe -File `"$launcher`""),
            (New-Proc 61 60 'pwsh.exe' "pwsh.exe -File $launcher"),
            (New-Proc $PID 61 'pwsh.exe' 'pwsh.exe -File stop-bridge.ps1'),
            (New-Proc 70 1 'conhost.exe' "conhost.exe --headless pwsh.exe -File `"$launcher`"")
        )
        $found = @(Find-UntrackedBridgeProcess -Kind watchdog -Processes $table)
        $found.Id | Should -Be @(70)
    }
}

Describe 'Stop-ProcessTree' {
    BeforeAll {
        # Not on Linux, where Mock needs a command to replace.
        if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) {
            function Get-CimInstance { [CmdletBinding()] param([string]$ClassName, [string]$Filter) }
        }
        function New-Started {
            param([int]$Id, [int]$Parent, $Minute)
            [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $Parent; CreationDate = $(if ($null -ne $Minute) { ([datetime]'2026-12-28T10:00:00').AddMinutes($Minute) }) }
        }
    }
    BeforeEach {
        $script:Stopped = [System.Collections.Generic.List[int]]::new()
        Mock Stop-Process { $script:Stopped.Add([int]$Id[0]) }
        Mock Get-Process { }
    }

    It 'stops the tree, children first' {
        Mock Get-CimInstance { (New-Started 100 1 10), (New-Started 101 100 10), (New-Started 102 101 11), (New-Started 200 1 10) }
        Stop-ProcessTree -ProcessId 100 | Should -BeTrue
        $script:Stopped | Should -Be @(102, 101, 100)
    }

    It 'leaves a process alone whose parent PID was reused, and everything below it' {
        # 300 and 400 are older than 100 and 101: their own parents had those PIDs before.
        Mock Get-CimInstance { (New-Started 100 1 10), (New-Started 101 100 10), (New-Started 300 100 0), (New-Started 301 300 20), (New-Started 400 101 0) }
        Stop-ProcessTree -ProcessId 100 | Should -BeTrue
        $script:Stopped | Should -Be @(101, 100)
    }

    It 'still stops a child whose start time cannot be read' {
        Mock Get-CimInstance { (New-Started 100 1 10), (New-Started 101 100 $null) }
        Stop-ProcessTree -ProcessId 100 | Should -BeTrue
        $script:Stopped | Should -Be @(101, 100)
    }
}

Describe 'Test-SameForwards' {
    It 'compares in any order and never matches an empty list' {
        Test-SameForwards @('a', 'b') @('b', 'a') | Should -BeTrue
        Test-SameForwards @('a') @('a', 'b') | Should -BeFalse
        Test-SameForwards @() @() | Should -BeFalse
    }
}

Describe 'Get-TrackedProcess' {
    It 'accepts this process with its own start time' {
        $state = [pscustomobject]@{ pid = $PID; startedAt = (Get-Process -Id $PID).StartTime.ToString('o') }
        (Get-TrackedProcess -State $state).Id | Should -Be $PID
    }

    It 'rejects a PID whose start time differs (PID reuse)' {
        $state = [pscustomobject]@{ pid = $PID; startedAt = (Get-Date).AddHours(-3).ToString('o') }
        Get-TrackedProcess -State $state | Should -BeNullOrEmpty
    }
}

Describe 'Get-ForwardFailurePort' {
    It 'reads the port of the last refused forward' {
        $log = Join-Path $TestDrive 'tunnel.log'
        Set-Content -LiteralPath $log -Value @('noise', 'Error: remote port forwarding failed for listen port 9876')
        Get-ForwardFailurePort -LogPath $log | Should -Be 9876
    }

    It 'returns 0 for a missing log or no failure' {
        Get-ForwardFailurePort -LogPath (Join-Path $TestDrive 'none.log') | Should -Be 0
        $log = Join-Path $TestDrive 'ok.log'
        Set-Content -LiteralPath $log -Value 'all good'
        Get-ForwardFailurePort -LogPath $log | Should -Be 0
    }
}

Describe 'Clear-ReasoningListeners' {
    BeforeAll { $script:Config = [pscustomobject]@{ reasoningHost = 'reasoning' } }

    It 'reports the ports it freed and the ones still held' {
        Mock Invoke-SshCapture {
            [pscustomobject]@{ Ok = $true; TimedOut = $false; Error = ''; Output = "CALLER=1.2.3.4`nCLEARED=9876 pid 700`nKEPT=9877 pid 701: not an sshd session (python3)`nBUSY=9877`n__LOCAL_OFFLOAD_END__" }
        }
        $result = Clear-ReasoningListeners -Config $script:Config -Ports 9876, 9877 6>&1 | Select-Object -Last 1
        $result.Ok | Should -BeTrue
        $result.Cleared | Should -Be @(9876)
        $result.Busy | Should -Be @(9877)
        Should -Invoke Invoke-SshCapture -ParameterFilter { $Command -match 'clear-stale-listeners\.sh"; ' -and $Command -match '"\$s" 9876 9877;' }
    }

    It 'warns, and never fails, when the reasoning side has no such script' {
        Mock Invoke-SshCapture { [pscustomobject]@{ Ok = $true; TimedOut = $false; Error = ''; Output = "MISSING=1`n__LOCAL_OFFLOAD_END__" } }
        $output = @(Clear-ReasoningListeners -Config $script:Config -Ports 9876 6>&1)
        ($output | Out-String) | Should -Match 'clear-stale-listeners\.sh'
        $output[-1].Ok | Should -BeFalse
        $output[-1].Cleared.Count | Should -Be 0
    }

    It 'warns when ssh fails' {
        Mock Invoke-SshCapture { [pscustomobject]@{ Ok = $false; TimedOut = $true; Error = ''; Output = '' } }
        $output = @(Clear-ReasoningListeners -Config $script:Config -Ports 9876 6>&1)
        ($output | Out-String) | Should -Match 'timed out'
        $output[-1].Ok | Should -BeFalse
    }
}

Describe 'Stop-ExtensionTunnel keeps the state file of a process it could not stop' {
    BeforeEach {
        Write-StateJson -Name 'ext-tunnel.json' -Value ([pscustomobject]@{ pid = $PID; startedAt = (Get-Process -Id $PID).StartTime.ToString('o'); forwards = 'x' }) | Out-Null
        Mock Find-UntrackedBridgeProcess { @() }
    }
    AfterEach { Remove-StateJson -Name 'ext-tunnel.json' }

    It 'keeps ext-tunnel.json and returns false when the tree survives' -Tag 'Windows' {
        Mock Stop-ProcessTree { $false }
        Stop-ExtensionTunnel -Config $null 6>$null | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:StateDir 'ext-tunnel.json') | Should -BeTrue
    }

    It 'drops ext-tunnel.json once the tree is gone' {
        Mock Stop-ProcessTree { $true }
        Stop-ExtensionTunnel -Config $null 6>$null | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:StateDir 'ext-tunnel.json') | Should -BeFalse
    }
}

Describe 'Start-DetachedCommand with a log another process holds' -Tag 'Windows' {
    It 'starts anyway and writes to a per-start log' {
        $log = Join-Path $TestDrive 'held.log'
        $holder = [System.IO.File]::Open($log, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        try {
            $used = $null
            $processId = Start-DetachedCommand -Name 'lo-test-detached' -Command "'detached-ok'" -WorkingDirectory $TestDrive -LogPath $log -LogPathUsed ([ref]$used) 6>$null
            $processId | Should -BeGreaterThan 0
            $used | Should -Not -Be $log
            $used | Should -Match 'held-\d{8}-\d{6}\.log$'
            Wait-Gone -ProcessId $processId | Should -BeTrue
            Get-Content -LiteralPath $used -Raw | Should -Match 'detached-ok'
        } finally {
            $holder.Dispose()
            Remove-Item -LiteralPath (Join-Path $script:StateDir 'lo-test-detached.ps1') -ErrorAction SilentlyContinue
        }
    }

    It 'writes to the log itself when the holder shares it' {
        $log = Join-Path $TestDrive 'shared.log'
        Set-Content -LiteralPath $log -Value 'before'
        $reader = [System.IO.File]::Open($log, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $used = $null
            $processId = Start-DetachedCommand -Name 'lo-test-detached' -Command "'shared-ok'" -WorkingDirectory $TestDrive -LogPath $log -LogPathUsed ([ref]$used)
            $used | Should -Be $log
            Wait-Gone -ProcessId $processId | Should -BeTrue
        } finally {
            $reader.Dispose()
            Remove-Item -LiteralPath (Join-Path $script:StateDir 'lo-test-detached.ps1') -ErrorAction SilentlyContinue
        }
        Get-Content -LiteralPath $log -Raw | Should -Match 'lo-test-detached'
        Get-Content -LiteralPath $log -Raw | Should -Match 'shared-ok'
    }
}

Describe 'an extension tunnel launcher without ext-tunnel.json' -Tag 'Windows' {
    It 'is found by command line and stopped by Stop-ExtensionTunnel' {
        # This test stops real processes: no state file of an earlier test may name one.
        Test-Path -LiteralPath (Join-Path $script:StateDir 'ext-tunnel.json') | Should -BeFalse
        $log = Join-Path $TestDrive 'ext-tunnel.log'
        $processId = Start-DetachedCommand -Name 'ext-tunnel' -Command 'Start-Sleep -Seconds 120' -WorkingDirectory $TestDrive -LogPath $log
        try {
            $processId | Should -BeGreaterThan 0
            Start-Sleep -Seconds 2
            $found = @(Find-UntrackedBridgeProcess -Kind ext -Config $null)
            $found.Id | Should -Contain $processId
            Stop-ExtensionTunnel -Config $null 6>$null | Should -BeTrue
            Wait-Gone -ProcessId $processId | Should -BeTrue
        } finally {
            if (Get-Process -Id $processId -ErrorAction SilentlyContinue) { [void](Stop-ProcessTree -ProcessId $processId) }
            Remove-Item -LiteralPath (Join-Path $script:StateDir 'ext-tunnel.ps1') -ErrorAction SilentlyContinue
        }
    }
}

Describe 'the state directory of this suite' {
    It 'is under TestDrive' {
        Get-StateDirectory | Should -BeLike "$TestDrive*"
    }
}

Describe 'stop-bridge reports processes it could not stop' {
    AfterEach { Remove-StateJson -Name 'ssh-tunnel.json' }

    It 'Stop-ReverseTunnel keeps ssh-tunnel.json and returns false when the tunnel survives' -Tag 'Windows' {
        Write-StateJson -Name 'ssh-tunnel.json' -Value ([pscustomobject]@{ pid = $PID; startedAt = (Get-Process -Id $PID).StartTime.ToString('o') }) | Out-Null
        Mock Find-UntrackedBridgeProcess { @() }
        Mock Stop-ProcessTree { $false }
        Stop-ReverseTunnel -Config $null 6>$null | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:StateDir 'ssh-tunnel.json') | Should -BeTrue
    }

    It 'Stop-BridgeProcesses names every part that survived' {
        Mock Stop-BridgeWatchdog { [pscustomobject]@{ Stopped = $false; Failed = $true } }
        Mock Stop-ReverseTunnel { $true }
        Mock Stop-ExtensionTunnel { $false }
        $survivors = @(Stop-BridgeProcesses -Config $null 6>$null)
        $survivors | Should -Be @('看门狗', '扩展隧道')
    }

    It 'Stop-BridgeProcesses returns nothing when everything stopped' {
        Mock Stop-BridgeWatchdog { [pscustomobject]@{ Stopped = $true; Failed = $false } }
        Mock Stop-ReverseTunnel { $true }
        Mock Stop-ExtensionTunnel { $true }
        @(Stop-BridgeProcesses -Config $null 6>$null).Count | Should -Be 0
    }

    It 'Invoke-StopBridge returns 1 and prints no success line when a part survived' {
        Mock Read-LocalOffloadConfig { $null }
        Mock Stop-BridgeProcesses { @('扩展隧道') }
        Mock Stop-MutagenSync { }
        $output = @(Invoke-StopBridge 6>&1)
        $output[-1] | Should -Be 1
        ($output | Out-String) | Should -Match '桥接未完全停止：扩展隧道'
        ($output | Out-String) | Should -Not -Match '桥接已停止'
    }

    It 'Invoke-StopBridge -KeepSync leaves the projects syncing' {
        Mock Read-LocalOffloadConfig { $null }
        Mock Stop-BridgeProcesses { @() }
        Mock Stop-MutagenSync { }
        $script:KeepSync = $true
        try { @(Invoke-StopBridge 6>$null)[-1] | Should -Be 0 } finally { $script:KeepSync = $false }
        Should -Invoke Stop-MutagenSync -Times 0
    }

    It 'Stop-ReverseTunnel drops bridge.json with the tunnel' {
        Write-StateJson -Name 'ssh-tunnel.json' -Value ([pscustomobject]@{ pid = 0 }) | Out-Null
        Write-StateJson -Name 'bridge.json' -Value ([pscustomobject]@{ pid = 0; codeHash = 'x' }) | Out-Null
        Mock Find-UntrackedBridgeProcess { @() }
        Stop-ReverseTunnel -Config $null 6>$null | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:StateDir 'bridge.json') | Should -BeFalse
    }

    It 'Invoke-StopBridge returns 0 when everything stopped' {
        Mock Read-LocalOffloadConfig { $null }
        Mock Stop-BridgeProcesses { @() }
        Mock Stop-MutagenSync { }
        @(Invoke-StopBridge 6>$null)[-1] | Should -Be 0
    }
}
