# Workspaces (ETH-61): every project, and every git worktree paired as a project of its own,
# gets ports of its own for every service; a worktree inherits its base project's tasks and
# services; nothing one workspace does stops another's services.
BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    $script:SavedProfile = $env:USERPROFILE
    # Mutagen keeps using the real data folder (no daemon for the test profile in TestDrive).
    $script:SavedMutagenData = $env:MUTAGEN_DATA_DIRECTORY
    if (-not $env:MUTAGEN_DATA_DIRECTORY -and $script:SavedProfile) { $env:MUTAGEN_DATA_DIRECTORY = Join-Path $script:SavedProfile '.mutagen' }
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')
    . (Join-Path $script:WorkingDir 'services.ps1')
    $script:Root = Join-Path $TestDrive '镜像 root'
    $script:Main = Join-Path $script:Root 'blog'
    $script:Tree = Join-Path $script:Root 'blog-eth-60'
    New-Item -ItemType Directory -Path $script:Main, $script:Tree -Force | Out-Null
    $script:Self = Get-Process -Id $PID

    # A blog with a dev server, an API and a preview that points at the API, as myBlog has.
    function script:New-BlogConfig {
        param([switch]$WithTree, [switch]$TreeFirst)
        $main = @{ name = 'blog'; workingPath = $script:Main; reasoningPath = '/srv/blog'; devServerPort = 5174
            tasks = @{ build = 'hugo --destination $env:TEMP\{{project}}-public'; 'dev-start' = 'hugo server --port {{devServerPort}}' }
            services = [ordered]@{
                api     = @{ command = 'wrangler dev --port {{port}} --var ORIGINS:http://127.0.0.1:5180'; port = 8787 }
                preview = @{ command = '$env:API=''http://127.0.0.1:8787''; hugo server --port {{port}} # api {{port:api}}'; port = 5180 }
            }
        }
        $tree = @{ name = 'blog-eth-60'; workingPath = $script:Tree; reasoningPath = '/srv/blog-eth-60'; devServerPort = 5190; base = 'blog' }
        $projects = if (-not $WithTree) { @($main) } elseif ($TreeFirst) { @($tree, $main) } else { @($main, $tree) }
        return (New-TestConfig -Projects $projects -Extra @{ mirrorRoot = $script:Root })
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
    $env:MUTAGEN_DATA_DIRECTORY = $script:SavedMutagenData
    Remove-Item Env:LOCAL_OFFLOAD_SERVICES_ROOT -ErrorAction SilentlyContinue
}

Describe 'workspaces' {
    BeforeEach {
        $env:LOCAL_OFFLOAD_SERVICES_ROOT = Join-Path $TestDrive ("services-" + [guid]::NewGuid().ToString('N'))
    }

    It 'reads and saves base, ports and syncIgnores' {
        $path = New-TestConfig -Projects @(@{ name = 'a'; workingPath = $script:Main; reasoningPath = '/a'; base = 'x'; ports = @{ api = 9001 }; syncIgnores = @('wt/one') })
        $config = Read-LocalOffloadConfig -Path $path
        $config.projects[0].base | Should -Be 'x'
        $config.projects[0].ports.api | Should -Be 9001
        @($config.projects[0].syncIgnores) | Should -Be @('wt/one')
        Save-ConfigProjects -Config $config
        $raw = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $raw.projects[0].base | Should -Be 'x'
        $raw.projects[0].ports.api | Should -Be 9001
        @($raw.projects[0].syncIgnores) | Should -Be @('wt/one')
        $plain = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(@{ name = 'b'; workingPath = $script:Main; reasoningPath = '/b' }))
        Save-ConfigProjects -Config $plain
        $rawPlain = (Get-Content -LiteralPath $plain.configPath -Raw | ConvertFrom-Json).projects[0]
        $rawPlain.PSObject.Properties.Name -join ',' | Should -Be 'name,workingPath,reasoningPath'
    }

    It 'a worktree inherits the base project''s tasks and services' {
        $config = Read-LocalOffloadConfig -Path (New-BlogConfig -WithTree)
        $tree = $config.projects[1]
        (@(Get-ProjectServices $config $tree) | ForEach-Object name) -join ',' | Should -Be 'dev,api,preview'
        Use-ConfigProject -Config $config -Project $tree
        $config.tasks.build | Should -Be 'hugo --destination $env:TEMP\{{project}}-public'
        Expand-TaskCommand -Command $config.tasks.build -Config $config | Should -Be 'hugo --destination $env:TEMP\blog-eth-60-public'
    }

    It 'gives every service of a worktree a port of its own and rewrites the addresses between them' {
        $path = New-BlogConfig -WithTree
        $config = Read-LocalOffloadConfig -Path $path
        Update-ProjectPorts -Config $config | Should -BeTrue
        $main = @(Get-ProjectServices $config $config.projects[0])
        $tree = @(Get-ProjectServices $config $config.projects[1])
        ($main | ForEach-Object port) -join ',' | Should -Be '5174,8787,5180'
        $treePorts = @($tree | ForEach-Object port)
        $treePorts[0] | Should -Be 5190
        $treePorts[1] | Should -BeGreaterThan 8787
        $treePorts[2] | Should -BeGreaterThan 5180
        foreach ($port in $treePorts) { @($main | ForEach-Object port) | Should -Not -Contain $port }
        $api = $tree | Where-Object name -EQ 'api'
        $preview = $tree | Where-Object name -EQ 'preview'
        $api.command | Should -Be "wrangler dev --port $($api.port) --var ORIGINS:http://127.0.0.1:$($preview.port)"
        $preview.command | Should -Be "`$env:API='http://127.0.0.1:$($api.port)'; hugo server --port $($preview.port) # api $($api.port)"
        # The base keeps its own commands.
        ($main | Where-Object name -EQ 'preview').command | Should -Be '$env:API=''http://127.0.0.1:8787''; hugo server --port 5180 # api 8787'
        # Saved: the next read gives the same ports without moving anything.
        $again = Read-LocalOffloadConfig -Path $path
        Update-ProjectPorts -Config $again | Should -BeFalse
        (@(Get-ProjectServices $again $again.projects[1]) | ForEach-Object port) -join ',' | Should -Be ($treePorts -join ',')
    }

    It 'the base keeps its ports when its worktree comes first in the list' {
        $config = Read-LocalOffloadConfig -Path (New-BlogConfig -WithTree -TreeFirst)
        [void](Update-ProjectPorts -Config $config -NoSave)
        $base = $config.projects | Where-Object name -EQ 'blog'
        (@(Get-ProjectServices $config $base) | ForEach-Object port) -join ',' | Should -Be '5174,8787,5180'
        $base.PSObject.Properties['ports'].Value | Should -BeNullOrEmpty
    }

    It 'moves a port two unrelated projects share; services of one project keep sharing theirs' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                @{ name = 'a'; workingPath = $script:Main; reasoningPath = '/a'; devServerPort = 47400; services = @{ api = @{ command = 'x {{port}}'; port = 47410 } } },
                @{ name = 'b'; workingPath = $script:Tree; reasoningPath = '/b'; devServerPort = 47420
                    services = [ordered]@{ api = @{ command = 'y {{port}}'; port = 47410 }; mirror = @{ command = 'z'; port = 47410 } } }
            ))
        [void](Update-ProjectPorts -Config $config -NoSave)
        $b = @(Get-ProjectServices $config $config.projects[1])
        ($b | Where-Object name -EQ 'api').port | Should -Be 47411
        ($b | Where-Object name -EQ 'mirror').port | Should -Be 47411
        ($b | Where-Object name -EQ 'api').command | Should -Be 'y 47411'
        (Get-ServiceDefinition $config $config.projects[0] 'api').port | Should -Be 47410
    }

    It 'svc-start never stops another workspace''s service on its port' {
        $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                @{ name = 'a'; workingPath = $script:Main; reasoningPath = '/a'; devServerPort = 47500 },
                @{ name = 'b'; workingPath = $script:Tree; reasoningPath = '/b'; devServerPort = 47500 }))
        Write-ServiceState 'b' 'dev' ([pscustomobject]@{ project = 'b'; service = 'dev'; pid = $PID; port = 47500; cwd = $script:Tree
                startedAt = $script:Self.StartTime.ToString('o'); log = '' })
        $output = @(Invoke-ServiceStart -Config $config -Definition (Get-ServiceDefinition $config $config.projects[0] 'dev') 6>&1 | ForEach-Object { if ($_ -is [int]) { $_ } else { "$_" } })
        $output[-1] | Should -Be 1
        $output | Should -Contain "PORT_BUSY=47500`tb/dev"
        Test-Path -LiteralPath (Get-ServiceStatePath 'b' 'dev') | Should -BeTrue
    }

    It 'project-add -Base registers a worktree with ports of its own' {
        $path = New-BlogConfig
        $result = Invoke-RunTask -Task project-add -Project blog-eth-60 -Base blog -WorkingPathB64 (ConvertTo-Base64Url $script:Tree) -ReasoningPathB64 (ConvertTo-Base64Url '/srv/blog/.wt/eth-60') -ConfigPath $path
        $result.ExitCode | Should -Be 0
        $result.Kv['PORTS'] | Should -Match '^dev:\d+,api:\d+,preview:\d+$'
        foreach ($pair in $result.Kv['PORTS'].Split(',')) { @(5174, 8787, 5180) | Should -Not -Contain ([int]$pair.Split(':')[1]) }
        $raw = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).projects[1]
        $raw.base | Should -Be 'blog'
        $lookup = Invoke-RunTask -Task project-lookup -ConfigPath $path -ReasoningPathB64 (ConvertTo-Base64Url '/srv/blog/.wt/eth-60')
        $lookup.Kv['PAIRED'] | Should -Be 'blog-eth-60'
        $lookup.Kv['PAIRED_BASE'] | Should -Be 'blog'
        $missing = Invoke-RunTask -Task project-add -Project other -Base nope -WorkingPathB64 (ConvertTo-Base64Url (Join-Path $script:Root 'other')) -ReasoningPathB64 (ConvertTo-Base64Url '/srv/other') -ConfigPath $path
        $missing.ExitCode | Should -Be 1
    }

    It 'project-prepare accepts a folder nested in the base project only with -Base' {
        $path = New-BlogConfig
        $target = ConvertTo-Base64Url (Join-Path $script:Root 'blog-nested')
        $nested = ConvertTo-Base64Url '/srv/blog/.worktrees/nested'
        $refused = Invoke-RunTask -Task project-prepare -ConfigPath $path -WorkingPathB64 $target -ReasoningPathB64 $nested
        $refused.ExitCode | Should -Be 2
        $refused.Kv['REFUSED'] | Should -Match 'blog'
        $ok = Invoke-RunTask -Task project-prepare -ConfigPath $path -WorkingPathB64 $target -ReasoningPathB64 $nested -Base blog
        $ok.ExitCode | Should -Be 0
        $other = Invoke-RunTask -Task project-prepare -ConfigPath $path -WorkingPathB64 $target -ReasoningPathB64 $nested -Base someone-else
        $other.ExitCode | Should -Be 2
    }

    It 'project-lookup prints the sync ignores as base64url' {
        $path = New-TestConfig -Projects @(@{ name = 'a'; workingPath = $script:Main; reasoningPath = '/srv/a'; syncIgnores = @('wt/z', 'wt/a b') }) -Extra @{ mirrorRoot = $script:Root }
        $lookup = Invoke-RunTask -Task project-lookup -ConfigPath $path -ReasoningPathB64 (ConvertTo-Base64Url '/srv/a')
        $lookup.Kv['PAIRED_IGNORES'] | Should -Be (ConvertTo-Base64Url "wt/a b`nwt/z")
        $none = Invoke-RunTask -Task project-lookup -ConfigPath (New-BlogConfig) -ReasoningPathB64 (ConvertTo-Base64Url '/srv/blog')
        $none.Kv['PAIRED_IGNORES'] | Should -Be ''
    }

    It 'Ensure-ProjectSync leaves out the project''s syncIgnores' {
        $text = Get-Content -LiteralPath (Join-Path $script:WorkingDir 'common.ps1') -Raw
        $text | Should -Match '--ignore=/\$\(\$ignore'
    }

    It 'project-remove -DeleteMirror deletes a folder in the mirror root and keeps one outside it' {
        $inside = Join-Path $script:Root 'gone'
        $outside = Join-Path $TestDrive 'outside-mirror'
        New-Item -ItemType Directory -Path (Join-Path $inside 'node_modules\x'), $outside -Force | Out-Null
        $path = New-TestConfig -Projects @(
            @{ name = 'gone'; workingPath = $inside; reasoningPath = '/srv/gone' },
            @{ name = 'kept'; workingPath = $outside; reasoningPath = '/srv/kept' }) -Extra @{ mirrorRoot = $script:Root }
        $env:LOCALAPPDATA_SAVED = $env:LOCALAPPDATA
        try {
            $gone = Invoke-RunTask -Task project-remove -Project gone -DeleteMirror -ConfigPath $path
            $gone.ExitCode | Should -Be 0
            $gone.Kv['MIRROR_DELETED'] | Should -Be $inside
            Test-Path -LiteralPath $inside | Should -BeFalse
            $kept = Invoke-RunTask -Task project-remove -Project kept -DeleteMirror -ConfigPath $path
            $kept.ExitCode | Should -Be 0
            $kept.Kv['MIRROR_KEPT'] | Should -Be $outside
            Test-Path -LiteralPath $outside | Should -BeTrue
            @((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).projects).Count | Should -Be 0
        } finally { Remove-Item Env:LOCALAPPDATA_SAVED -ErrorAction SilentlyContinue }
    }
}
