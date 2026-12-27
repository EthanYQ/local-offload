BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    New-Item -ItemType Directory -Path $env:USERPROFILE -Force | Out-Null
    . (Join-Path $script:WorkingDir 'common.ps1')
    # The code files and the state go to $TestDrive: never the checkout's .state\ (the suite
    # may run inside a live install).
    $script:LocalOffloadDir = Join-Path $TestDrive 'working'
    New-Item -ItemType Directory -Path $script:LocalOffloadDir -Force | Out-Null
    foreach ($name in $script:BridgeCodeFiles) { Set-Content -LiteralPath (Join-Path $script:LocalOffloadDir $name) -Value "# $name" }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'Get-BridgeCodeHash' {
    It 'is stable, and changes when a code file changes' {
        $first = Get-BridgeCodeHash
        Get-BridgeCodeHash | Should -Be $first
        Add-Content -LiteralPath (Join-Path $script:LocalOffloadDir 'bridge-watchdog.ps1') -Value '# changed'
        Get-BridgeCodeHash | Should -Not -Be $first
    }

    It 'ignores files outside the bridge code' {
        $first = Get-BridgeCodeHash
        Set-Content -LiteralPath (Join-Path $script:LocalOffloadDir 'run-task.ps1') -Value '# any'
        Get-BridgeCodeHash | Should -Be $first
    }
}

Describe 'Get-BridgeCodeState' {
    AfterEach {
        Remove-StateJson -Name 'ssh-tunnel.json'
        Remove-StateJson -Name 'bridge.json'
    }

    It 'is down when no main tunnel runs' {
        Get-BridgeCodeState | Should -Be 'down'
    }

    It 'is stale when the tunnel was started without bridge.json (an older bridge)' {
        Mock Get-TrackedProcess { [pscustomobject]@{ Id = 4242 } }
        Get-BridgeCodeState | Should -Be 'stale'
    }

    It 'is current with the same code and the same tunnel' {
        Mock Get-TrackedProcess { [pscustomobject]@{ Id = 4242 } }
        Write-StateJson -Name 'bridge.json' -Value ([pscustomobject]@{ pid = 4242; codeHash = (Get-BridgeCodeHash) }) | Out-Null
        Get-BridgeCodeState | Should -Be 'current'
    }

    It 'is stale when the code changed since the bridge started' {
        Mock Get-TrackedProcess { [pscustomobject]@{ Id = 4242 } }
        Write-StateJson -Name 'bridge.json' -Value ([pscustomobject]@{ pid = 4242; codeHash = 'older' }) | Out-Null
        Get-BridgeCodeState | Should -Be 'stale'
    }

    It 'is stale when an untracked main tunnel runs (given the config)' {
        Mock Find-UntrackedBridgeProcess { [pscustomobject]@{ Id = 77 } } -ParameterFilter { $Kind -eq 'main' }
        Get-BridgeCodeState -Config ([pscustomobject]@{ reasoningHost = 'h' }) | Should -Be 'stale'
        Get-BridgeCodeState | Should -Be 'down'
    }

    It 'is stale when bridge.json belongs to another tunnel' {
        Mock Get-TrackedProcess { [pscustomobject]@{ Id = 4242 } }
        Write-StateJson -Name 'bridge.json' -Value ([pscustomobject]@{ pid = 1; codeHash = (Get-BridgeCodeHash) }) | Out-Null
        Get-BridgeCodeState | Should -Be 'stale'
    }
}

Describe 'Get-RescueRemoteCommand' {
    BeforeAll {
        # bridge-restart.ps1 runs its main part when dot-sourced: load the function only.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WorkingDir 'bridge-restart.ps1'), [ref]$null, [ref]$null)
        $function = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-RescueRemoteCommand' }, $true)
        . ([scriptblock]::Create($function.Extent.Text))
        # Runs the command as sshd would; $During runs once it is up. Returns the seconds taken.
        function Invoke-Rescue([int]$Seconds, [string]$During) {
            $env:LO_CMD = Get-RescueRemoteCommand -Seconds $Seconds
            $env:LO_DURING = $During
            $saved = $env:HOME
            $env:HOME = Join-Path $TestDrive 'rescue home'
            New-Item -ItemType Directory -Path (Join-Path $env:HOME '.cache/local-offload') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $env:HOME '.cache/local-offload/rescue-end') -Value 'stale'
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            try { & bash -c 'sh -c "$LO_CMD" & r=$!; sleep 1; kill -0 $r || exit 9; eval "$LO_DURING"; wait $r; exit 0' }
            finally { $env:HOME = $saved; Remove-Item Env:LO_CMD, Env:LO_DURING }
            $LASTEXITCODE | Should -Be 0
            return $watch.Elapsed.TotalSeconds
        }
    }

    It 'has no double quotes and single quotes only around the script' {
        $command = Get-RescueRemoteCommand -Seconds 600
        $command | Should -Not -Match '"'
        $command | Should -Match "^exec bash -c '[^']*'$"
        $command | Should -Match 'local-offload-rescue sleep 600\)'
    }

    It 'ignores a stop file left from before and ends when a new one appears' -Skip:(-not $IsLinux) {
        Invoke-Rescue -Seconds 30 -During 'touch "$HOME/.cache/local-offload/rescue-end"' | Should -BeLessThan 10
        Test-Path -LiteralPath (Join-Path $TestDrive 'rescue home/.cache/local-offload/rescue-end') | Should -BeFalse
    }

    It 'ends by itself after the given time' -Skip:(-not $IsLinux) {
        Invoke-Rescue -Seconds 3 -During ':' | Should -BeLessThan 10
    }
}

Describe 'rescueReversePort' {
    It 'defaults to sshReversePort + 100' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ sshReversePort = 2300 })
        $config.rescueReversePort | Should -Be 2400
    }

    It 'can be set' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ rescueReversePort = 2999 })
        $config.rescueReversePort | Should -Be 2999
        Get-RescueReversePort -Config $config | Should -Be 2999
    }

    It 'the default steps past ports an extension forwards, which keep working' {
        $extensions = Join-Path $TestDrive 'rescue-ext'
        New-Item -ItemType Directory -Path (Join-Path $extensions 'tool') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $extensions 'tool\extension.json') -Value '{ "schema": 1, "forwards": [ { "port": 2322 }, { "port": 2323 } ] }'
        $config = Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ sshReversePort = 2222; extensionsPath = $extensions })
        @(Get-Extensions -Config $config)[0].error | Should -BeNullOrEmpty
        Get-RescueReversePort -Config $config | Should -Be 2324
    }

    It 'a configured rescue port is reserved against extensions' {
        $extensions = Join-Path $TestDrive 'rescue-ext2'
        New-Item -ItemType Directory -Path (Join-Path $extensions 'tool') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $extensions 'tool\extension.json') -Value '{ "schema": 1, "forwards": [ { "port": 2500 } ] }'
        $config = Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ rescueReversePort = 2500; extensionsPath = $extensions })
        @(Get-Extensions -Config $config)[0].error | Should -Match 'rescue tunnel'
    }
}
