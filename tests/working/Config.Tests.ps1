BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    # common.ps1 reads $env:USERPROFILE for the default extensionsPath: keep it in a temp dir.
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')
    . (Join-Path $script:WorkingDir 'services.ps1')  # Expand-TaskCommand
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'Read-LocalOffloadConfig' {
    It 'turns a legacy single-project config into one project named after the working folder' {
        $path = New-TestConfig -Extra @{
            remoteHost         = 'legacy.example'
            localProjectPath   = 'C:\dev\my-app'
            remoteProjectPath  = '/srv/my-app'
        }
        # The legacy host key replaces the default reasoningHost.
        $raw = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $raw.PSObject.Properties.Remove('reasoningHost')
        Set-Content -LiteralPath $path -Value ($raw | ConvertTo-Json -Depth 10) -Encoding utf8
        $config = Read-LocalOffloadConfig -Path $path
        $config.projects.Count | Should -Be 1
        $config.projects[0].name | Should -Be 'my-app'
        $config.projects[0].workingPath | Should -Be 'C:\dev\my-app'
        $config.projects[0].reasoningPath | Should -Be '/srv/my-app'
        $config.reasoningHost | Should -Be 'legacy.example'
    }

    It 'fills in defaults' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig)
        $config.projects.Count | Should -Be 0
        $config.sshReversePort | Should -Be 2222
        $config.devServerPort | Should -Be 5173
    }

    It 'throws on a missing file and returns $null with -AllowMissing' {
        $missing = Join-Path $TestDrive 'no-such-config.json'
        { Read-LocalOffloadConfig -Path $missing } | Should -Throw
        Read-LocalOffloadConfig -Path $missing -AllowMissing | Should -BeNullOrEmpty
    }
}

Describe 'Select-ConfigProject' {
    BeforeAll {
        $path = New-TestConfig -Projects @(
            @{ name = 'root'; workingPath = 'C:\w\root'; reasoningPath = '/p' },
            @{ name = 'sub'; workingPath = 'C:\w\sub'; reasoningPath = '/p/sub' }
        )
        $script:Config = Read-LocalOffloadConfig -Path $path
    }

    It 'prefers the longest matching prefix' {
        (Select-ConfigProject -Config $script:Config -ReasoningPath '/p/sub/x').name | Should -Be 'sub'
        (Select-ConfigProject -Config $script:Config -ReasoningPath '/p/other').name | Should -Be 'root'
        (Select-ConfigProject -Config $script:Config -ReasoningPath '/p').name | Should -Be 'root'
    }

    It 'compares by path segment, not by string prefix' {
        Select-ConfigProject -Config $script:Config -ReasoningPath '/p2' | Should -BeNullOrEmpty
        Select-ConfigProject -Config $script:Config -ReasoningPath '/p2/x' | Should -BeNullOrEmpty
    }

    It 'selects by name' {
        (Select-ConfigProject -Config $script:Config -Name 'sub').reasoningPath | Should -Be '/p/sub'
        Select-ConfigProject -Config $script:Config -Name 'nope' | Should -BeNullOrEmpty
    }
}

Describe 'Use-ConfigProject' {
    It 'lets the project devServerPort and tasks override the global ones' {
        $path = New-TestConfig -Extra @{
            devServerPort = 5000
            tasks         = @{ build = 'global-build'; lint = 'global-lint' }
        } -Projects @(
            @{ name = 'a'; workingPath = 'C:\w\a'; reasoningPath = '/a'; devServerPort = 6001; tasks = @{ build = 'a-build' } },
            @{ name = 'b'; workingPath = 'C:\w\b'; reasoningPath = '/b' }
        )
        $config = Read-LocalOffloadConfig -Path $path
        Use-ConfigProject -Config $config -Project (Select-ConfigProject -Config $config -Name 'a')
        $config.devServerPort | Should -Be 6001
        $config.tasks.build | Should -Be 'a-build'
        $config.tasks.lint | Should -Be 'global-lint'
        $config.workingProjectPath | Should -Be 'C:\w\a'
        Use-ConfigProject -Config $config -Project (Select-ConfigProject -Config $config -Name 'b')
        $config.devServerPort | Should -Be 5000
        $config.tasks.build | Should -Be 'global-build'
    }
}

Describe 'Expand-TaskCommand' {
    It 'replaces {{devServerPort}} and {{workingProjectPath}}' {
        $config = [pscustomobject]@{ devServerPort = 5173; workingProjectPath = 'C:\dev\app'; reasoningProjectPath = '/srv/app' }
        Expand-TaskCommand -Command 'vite --port {{devServerPort}} {{workingProjectPath}}' -Config $config |
            Should -Be 'vite --port 5173 C:\dev\app'
    }

    It 'fills in {{project}}, {{port:<service>}} and the project''s dev port' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                @{ name = 'site'; workingPath = 'C:\w\site'; reasoningPath = '/site'; devServerPort = 6100; services = @{ api = @{ command = 'x'; port = 8800 } } }))
        Use-ConfigProject -Config $config -Project $config.projects[0]
        Expand-TaskCommand -Command 'out %TEMP%\{{project}}-public --api {{port:api}} --dev {{devServerPort}} {{port:none}}' -Config $config |
            Should -Be 'out %TEMP%\site-public --api 8800 --dev 6100 {{port:none}}'
    }

    It 'keeps a path with spaces and Chinese characters intact' {
        $config = [pscustomobject]@{ devServerPort = 1; workingProjectPath = 'D:\我的 项目\app one'; reasoningProjectPath = '/x' }
        Expand-TaskCommand -Command 'cd "{{workingProjectPath}}"' -Config $config | Should -Be 'cd "D:\我的 项目\app one"'
    }
}

Describe 'handoff.ps1' {
    BeforeAll {
        $project = Join-Path $TestDrive 'handoff app'
        New-Item -ItemType Directory -Path $project -Force | Out-Null
        $script:HandoffConfig = New-TestConfig -Projects @(@{ name = 'app'; workingPath = $project; reasoningPath = '/srv/dev/app' }) -Extra @{ reasoningDevRoot = '/srv/开发 root' }
        $script:Handoff = Join-Path $script:WorkingDir 'handoff.ps1'
    }

    It 'prints REASONING_DEV_ROOT in the env format' {
        $output = (& pwsh -NoProfile -File $script:Handoff -Format env -ConfigPath $script:HandoffConfig 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match "(?m)^REASONING_DEV_ROOT='/srv/开发 root'$"
    }

    It 'passes --reasoning-dev-root in the args format' {
        $output = (& pwsh -NoProfile -File $script:Handoff -Format args -ConfigPath $script:HandoffConfig 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match "--reasoning-dev-root '/srv/开发 root'"
    }

    It 'leaves REASONING_DEV_ROOT out when it is empty' {
        $config = New-TestConfig
        $envOut = (& pwsh -NoProfile -File $script:Handoff -Format env -ConfigPath $config 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 0
        $envOut | Should -Not -Match 'REASONING_DEV_ROOT'
        $flags = (& pwsh -NoProfile -File $script:Handoff -Format args -ConfigPath $config 2>&1) -join "`n"
        $flags | Should -Not -Match 'reasoning-dev-root'
    }
}
