BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')

    # Writes extensions\<dir>\extension.json (a hashtable, or a raw string) and returns the
    # extensions found under a fresh extensionsPath.
    function Get-TestExtensions {
        param([Parameter(Mandatory)][System.Collections.IDictionary]$Manifests)
        $configPath = New-TestConfig
        $config = Read-LocalOffloadConfig -Path $configPath
        foreach ($dirName in $Manifests.Keys) {
            $dir = Join-Path $config.extensionsPath $dirName
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $manifest = $Manifests[$dirName]
            $text = if ($manifest -is [string]) { $manifest } else { ConvertTo-Json -InputObject $manifest -Depth 10 }
            [System.IO.File]::WriteAllText((Join-Path $dir 'extension.json'), $text, [System.Text.UTF8Encoding]::new($false))
        }
        return , $(Get-Extensions -Config $config).ToArray()
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'Get-Extensions' {
    It 'accepts a valid extension' {
        $list = Get-TestExtensions ([ordered]@{ tool = @{ schema = 1; forwards = @(@{ port = 4000 }) } })
        $list.Count | Should -Be 1
        $list[0].error | Should -BeNullOrEmpty
        $list[0].forwards[0].reasoningPort | Should -Be 4000
        $list[0].forwards[0].workingPort | Should -Be 4000
        $list[0].healthPort | Should -Be 4000
    }

    It 'returns an empty list when extensionsPath does not exist' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig)
        (Get-Extensions -Config $config).Count | Should -Be 0
    }

    It 'reports an unsupported schema as an error' {
        $list = Get-TestExtensions ([ordered]@{ tool = @{ schema = 99 } })
        $list[0].error | Should -Match 'schema 99 is not supported'
    }

    It 'rejects reasoningPort 2222, the main tunnel' {
        $list = Get-TestExtensions ([ordered]@{ tool = @{ schema = 1; forwards = @(@{ reasoningPort = 2222; workingPort = 4000 }) } })
        $list[0].error | Should -Match '2222'
        $list[0].error | Should -Match 'main tunnel'
    }

    It 'gives the error to the second extension that claims the same port' {
        $list = Get-TestExtensions ([ordered]@{
                aaa = @{ schema = 1; forwards = @(@{ port = 4100 }) }
                bbb = @{ schema = 1; forwards = @(@{ port = 4100 }) }
            })
        $list.Count | Should -Be 2
        $list[0].name | Should -Be 'aaa'
        $list[0].error | Should -BeNullOrEmpty
        $list[1].name | Should -Be 'bbb'
        $list[1].error | Should -Match 'already used by extension aaa'
    }

    It 'rejects the name "a b"' {
        $list = Get-TestExtensions ([ordered]@{ tool = @{ schema = 1; name = 'a b' } })
        $list[0].error | Should -Match "name 'a b'"
    }

    It 'turns a string start into command, cwd and waitSec' {
        $list = Get-TestExtensions ([ordered]@{ tool = @{ schema = 1; start = 'run-it.cmd --flag' } })
        $list[0].error | Should -BeNullOrEmpty
        $list[0].start.command | Should -Be 'run-it.cmd --flag'
        $list[0].start.cwd | Should -Be $list[0].dir
        $list[0].start.waitSec | Should -Be 30
    }

    It 'reports invalid JSON as an error on that extension only' {
        $list = Get-TestExtensions ([ordered]@{
                aaa = '{ not json'
                bbb = @{ schema = 1 }
            })
        $list[0].error | Should -Not -BeNullOrEmpty
        $list[1].error | Should -BeNullOrEmpty
    }
    It 'reads syncProjects, once each, and defaults to none' {
        $list = Get-TestExtensions ([ordered]@{
                aaa = @{ schema = 1; syncProjects = @('site', 'docs', 'site') }
                bbb = @{ schema = 1 }
            })
        $list[0].error | Should -BeNullOrEmpty
        $list[0].syncProjects | Should -Be @('site', 'docs')
        $list[1].syncProjects.Count | Should -Be 0
    }

    It 'rejects syncProjects that are not names' {
        $list = Get-TestExtensions ([ordered]@{ tool = @{ schema = 1; syncProjects = @(@{ name = 'site' }) } })
        $list[0].error | Should -Match 'syncProjects'
    }
}

Describe 'Start-ExtensionTunnel' {
    BeforeAll {
        $script:StateDir = Join-Path $TestDrive 'state'
        New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
    }
    BeforeEach {
        Mock Get-StateDirectory { $script:StateDir }
        Mock Get-LocalOffloadDir { $script:StateDir }
        Mock Find-UntrackedBridgeProcess { @() }
        Mock Clear-ReasoningListeners { [pscustomobject]@{ Ok = $true; Cleared = @(); Busy = @(); Kept = @() } }
        Mock Start-Sleep { }
        # This process stands in for the tunnel; nothing may stop it.
        Mock Stop-ProcessTrees { if ($ProcessIds -contains $PID) { throw 'stopped the tunnel' } }
        Mock Get-ProcessStartTime { $null }
        $script:Started = @()
        Mock Start-DetachedCommand {
            $script:Started += $Command
            [System.IO.File]::AppendAllText($LogPath, "`n===== now ext-tunnel: x =====`n$script:TunnelLog")
            return $script:TunnelId
        }
        $script:TunnelLog = ''
        $script:TunnelId = $PID
        $script:ExtensionVerifySec = 1
        $script:RunningTunnelVerifySec = 1
        Remove-Item -Path (Join-Path $script:StateDir '*') -Force -ErrorAction SilentlyContinue
        $script:Config = [pscustomobject]@{ reasoningHost = 'reasoning' }
        Mock Get-ExtensionForwardSpecs { @('127.0.0.1:4000:127.0.0.1:4000', '127.0.0.1:4100:127.0.0.1:4100') }
        $script:Answer = { "OPEN=4000`nOPEN=4100`n__LOCAL_OFFLOAD_END__" }
        Mock Invoke-SshCapture { [pscustomobject]@{ Ok = $true; ExitCode = 0; TimedOut = $false; Error = ''; Output = (& $script:Answer) } }
        function script:Get-ExtState { Read-StateJson -Name 'ext-tunnel.json' }
        # An ID no process has.
        $script:DeadId = 2147480000
    }

    It 'returns 0 once every port accepts a connection, and bounds the connection attempt' {
        Start-ExtensionTunnel -Config $script:Config | Should -Be 0
        $script:Started | Should -Match "'ConnectTimeout=15'"
        (Get-ExtState).pid | Should -Be $PID
    }

    It 'returns 1 for a port that does not work, names it, and keeps the process and its state file' {
        $script:Answer = { "OPEN=4000`n__LOCAL_OFFLOAD_END__" }
        $failure = $null
        Start-ExtensionTunnel -Config $script:Config -Failure ([ref]$failure) | Should -Be 1
        $failure.Ports | Should -Be @(4100)
        (Get-ExtState).pid | Should -Be $PID
    }

    It 'also checks a tunnel that already runs, and leaves it running' {
        Start-ExtensionTunnel -Config $script:Config | Should -Be 0
        $script:Answer = { "OPEN=4100`n__LOCAL_OFFLOAD_END__" }
        $failure = $null
        Start-ExtensionTunnel -Config $script:Config -Failure ([ref]$failure) | Should -Be 1
        $failure.Ports | Should -Be @(4000)
        $script:Started.Count | Should -Be 1
        (Get-ExtState).pid | Should -Be $PID
    }

    It 'keeps the state file of one that lost its connection, for the watchdog' {
        # A refused port of an earlier start, still in the same log, is not this one's cause.
        [System.IO.File]::WriteAllText((Join-Path $script:StateDir 'ext-tunnel.log'), "Error: remote port forwarding failed for listen port 4000`n")
        $script:TunnelId = $script:DeadId
        $script:TunnelLog = "ssh: connect to host reasoning port 22: Connection timed out`n"
        Start-ExtensionTunnel -Config $script:Config | Should -Be 1
        (Get-ExtState).pid | Should -Be $script:DeadId
    }

    It 'drops the state file when the reasoning side refused a port' {
        $script:TunnelId = $script:DeadId
        $script:TunnelLog = "Error: remote port forwarding failed for listen port 4100`n"
        $failure = $null
        Start-ExtensionTunnel -Config $script:Config -Failure ([ref]$failure) | Should -Be 1
        $failure.Reason | Should -Match '4100 已被占用'
        Get-ExtState | Should -BeNullOrEmpty
    }

    It 'blames only the extension whose port does not work' {
        Mock Get-Extensions {
            , @(
                [pscustomobject]@{ name = 'good'; enabled = $true; error = ''; syncProjects = @(); forwards = @([pscustomobject]@{ reasoningPort = 4000 }) },
                [pscustomobject]@{ name = 'bad'; enabled = $true; error = ''; syncProjects = @(); forwards = @([pscustomobject]@{ reasoningPort = 4100 }) })
        }
        $script:Answer = { "OPEN=4000`n__LOCAL_OFFLOAD_END__" }
        $step = Invoke-ExtensionStartup -Config $script:Config
        $step.Warnings.Count | Should -Be 0
        $step.Extensions[0].status | Should -Be '端口 4000 已转发'
        $step.Extensions[1].status | Should -Be '有问题'
        $step.Extensions[1].problems | Should -Match '4100'
    }
}
