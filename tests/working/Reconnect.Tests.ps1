BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')
    # Both scripts run their main part when dot-sourced: load only the functions under test.
    foreach ($entry in @(
            @{ File = 'bridge-watchdog.ps1'; Names = @('Get-SuspendedTime', 'Get-TunnelCondition', 'New-ReconnectState', 'Update-Reconnect') },
            @{ File = 'agent-terminal.ps1'; Names = @('ConvertTo-Base64UrlText', 'Get-AgentSessionCommand', 'Get-TerminalResetText', 'Invoke-WithReconnect') })) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WorkingDir $entry.File), [ref]$null, [ref]$null)
        foreach ($name in $entry.Names) {
            $function = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
            if (-not $function) { throw "$name not found in working/$($entry.File) (renamed or moved?)" }
            . ([scriptblock]::Create($function.Extent.Text))
        }
    }
    $script:Log = [System.Collections.Generic.List[string]]::new()
    function Write-WatchdogLog { param([string]$Message, [string]$Level) $script:Log.Add("$Level $Message") }
}

AfterAll { $env:USERPROFILE = $script:SavedProfile }

Describe 'Get-ReconnectDelay' {
    It 'grows to 60 seconds and stays there' {
        @(0, 1, 2, 3, 4, 5, 6, 500 | ForEach-Object { Get-ReconnectDelay -Failures $_ }) | Should -Be @(0, 5, 10, 20, 40, 60, 60, 60)
    }
}

Describe 'Get-TunnelCondition' {
    It 'tells a lost tunnel from a stopped one' {
        Get-TunnelCondition -Running $true -HasState $true -Reconnecting $false | Should -Be 'up'
        Get-TunnelCondition -Running $false -HasState $true -Reconnecting $false | Should -Be 'lost'
        # A failed start removes the state file; the reconnect goes on.
        Get-TunnelCondition -Running $false -HasState $false -Reconnecting $true | Should -Be 'lost'
        Get-TunnelCondition -Running $false -HasState $false -Reconnecting $false | Should -Be 'stopped'
    }
}

Describe 'Get-SuspendedTime' {
    It 'ignores normal jitter and returns the time asleep' {
        (Get-SuspendedTime -Elapsed ([timespan]::FromSeconds(18)) -Expected ([timespan]::FromSeconds(15))).TotalSeconds | Should -Be 0
        (Get-SuspendedTime -Elapsed ([timespan]::FromHours(8)) -Expected ([timespan]::FromSeconds(15))).TotalHours | Should -BeGreaterThan 7.9
    }
}

Describe 'Update-Reconnect' {
    BeforeEach {
        $script:Log.Clear()
        $script:Calls = 0
        $script:State = New-ReconnectState 'tunnel'
        $script:Now = Get-Date
    }

    It 'does nothing while the tunnel is up' {
        Update-Reconnect -State $State -Condition up -Now $Now -Restart { $script:Calls++; $true }
        $Calls | Should -Be 0
        $Log.Count | Should -Be 0
    }

    It 'restarts a lost tunnel at once and reports it only after it held for a minute' {
        Update-Reconnect -State $State -Condition lost -Now $Now -Restart { $script:Calls++; $true }
        $Calls | Should -Be 1
        Update-Reconnect -State $State -Condition up -Now (Get-Date).AddSeconds(15) -Restart { $script:Calls++; $true }
        ($Log -join "`n") | Should -Not -Match 'reconnected\.'
        Update-Reconnect -State $State -Condition up -Now (Get-Date).AddSeconds(61) -Restart { $script:Calls++; $true }
        ($Log -join "`n") | Should -Match 'reconnected\.'
        $State.active | Should -BeFalse
        $Calls | Should -Be 1
    }

    It 'waits longer after each failed attempt' {
        Update-Reconnect -State $State -Condition lost -Now $Now -Restart { $script:Calls++; $false }
        Update-Reconnect -State $State -Condition lost -Now (Get-Date).AddSeconds(3) -Restart { $script:Calls++; $false }
        $Calls | Should -Be 1
        Update-Reconnect -State $State -Condition lost -Now (Get-Date).AddSeconds(6) -Restart { $script:Calls++; $false }
        $Calls | Should -Be 2
        ($State.nextAt - (Get-Date)).TotalSeconds | Should -BeGreaterThan 8
    }

    It 'also waits when the started tunnel does not hold' {
        Update-Reconnect -State $State -Condition lost -Now $Now -Restart { $script:Calls++; $true }
        $later = (Get-Date).AddSeconds(15)
        Update-Reconnect -State $State -Condition lost -Now $later -Restart { $script:Calls++; $true }
        $Calls | Should -Be 1
        Update-Reconnect -State $State -Condition lost -Now $later.AddSeconds(6) -Restart { $script:Calls++; $true }
        $Calls | Should -Be 2
    }
}

Describe 'agent-terminal.ps1' {
    It 'reconnects on 255 only, waiting longer each time, and keeps the last exit code' {
        $script:Codes = [System.Collections.Generic.Queue[int]]::new([int[]]@(255, 255, 255, 0))
        $script:Waits = @()
        Invoke-WithReconnect -Connect { $global:LASTEXITCODE = $script:Codes.Dequeue() } -Wait { param($Seconds) $script:Waits += $Seconds } 6> $null
        $script:ConnectExitCode | Should -Be 0
        $script:Waits | Should -Be @(5, 10, 20)
        $script:Codes.Count | Should -Be 0
    }

    It 'does not reconnect after an error of the remote script' {
        $script:Runs = 0
        Invoke-WithReconnect -Connect { $script:Runs++; $global:LASTEXITCODE = 1 } -Wait { throw 'waited' }
        $script:Runs | Should -Be 1
        $script:ConnectExitCode | Should -Be 1
    }

    It 'sends folder and command as base64url, so nothing needs quoting' {
        $line = Get-AgentSessionCommand -Client abc -Dir "/home/u/dev 目录" -Command "claude -c 'x'" -New
        $line | Should -Match '^~/\.claude/skills/local-offload/reasoning/agent-session\.sh --client abc --dir-b64 [A-Za-z0-9_-]+ --command-b64 [A-Za-z0-9_-]+ --new$'
    }

    It 'leaves the choice of the conversation to the reasoning side without -Command' {
        Get-AgentSessionCommand -Client abc -Dir /home/u/dev | Should -Not -Match 'command'
    }

    It 'runs the agent on the reasoning side only' {
        $text = Get-Content -LiteralPath (Join-Path $script:WorkingDir 'agent-terminal.ps1') -Raw
        $text | Should -Not -Match '(?m)^\s*&?\s*claude\b'
    }
}
