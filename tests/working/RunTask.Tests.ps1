BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    $script:Root = Join-Path $TestDrive 'run'
    $script:ProjectDir = Join-Path $script:Root 'proj'
    $script:Profile = Join-Path $script:Root 'profile'
    New-Item -ItemType Directory -Path $script:ProjectDir, $script:Profile -Force | Out-Null
    $script:Config = New-TestConfig -Projects @(
        @{ name = 'alpha'; workingPath = $script:ProjectDir; reasoningPath = '/srv/alpha' },
        @{ name = 'beta'; workingPath = $script:ProjectDir; reasoningPath = '/srv/beta' }
    ) -Extra @{ tasks = @{ shout = 'Write-Output "port={{devServerPort}}"' } }
    $script:Paired = ConvertTo-Base64Url '/srv/alpha/sub'
    $script:Unpaired = ConvertTo-Base64Url '/srv/gamma'
    # Child processes inherit this: nothing touches the real profile.
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = $script:Profile
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'run-task.ps1' {
    It 'prints PROTOCOL and REV for __version__ without any config' {
        $expected = (Get-Content -LiteralPath (Join-Path $script:WorkingDir '..\PROTOCOL') -Raw).Trim()
        $result = Invoke-RunTask -Task __version__ -ConfigPath (Join-Path $script:Root 'no-such-config.json')
        $result.ExitCode | Should -Be 0
        $result.Kv['PROTOCOL'] | Should -Be $expected
        $result.Kv.ContainsKey('REV') | Should -BeTrue
        $result.Kv['REV'] | Should -Not -BeNullOrEmpty
    }

    It 'exits 1 for an unknown task and lists the built-in tasks' {
        $result = Invoke-RunTask -Task no-such-task -ConfigPath $script:Config -ReasoningPathB64 $script:Paired
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'chrome-start'
        $result.Output | Should -Match 'sync-flush'
    }

    It 'treats the removed git tasks as unknown tasks' {
        foreach ($task in 'git-state', 'git-adopt', 'git-eol', 'project-snapshot', 'project-apply', 'project-clone') {
            $result = Invoke-RunTask -Task $task -ConfigPath $script:Config -ReasoningPathB64 $script:Paired
            $result.ExitCode | Should -Be 1 -Because $task
            $result.Output | Should -Match "未知任务：$task" -Because $task
            $builtIn = ($result.Output -split "`n" | Where-Object { $_ -like '内置任务：*' })
            $builtIn | Should -Not -BeNullOrEmpty
            $builtIn | Should -Not -Match 'git-|project-snapshot|project-apply|project-clone'
        }
    }

    It 'exits 4 and prints UNPAIRED= for a project task in an unpaired directory' {
        $result = Invoke-RunTask -Task build -ConfigPath $script:Config -ReasoningPathB64 $script:Unpaired
        $result.ExitCode | Should -Be 4
        $result.Kv['UNPAIRED'] | Should -Be '/srv/gamma'
    }

    It 'propagates the exit code of an ad-hoc command' {
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('Write-Output ok; exit 3'))
        $result = Invoke-RunTask -CommandBase64 $b64 -NoFlush -ConfigPath $script:Config -ReasoningPathB64 $script:Paired
        $result.ExitCode | Should -Be 3
        $result.Output | Should -Match '(?m)^ok$'
        $result.Output | Should -Not -Match 'UNPAIRED='
    }

    It 'runs an ad-hoc command from an unpaired directory in the user profile' {
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('(Get-Location).Path'))
        $result = Invoke-RunTask -CommandBase64 $b64 -NoFlush -ConfigPath $script:Config -ReasoningPathB64 $script:Unpaired
        $result.ExitCode | Should -Be 0
        $result.Kv['UNPAIRED'] | Should -Be '/srv/gamma'
        $result.Output | Should -Match ([regex]::Escape($script:Profile))
    }

    It 'runs an ad-hoc command in the paired project directory' {
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('(Get-Location).Path'))
        $result = Invoke-RunTask -CommandBase64 $b64 -NoFlush -ConfigPath $script:Config -ReasoningPathB64 $script:Paired
        $result.Output | Should -Match ([regex]::Escape($script:ProjectDir))
    }

    It 'exits 1 when -CommandBase64 is not valid Base64' {
        $result = Invoke-RunTask -CommandBase64 '!!not base64!!' -NoFlush -ConfigPath $script:Config -ReasoningPathB64 $script:Paired
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'Base64'
    }

    It 'lists the project names for -Task projects' {
        $result = Invoke-RunTask -Task projects -ConfigPath $script:Config
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'PROJECT=alpha'
        $result.Output | Should -Match 'PROJECT=beta'
    }

    It 'runs a configured task with its placeholders expanded' {
        $result = Invoke-RunTask -Task shout -NoFlush -ConfigPath $script:Config -ReasoningPathB64 $script:Paired
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match '(?m)^port=5173$'
    }
}
