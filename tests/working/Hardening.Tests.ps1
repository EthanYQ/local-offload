BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')
    # setup-host.ps1 and bridge-watchdog.ps1 run their main part when dot-sourced: load
    # only the functions under test.
    foreach ($entry in @(
            @{ File = 'setup-host.ps1'; Names = @('Split-AuthorizedKeyLine', 'Format-AuthorizedKeyLine', 'Update-AuthorizedKeyLines', 'Update-AuthorizedKeysFile') },
            @{ File = 'bridge-watchdog.ps1'; Names = @('Test-BridgeIdle') })) {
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

    It 'rejects text that is not a public key' {
        { Format-AuthorizedKeyLine -PublicKey 'not a key' } | Should -Throw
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

Describe 'bridge-watchdog.ps1' {
    BeforeAll {
        $script:StateDir = Join-Path $script:WorkingDir '.state'
        $script:WatchdogLog = Join-Path $script:StateDir 'watchdog.log'
        # A real tunnel's state would make the watchdog keep running: test only in a copy.
        $script:HasTunnel = Test-Path -LiteralPath (Join-Path $script:StateDir 'ssh-tunnel.json')
        function Invoke-Watchdog {
            param([string]$ConfigPath)
            $before = if (Test-Path -LiteralPath $script:WatchdogLog) { @(Get-Content -LiteralPath $script:WatchdogLog).Count } else { 0 }
            & pwsh -NoProfile -File (Join-Path $script:WorkingDir 'bridge-watchdog.ps1') -ConfigPath $ConfigPath -DryRun *> $null
            $code = $LASTEXITCODE
            return [pscustomobject]@{ ExitCode = $code; Log = (@(Get-Content -LiteralPath $script:WatchdogLog) | Select-Object -Skip $before) -join "`n" }
        }
    }

    It 'exits at once when tunnelIdleHours is 0' -Skip:$script:HasTunnel {
        $result = Invoke-Watchdog -ConfigPath (New-TestConfig)
        $result.ExitCode | Should -Be 0
        $result.Log | Should -Match 'idle close is off'
    }

    It 'exits when the tunnel is not running' -Skip:$script:HasTunnel {
        $result = Invoke-Watchdog -ConfigPath (New-TestConfig -Extra @{ tunnelIdleHours = 2 })
        $result.ExitCode | Should -Be 0
        $result.Log | Should -Match 'watchdog started .*2 h.*dry run'
        $result.Log | Should -Match 'the tunnel is not running'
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
