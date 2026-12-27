BeforeDiscovery {
    # -Skip is evaluated at discovery, before BeforeAll runs: a real tunnel's state would make
    # the watchdog keep running, so test it only in a copy.
    $script:HasTunnel = Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\working\.state\ssh-tunnel.json')
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')
    # setup-host.ps1 and bridge-watchdog.ps1 run their main part when dot-sourced: load
    # only the functions under test.
    foreach ($entry in @(
            @{ File = 'setup-host.ps1'; Names = @('Split-AuthorizedKeyLine', 'Format-AuthorizedKeyLine', 'Update-AuthorizedKeyLines', 'Update-AuthorizedKeysFile', 'Get-UnrestrictedBridgeKeyLines', 'Get-SshAgentState', 'Disable-SshAgentService', 'Invoke-KeepingSshAgent', 'Get-SshdListenState', 'Restart-SshdLoopback', 'Set-SshdLoopbackOnly', 'Test-SshdListen') },
            @{ File = 'bridge-watchdog.ps1'; Names = @('Test-BridgeIdle', 'Measure-BridgeActivity', 'Get-ExtensionWorkingPorts') })) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WorkingDir $entry.File), [ref]$null, [ref]$null)
        foreach ($name in $entry.Names) {
            $function = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
            if (-not $function) { throw "$name not found in working/$($entry.File) (renamed or moved?)" }
            . ([scriptblock]::Create($function.Extent.Text))
        }
    }
    $script:Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOc0sSXo3cMLa5M+St337hIfqeD58uubwvzJOhpoVosn local-offload@reasoning'
    $script:OtherKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFMgQOKQwdNShtZZ9RRkXXIvVVF7Uniof+HYBaszeAV9 someone@else'
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'Format-AuthorizedKeyLine' {
    It 'puts restrict in front of a bare key and keeps the key text' {
        $line = Format-AuthorizedKeyLine -PublicKey $script:Key
        $line | Should -BeExactly "restrict $script:Key"
    }

    It 'adds restrict to options the key line already has, once' {
        Format-AuthorizedKeyLine -PublicKey "from=`"10.0.0.1`" $script:Key" | Should -BeExactly "restrict,from=`"10.0.0.1`" $script:Key"
        Format-AuthorizedKeyLine -PublicKey "restrict $script:Key" | Should -BeExactly "restrict $script:Key"
    }

    It 'keeps quoted option values that contain spaces and commas' {
        $line = Format-AuthorizedKeyLine -PublicKey "command=`"echo a, b`" $script:Key"
        $line | Should -BeExactly "restrict,command=`"echo a, b`" $script:Key"
    }

    It 'drops options that would re-enable what restrict turns off' {
        $line = Format-AuthorizedKeyLine -PublicKey "port-forwarding,from=`"10.0.0.1`",PTY,agent-forwarding,X11-forwarding,user-rc $script:Key"
        $line | Should -BeExactly "restrict,from=`"10.0.0.1`" $script:Key"
        $result = Update-AuthorizedKeyLines -Lines @("restrict,port-forwarding $script:Key") -PublicKey $script:Key
        $result.Action | Should -Be 'upgraded'
        $result.Lines | Should -Be @("restrict $script:Key")
    }

    It 'rejects text that is not a public key' {
        { Format-AuthorizedKeyLine -PublicKey 'not a key' } | Should -Throw
    }
}

Describe 'Get-UnrestrictedBridgeKeyLines' {
    It 'reports a local-offload key without options' {
        @(Get-UnrestrictedBridgeKeyLines -Lines @($script:Key)) | Should -Be @($script:Key)
    }

    It 'passes a local-offload key with restrict, wherever restrict stands' {
        @(Get-UnrestrictedBridgeKeyLines -Lines @("restrict $script:Key", "from=`"10.0.0.1`",RESTRICT $script:Key")).Count | Should -Be 0
    }

    It 'reports restrict that an option turns back on' {
        @(Get-UnrestrictedBridgeKeyLines -Lines @("restrict,port-forwarding $script:Key")).Count | Should -Be 1
    }

    It 'reports a key whose comment is local-offload-reverse' {
        $line = ($script:Key -replace ' \S+$', ' local-offload-reverse')
        @(Get-UnrestrictedBridgeKeyLines -Lines @($line)) | Should -Be @($line)
    }

    It 'ignores other keys, comments and blank lines' {
        @(Get-UnrestrictedBridgeKeyLines -Lines @($script:OtherKey, '# local-offload', '', 'garbage')).Count | Should -Be 0
    }

    It 'reports a key without a comment as not ours' {
        $line = ($script:Key -replace ' \S+$', '')
        @(Get-UnrestrictedBridgeKeyLines -Lines @($line)).Count | Should -Be 0
    }
}

Describe 'Update-AuthorizedKeyLines' {
    It 'appends the restricted key to a file that does not have it' {
        $result = Update-AuthorizedKeyLines -Lines @($script:OtherKey) -PublicKey $script:Key
        $result.Action | Should -Be 'added'
        $result.Lines | Should -Be @($script:OtherKey, "restrict $script:Key")
    }

    It 'treats an identical key line without options as the same key and upgrades it in place' {
        $result = Update-AuthorizedKeyLines -Lines @('# comment', $script:Key, $script:OtherKey) -PublicKey $script:Key
        $result.Action | Should -Be 'upgraded'
        $result.Lines | Should -Be @('# comment', "restrict $script:Key", $script:OtherKey)
    }

    It 'matches the key by type and data, whatever the comment' {
        $renamed = ($script:Key -replace 'local-offload@reasoning$', 'old-comment')
        $result = Update-AuthorizedKeyLines -Lines @($renamed) -PublicKey $script:Key
        $result.Action | Should -Be 'upgraded'
        $result.Lines | Should -Be @("restrict $renamed")
    }

    It 'leaves a line that is already restricted alone' {
        $result = Update-AuthorizedKeyLines -Lines @("restrict $script:Key", $script:OtherKey) -PublicKey $script:Key
        $result.Action | Should -Be 'unchanged'
        $result.Lines | Should -Be @("restrict $script:Key", $script:OtherKey)
    }

    It 'handles an empty file' {
        $result = Update-AuthorizedKeyLines -Lines @() -PublicKey $script:Key
        $result.Action | Should -Be 'added'
        $result.Lines | Should -Be @("restrict $script:Key")
    }
}

Describe 'Update-AuthorizedKeysFile' {
    It 'restricts the key in place and keeps the old file as .bak-<stamp>' {
        $path = Join-Path $TestDrive 'upgrade\authorized_keys'
        New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
        Set-Content -LiteralPath $path -Value @($script:OtherKey, $script:Key) -Encoding utf8
        $backup = Update-AuthorizedKeysFile -Path $path -PublicKeys @($script:Key) 6> $null
        $backup | Should -Match '\.bak-\d{8}-\d{6}$'
        Get-Content -LiteralPath $backup | Should -Be @($script:OtherKey, $script:Key)
        Get-Content -LiteralPath $path | Should -Be @($script:OtherKey, "restrict $script:Key")
    }

    It 'writes nothing and makes no backup when the key is already restricted' {
        $path = Join-Path $TestDrive 'same\authorized_keys'
        New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
        Set-Content -LiteralPath $path -Value @("restrict $script:Key") -Encoding utf8
        $before = (Get-Item -LiteralPath $path).LastWriteTimeUtc
        Update-AuthorizedKeysFile -Path $path -PublicKeys @($script:Key) 6> $null | Should -BeNullOrEmpty
        (Get-Item -LiteralPath $path).LastWriteTimeUtc | Should -Be $before
        @(Get-ChildItem -LiteralPath (Split-Path $path) -Filter '*.bak-*').Count | Should -Be 0
    }

    It 'adds the key to an empty file without a backup' {
        $path = Join-Path $TestDrive 'empty\authorized_keys'
        New-Item -ItemType File -Path $path -Force | Out-Null
        Update-AuthorizedKeysFile -Path $path -PublicKeys @($script:Key) 6> $null | Should -BeNullOrEmpty
        Get-Content -LiteralPath $path | Should -Be @("restrict $script:Key")
    }
}

Describe 'Test-BridgeIdle' {
    BeforeAll { $script:Start = [datetime]'2026-12-10T08:00:00' }

    It 'is never idle when IdleHours is 0' {
        Test-BridgeIdle -LastActivity $script:Start -Now $script:Start.AddDays(30) -IdleHours 0 | Should -BeFalse
    }

    It 'is idle at exactly N hours and beyond' {
        Test-BridgeIdle -LastActivity $script:Start -Now $script:Start.AddHours(4) -IdleHours 4 | Should -BeTrue
        Test-BridgeIdle -LastActivity $script:Start -Now $script:Start.AddHours(9) -IdleHours 4 | Should -BeTrue
    }

    It 'is not idle just before N hours' {
        Test-BridgeIdle -LastActivity $script:Start -Now $script:Start.AddHours(4).AddSeconds(-1) -IdleHours 4 | Should -BeFalse
    }

    It 'uses IdleMinutes instead of IdleHours when it is set' {
        Test-BridgeIdle -LastActivity $script:Start -Now $script:Start.AddMinutes(2) -IdleHours 0 -IdleMinutes 2 | Should -BeTrue
        Test-BridgeIdle -LastActivity $script:Start -Now $script:Start.AddMinutes(1) -IdleHours 4 -IdleMinutes 2 | Should -BeFalse
    }
}

Describe 'Measure-BridgeActivity' {
    BeforeAll {
        function New-Connection($LocalAddress, $LocalPort, $RemoteAddress, $RemotePort, $OwningProcess) {
            [pscustomobject]@{ LocalAddress = $LocalAddress; LocalPort = $LocalPort; RemoteAddress = $RemoteAddress; RemotePort = $RemotePort; OwningProcess = $OwningProcess }
        }
        # The tunnel (PID 100) to a reasoning side whose sshd listens on 22, Chrome is PID 200.
        $script:Control = New-Connection '192.168.0.10' 50000 '203.0.113.5' 22 100
    }

    It 'does not count the tunnel''s own connection to the reasoning side''s sshd on port 22' {
        $activity = Measure-BridgeActivity -Connections @($script:Control) -TunnelPid 100 -CdpPort 9222
        $activity.Ssh | Should -Be 0
        $activity.Cdp | Should -Be 0
    }

    It 'counts each loopback session the tunnel opens to the local sshd' {
        $connections = @(
            $script:Control,
            (New-Connection '127.0.0.1' 50001 '127.0.0.1' 22 100),
            (New-Connection '::1' 50002 '::1' 22 100),
            (New-Connection '127.0.0.1' 50003 '127.0.0.1' 22 999),   # another program's ssh
            (New-Connection '127.0.0.1' 22 '127.0.0.1' 50001 300))   # sshd's end of a session
        (Measure-BridgeActivity -Connections $connections -TunnelPid 100 -CdpPort 9222).Ssh | Should -Be 2
    }

    It 'counts loopback CDP clients only' {
        $connections = @(
            (New-Connection '127.0.0.1' 9222 '127.0.0.1' 50010 200),
            (New-Connection '192.168.0.10' 9222 '198.51.100.7' 40000 400),
            (New-Connection '127.0.0.1' 50010 '127.0.0.1' 9222 100))   # the client's end
        (Measure-BridgeActivity -Connections $connections -TunnelPid 100 -CdpPort 9222).Cdp | Should -Be 1
    }

    It 'counts loopback clients of the extensions'' working-side ports (a Blender MCP session)' {
        $connections = @(
            (New-Connection '127.0.0.1' 9876 '127.0.0.1' 50020 500),    # Blender's end of the ext tunnel's connection
            (New-Connection '127.0.0.1' 50020 '127.0.0.1' 9876 600),    # the ext tunnel's end
            (New-Connection '127.0.0.1' 8080 '127.0.0.1' 50021 700),
            (New-Connection '192.168.0.10' 9876 '198.51.100.7' 40001 500))
        $activity = Measure-BridgeActivity -Connections $connections -TunnelPid 100 -CdpPort 9222 -ExtensionPorts @(9876, 8080)
        $activity.Ext | Should -Be 2
        $activity.Ssh + $activity.Cdp | Should -Be 0
        (Measure-BridgeActivity -Connections $connections -TunnelPid 100 -CdpPort 9222).Ext | Should -Be 0
    }

    It 'handles no connections' {
        $activity = Measure-BridgeActivity -Connections @() -TunnelPid 100 -CdpPort 9222 -ExtensionPorts @(9876)
        $activity.Ssh + $activity.Cdp + $activity.Ext | Should -Be 0
    }
}

Describe 'Get-TranscriptBody' {
    It 'drops the transcript header, footer and the TerminatingError line exit leaves' {
        $lines = @('**********************', 'PowerShell transcript start', 'Start time: 20261211130336', 'Host Application: pwsh.exe -File setup-host.ps1',
            '**********************', 'LocalOffload Windows 宿主初始化', '', '=== 结果 ===', '全部必需组件已就绪。',
            'PS>TerminatingError(): "System error."', '**********************', 'PowerShell transcript end', 'End time: 20261211130337', '**********************')
        Get-TranscriptBody $lines | Should -Be @('LocalOffload Windows 宿主初始化', '', '=== 结果 ===', '全部必需组件已就绪。')
    }

    It 'keeps every line of text that is not a transcript' {
        Get-TranscriptBody @('a', 'PS>TerminatingError(): "real failure"', 'b') | Should -Be @('a', 'PS>TerminatingError(): "real failure"', 'b')
    }
}

Describe 'Get-ExtensionWorkingPorts' {
    It 'lists the working-side ports of enabled, valid extensions once each' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig)
        $manifests = [ordered]@{
            blender = @{ schema = 1; forwards = @(@{ port = 9876 }) }
            web     = @{ schema = 1; forwards = @(@{ reasoningPort = 18080; workingPort = 8080 }, @{ reasoningPort = 18081; workingPort = 9876 }) }
            off     = @{ schema = 1; enabled = $false; forwards = @(@{ port = 7000 }) }
            broken  = @{ schema = 99; forwards = @(@{ port = 7001 }) }
        }
        foreach ($name in $manifests.Keys) {
            $dir = Join-Path $config.extensionsPath $name
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir 'extension.json'), (ConvertTo-Json -InputObject $manifests[$name] -Depth 10))
        }
        @(Get-ExtensionWorkingPorts -Config $config) | Should -Be @(8080, 9876)
    }

    It 'returns nothing without extensions' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig)
        @(Get-ExtensionWorkingPorts -Config $config).Count | Should -Be 0
    }
}

Describe 'bridge-watchdog.ps1' {
    BeforeAll {
        $script:StateDir = Join-Path $script:WorkingDir '.state'
        $script:WatchdogLog = Join-Path $script:StateDir 'watchdog.log'
        # HasTunnel (a live tunnel's state next to this checkout) is set in BeforeDiscovery.
        function Invoke-Watchdog {
            param([string]$ConfigPath, [switch]$NoDryRun, [string]$IdleMinutes)
            $before = if (Test-Path -LiteralPath $script:WatchdogLog) { @(Get-Content -LiteralPath $script:WatchdogLog).Count } else { 0 }
            $arguments = @('-NoProfile', '-File', (Join-Path $script:WorkingDir 'bridge-watchdog.ps1'), '-ConfigPath', $ConfigPath)
            if (-not $NoDryRun) { $arguments += '-DryRun' }
            $env:LOCAL_OFFLOAD_IDLE_MINUTES = $IdleMinutes
            try { & pwsh @arguments *> $null } finally { Remove-Item Env:LOCAL_OFFLOAD_IDLE_MINUTES -ErrorAction SilentlyContinue }
            $code = $LASTEXITCODE
            return [pscustomobject]@{ ExitCode = $code; Log = (@(Get-Content -LiteralPath $script:WatchdogLog) | Select-Object -Skip $before) -join "`n" }
        }
    }

    It 'exits at once when tunnelIdleHours is 0 and tunnelReconnect is false' -Skip:$script:HasTunnel {
        $result = Invoke-Watchdog -ConfigPath (New-TestConfig -Extra @{ tunnelReconnect = $false })
        $result.ExitCode | Should -Be 0
        $result.Log | Should -Match 'idle close is off'
    }

    It 'ignores LOCAL_OFFLOAD_IDLE_MINUTES when tunnelIdleHours is 0 and it is not a dry run' -Skip:$script:HasTunnel {
        $result = Invoke-Watchdog -ConfigPath (New-TestConfig -Extra @{ tunnelReconnect = $false }) -NoDryRun -IdleMinutes '1'
        $result.ExitCode | Should -Be 0
        $result.Log | Should -Match 'idle close is off'
        $result.Log | Should -Not -Match 'overrides'
    }

    It 'warns when LOCAL_OFFLOAD_IDLE_MINUTES is in effect' -Skip:$script:HasTunnel {
        $result = Invoke-Watchdog -ConfigPath (New-TestConfig -Extra @{ tunnelIdleHours = 2 }) -IdleMinutes '1'
        $result.Log | Should -Match '\[WARN\] LOCAL_OFFLOAD_IDLE_MINUTES=1 overrides tunnelIdleHours \(2\)'
        $result.Log | Should -Match 'after 1 min'
    }

    It 'exits when the tunnel is not running' -Skip:$script:HasTunnel {
        $result = Invoke-Watchdog -ConfigPath (New-TestConfig -Extra @{ tunnelIdleHours = 2 })
        $result.ExitCode | Should -Be 0
        $result.Log | Should -Match 'watchdog started .*2 h.*dry run'
        $result.Log | Should -Match 'the tunnel is not running'
    }
}

Describe 'tunnelReconnect setting' {
    It 'defaults to true and can be turned off' {
        (Read-LocalOffloadConfig -Path (New-TestConfig)).tunnelReconnect | Should -BeTrue
        (Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ tunnelReconnect = $false })).tunnelReconnect | Should -BeFalse
    }
}

Describe 'tunnelIdleHours setting' {
    It 'defaults to 0' {
        (Read-LocalOffloadConfig -Path (New-TestConfig)).tunnelIdleHours | Should -Be 0
    }

    It 'is read from config.local.json' {
        (Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ tunnelIdleHours = 6 })).tunnelIdleHours | Should -Be 6
    }

    It 'is written by init-config.ps1 -TunnelIdleHours' {
        $path = New-TestConfig
        & pwsh -NoProfile -File (Join-Path $script:WorkingDir 'init-config.ps1') -ConfigPath $path -TunnelIdleHours 8 *> $null
        (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).tunnelIdleHours | Should -Be 8
    }
}

Describe 'ssh-agent service during the OpenSSH install' {
    BeforeAll {
        # The service cmdlets do not exist on Linux: give Mock something to replace.
        foreach ($name in 'Get-Service', 'Stop-Service', 'Set-Service') {
            if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
                Set-Item -Path "function:$name" -Value { param($Name, $StartupType, [switch]$Force) }
            }
        }
    }

    BeforeEach {
        $script:Agent = $null
        Mock Get-Service { $script:Agent }
        Mock Stop-Service { $script:Agent.Status = 'Stopped' }
        Mock Set-Service { $script:Agent.StartType = $StartupType }
        # What the OpenSSH MSI does.
        $script:Installer = { $script:Agent = [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic' } }
    }

    It 'puts back a disabled service' {
        $script:Agent = [pscustomobject]@{ Status = 'Stopped'; StartType = 'Disabled' }
        Invoke-KeepingSshAgent $script:Installer
        $script:Agent.Status | Should -Be 'Stopped'
        $script:Agent.StartType | Should -Be 'Disabled'
    }

    It 'disables a service the installer added' {
        Invoke-KeepingSshAgent $script:Installer
        $script:Agent.Status | Should -Be 'Stopped'
        $script:Agent.StartType | Should -Be 'Disabled'
    }

    It 'leaves a service the user already runs alone' {
        $script:Agent = [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic' }
        Invoke-KeepingSshAgent $script:Installer
        $script:Agent.Status | Should -Be 'Running'
        $script:Agent.StartType | Should -Be 'Automatic'
        Should -Invoke Stop-Service -Times 0
        Should -Invoke Set-Service -Times 0
    }

    It 'puts the service back when the install fails, and passes the error on' {
        $script:Agent = [pscustomobject]@{ Status = 'Stopped'; StartType = 'Disabled' }
        { Invoke-KeepingSshAgent { & $script:Installer; throw 'install failed' } } | Should -Throw 'install failed'
        $script:Agent.StartType | Should -Be 'Disabled'
    }

    It 'does nothing without the service' {
        Invoke-KeepingSshAgent { }
        Should -Invoke Set-Service -Times 0
    }

    It 'Disable-SshAgentService stops and disables it' {
        & $script:Installer
        Disable-SshAgentService
        $script:Agent.Status | Should -Be 'Stopped'
        $script:Agent.StartType | Should -Be 'Disabled'
    }
}

Describe 'sshd listens on loopback only' {
    BeforeAll {
        foreach ($name in 'Restart-Service', 'Get-NetTCPConnection') {
            if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
                Set-Item -Path "function:$name" -Value { param($Name, $State, [switch]$Force) }
            }
        }
        # setup-host.ps1's own functions that are not loaded here.
        function Get-OpenSshExecutable { }
        function Write-Check { param($Name, [bool]$Ok, $Detail) }
        $script:FakeSshd = Join-Path $TestDrive 'sshd.ps1'
        Set-Content -LiteralPath $script:FakeSshd -Value 'exit $env:LO_SSHD_TEST_EXIT'
        function Get-Backup { @(Get-ChildItem -LiteralPath $TestDrive -Filter 'sshd_config.local-offload-bak-*') }
    }

    BeforeEach {
        Get-Backup | Remove-Item
        $script:SshdConfig = Join-Path $TestDrive 'sshd_config'
        $script:Original = @('Port 22', 'ListenAddress 0.0.0.0', 'Match Group administrators', '  AuthorizedKeysFile x')
        Set-Content -LiteralPath $script:SshdConfig -Value $script:Original
        $script:Bound = @('0.0.0.0', '::')
        $script:BoundAfterRestart = @('127.0.0.1')
        $env:LO_SSHD_TEST_EXIT = '0'
        Mock Test-IsElevated { $true }
        Mock Get-OpenSshExecutable { $script:FakeSshd }
        Mock Get-SshdListenAddress { $script:Bound }
        Mock Restart-Service { $script:Bound = $script:BoundAfterRestart }
        Mock Start-Sleep { }
    }

    AfterAll { Remove-Item Env:LO_SSHD_TEST_EXIT -ErrorAction SilentlyContinue }

    It 'leaves a config and an sshd that are already right alone' {
        Set-Content -LiteralPath $script:SshdConfig -Value 'ListenAddress 127.0.0.1', 'ListenAddress ::1'
        $script:Bound = @('127.0.0.1', '::1')
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig 6> $null | Should -Be 'ok'
        Should -Invoke Restart-Service -Times 0
        @(Get-Backup).Count | Should -Be 0
    }

    It 'comments out the old address, inserts before Match and keeps a backup' {
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig 6> $null | Should -Be 'changed'
        Get-Content -LiteralPath $script:SshdConfig | Should -Be @('Port 22', '# local-offload: was ListenAddress 0.0.0.0',
            'ListenAddress 127.0.0.1', 'Match Group administrators', '  AuthorizedKeysFile x')
        Get-Content -LiteralPath @(Get-Backup)[0].FullName | Should -Be $script:Original
    }

    It 'appends the address when there is no Match block' {
        Set-Content -LiteralPath $script:SshdConfig -Value 'Port 22', '#ListenAddress 0.0.0.0'
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig 6> $null | Should -Be 'changed'
        Get-Content -LiteralPath $script:SshdConfig | Should -Be @('Port 22', '#ListenAddress 0.0.0.0', 'ListenAddress 127.0.0.1')
    }

    It 'only restarts an sshd that still runs with the old addresses' {
        Set-Content -LiteralPath $script:SshdConfig -Value 'ListenAddress 127.0.0.1'
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig 6> $null | Should -Be 'changed'
        Should -Invoke Restart-Service -Times 1 -Exactly
        @(Get-Backup).Count | Should -Be 0
    }

    It 'restores the file when sshd -t refuses it, without a restart' {
        $env:LO_SSHD_TEST_EXIT = '1'
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig 6> $null | Should -Be 'failed'
        Get-Content -LiteralPath $script:SshdConfig | Should -Be $script:Original
        Should -Invoke Restart-Service -Times 0
    }

    It 'restores the file and restarts again when sshd does not move to loopback' {
        $script:BoundAfterRestart = @('0.0.0.0')
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig -TimeoutSec 0 6> $null | Should -Be 'failed'
        Get-Content -LiteralPath $script:SshdConfig | Should -Be $script:Original
        Should -Invoke Restart-Service -Times 2 -Exactly
    }

    It 'restores the file when the restart throws' {
        Mock Restart-Service { throw 'service did not start' }
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig 6> $null | Should -Be 'failed'
        Get-Content -LiteralPath $script:SshdConfig | Should -Be $script:Original
    }

    It 'leaves the file alone without administrator rights' {
        Mock Test-IsElevated { $false }
        Set-SshdLoopbackOnly -ConfigPath $script:SshdConfig 6> $null | Should -Be 'needs-admin'
        Get-Content -LiteralPath $script:SshdConfig | Should -Be $script:Original
        @(Get-Backup).Count | Should -Be 0
    }

    Context 'when setup-host.ps1 may change it' {
        BeforeEach {
            $problems = New-Object System.Collections.Generic.List[string]
            Mock Set-SshdLoopbackOnly { 'changed' }
        }

        It 'only reports without a switch' {
            Test-SshdListen -ConfigPath $script:SshdConfig 6> $null
            Should -Invoke Set-SshdLoopbackOnly -Times 0
            $problems.Count | Should -Be 1
        }

        It 'changes it when asked to' {
            Test-SshdListen -ConfigPath $script:SshdConfig -Change 6> $null
            Should -Invoke Set-SshdLoopbackOnly -Times 1 -Exactly
            $problems.Count | Should -Be 0
        }

        It 'never changes it with -OpenFirewall, and does not call it a problem' {
            Test-SshdListen -ConfigPath $script:SshdConfig -Change -LanWanted 6> $null
            Should -Invoke Set-SshdLoopbackOnly -Times 0
            $problems.Count | Should -Be 0
        }

        It 'is wired to -Install, -SshdLoopbackOnly and -OpenFirewall' {
            Get-Content -LiteralPath (Join-Path $script:WorkingDir 'setup-host.ps1') -Raw |
                Should -Match ([regex]::Escape('-Change:($Install -or $SshdLoopbackOnly) -LanWanted:$OpenFirewall'))
        }
    }

    It 'Get-SshdListenAddress counts only sshd on port 22' {
        # The real function, not the mock above.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WorkingDir 'common.ps1'), [ref]$null, [ref]$null)
        $body = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-SshdListenAddress' }, $true).Body.Extent.Text
        Mock Get-Process { [pscustomobject]@{ Id = 10 } }
        Mock Get-NetTCPConnection {
            [pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 22; OwningProcess = 10 }
            [pscustomobject]@{ LocalAddress = '0.0.0.0'; LocalPort = 22; OwningProcess = 99 }
            [pscustomobject]@{ LocalAddress = '0.0.0.0'; LocalPort = 80; OwningProcess = 10 }
        }
        & ([scriptblock]::Create($body.Trim().TrimStart('{').TrimEnd('}'))) | Should -Be @('127.0.0.1')
    }
}
