BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path ([System.IO.Path]::GetTempPath()) ("lo-profile-" + [guid]::NewGuid().ToString('N'))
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
}
