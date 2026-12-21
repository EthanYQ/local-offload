BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')
    . (Join-Path $script:WorkingDir 'services.ps1')
    $script:Root = Join-Path $TestDrive 'svc'
    $script:A = Join-Path $script:Root 'a'
    $script:B = Join-Path $script:Root 'b'
    New-Item -ItemType Directory -Path $script:A, $script:B -Force | Out-Null
    # A state that counts as running: this test process, with its real start time.
    $script:Self = Get-Process -Id $PID
    function script:Set-RunningState {
        param([string]$Project, [string]$Service, [int]$Port = 0)
        Write-ServiceState $Project $Service ([pscustomobject]@{
                project = $Project; service = $Service; pid = $PID; port = $Port; cwd = $script:A
                startedAt = $script:Self.StartTime.ToString('o'); log = ''
            })
    }
    # A port nothing listens on.
    function script:Get-UnusedPort {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start(); $port = $listener.LocalEndpoint.Port; $listener.Stop()
        return $port
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
    Remove-Item Env:LOCAL_OFFLOAD_SERVICES_ROOT -ErrorAction SilentlyContinue
}

Describe 'services' {
    BeforeEach {
    $env:LOCAL_OFFLOAD_SERVICES_ROOT = Join-Path $TestDrive ("services-" + [guid]::NewGuid().ToString('N'))
    }

    Describe 'service definitions' {
        It 'gives every project an implicit dev service on its devServerPort' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a' },
                    @{ name = 'b'; workingPath = $script:B; reasoningPath = '/b'; devServerPort = 5174 }
                ))
            $a = @(Get-ProjectServices $config $config.projects[0])
            $a.Count | Should -Be 1
            $a[0].name | Should -Be 'dev'
            $a[0].port | Should -Be 5173
            $a[0].command | Should -Be 'npm run dev -- --port 5173 --host 127.0.0.1 --strictPort'
            $a[0].cwd | Should -Be $script:A
            (Get-ProjectServices $config $config.projects[1])[0].port | Should -Be 5174
        }

        It 'takes the implicit dev command from tasks.dev-start' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; devServerPort = 6000; tasks = @{ 'dev-start' = @{ command = 'vite --port {{devServerPort}}'; cwd = 'ignored' } } }
                ))
            $dev = Get-ServiceDefinition $config $config.projects[0] 'dev'
            $dev.command | Should -Be 'vite --port 6000'
            $dev.port | Should -Be 6000
        }

        It 'reads top-level and project services; the project overrides; placeholders expand' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; devServerPort = 5180
                        services = @{
                            api   = @{ command = 'node api.js --port {{port}} --root {{workingProjectPath}}'; port = 8080; cwd = 'server'; waitSec = 40 }
                            watch = 'tsc -w'
                        }
                    }
                ) -Extra @{ services = @{ api = 'global-api'; docs = @{ command = 'docs {{port}}'; port = 9000 } } })
            $services = @(Get-ProjectServices $config $config.projects[0])
            $services[0].name | Should -Be 'dev'
            ($services | ForEach-Object name | Sort-Object) -join ',' | Should -Be 'api,dev,docs,watch'
            $api = $services | Where-Object name -EQ 'api'
            $api.command | Should -Be "node api.js --port 8080 --root $($script:A)"
            $api.port | Should -Be 8080
            $api.cwd | Should -Be (Join-Path $script:A 'server')
            $api.waitSec | Should -Be 40
            ($services | Where-Object name -EQ 'watch').port | Should -Be 0
            ($services | Where-Object name -EQ 'docs').command | Should -Be 'docs 9000'
        }

        It 'gives an explicit dev without a port the devServerPort' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; devServerPort = 5190; services = @{ dev = 'pnpm dev --port {{port}}' } }
                ))
            $services = @(Get-ProjectServices $config $config.projects[0])
            $services.Count | Should -Be 1
            $services[0].command | Should -Be 'pnpm dev --port 5190'
        }

        It 'marks unusable definitions' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; services = @{ 'bad name' = 'x'; noport = @{ command = 'x'; port = 70000 }; empty = @{ port = 1 } } }
                ))
            $services = @(Get-ProjectServices $config $config.projects[0])
            ($services | Where-Object name -EQ 'bad name').error | Should -Not -BeNullOrEmpty
            ($services | Where-Object name -EQ 'noport').error | Should -Match '端口'
            ($services | Where-Object name -EQ 'empty').error | Should -Match 'command'
        }

        It 'reads maxServices, default 0' {
            (Read-LocalOffloadConfig -Path (New-TestConfig)).maxServices | Should -Be 0
            (Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ maxServices = 2 })).maxServices | Should -Be 2
        }
    }

    Describe 'Find-ServiceByPort' {
        BeforeAll {
            $script:Cfg = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a' },
                    @{ name = 'b'; workingPath = $script:B; reasoningPath = '/b'; services = @{ api = @{ command = 'x'; port = 8081 } } }
                ))
        }

        It 'prefers the caller''s project' {
            (Find-ServiceByPort $script:Cfg 5173 $script:Cfg.projects[1]).project | Should -Be 'b'
        }

        It 'takes the only match in any project' {
            $found = Find-ServiceByPort $script:Cfg 8081 $script:Cfg.projects[0]
            "$($found.project)/$($found.name)" | Should -Be 'b/api'
        }

        It 'returns nothing for an ambiguous port unless one of them runs' {
            Find-ServiceByPort $script:Cfg 5173 $null | Should -BeNullOrEmpty
            Set-RunningState 'b' 'dev' 5173
            (Find-ServiceByPort $script:Cfg 5173 $null).project | Should -Be 'b'
        }

        It 'picks the running one, else dev, when the caller''s project has several on that port' {
            $cfg = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'c'; workingPath = $script:A; reasoningPath = '/c'; devServerPort = 8090
                        services = @{ zeta = @{ command = 'x'; port = 8090 }; alpha = @{ command = 'x'; port = 8090 } } }))
            (Find-ServiceByPort $cfg 8090 $cfg.projects[0]).name | Should -Be 'dev'
            Set-RunningState 'c' 'zeta' 8090
            (Find-ServiceByPort $cfg 8090 $cfg.projects[0]).name | Should -Be 'zeta'
        }

        It 'returns nothing for an unknown port' {
            Find-ServiceByPort $script:Cfg 1 $script:Cfg.projects[0] | Should -BeNullOrEmpty
        }
    }

    Describe 'service state' {
        It 'moves the old vite.json to the dev service of its project' {
            New-Item -ItemType Directory -Path $env:LOCAL_OFFLOAD_SERVICES_ROOT -Force | Out-Null
            @{ project = 'a'; pid = 1; port = 5173; cwd = $script:A; startedAt = '2020-01-01T00:00:00Z'; log = 'C:\x\vite.log' } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $env:LOCAL_OFFLOAD_SERVICES_ROOT 'vite.json')
            Move-LegacyDevState $null
            Test-Path -LiteralPath (Join-Path $env:LOCAL_OFFLOAD_SERVICES_ROOT 'vite.json') | Should -BeFalse
            $state = Read-ServiceState (Get-ServiceStatePath 'a' 'dev')
            $state.service | Should -Be 'dev'
            $state.port | Should -Be 5173
            $state.log | Should -Be 'C:\x\vite.log'
        }

        It 'drops state files whose process is gone' {
            Write-ServiceState 'a' 'gone' ([pscustomobject]@{ pid = 999999; port = 0; startedAt = '2020-01-01T00:00:00Z' })
            Set-RunningState 'a' 'live'
            $items = @(Get-ServiceInstances)
            ($items | ForEach-Object name) -join ',' | Should -Be 'live'
            Test-Path -LiteralPath (Get-ServiceStatePath 'a' 'gone') | Should -BeFalse
        }

        It 'lists services with their state, the cap and port conflicts' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; services = @{ watch = 'tsc -w' } },
                    @{ name = 'b'; workingPath = $script:B; reasoningPath = '/b' }
                ) -Extra @{ maxServices = 3 })
            Set-RunningState 'a' 'watch'
            Set-RunningState 'b' 'old'
            $lines = @(Show-ServiceList $config 6>&1 | ForEach-Object { "$_" })
            $lines | Should -Contain "SERVICE=a/dev`t5173`tstopped`t-"
            $lines | Should -Contain "SERVICE=a/watch`t-`trunning`t$PID"
            $lines | Should -Contain "SERVICE=b/dev`t5173`tstopped`t-"
            $lines | Should -Contain "SERVICE=b/old`t-`trunning`t$PID"
            $lines | Should -Contain 'MAX_SERVICES=3'
            $lines | Should -Contain 'RUNNING=2'
            $lines | Should -Contain "PORT_CONFLICT=5173`ta/dev,b/dev"
        }
    }

    Describe 'Invoke-ServiceStart without starting anything' {
        It 'returns 0 when the service already runs' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; services = @{ watch = 'tsc -w' } }))
            Set-RunningState 'a' 'watch'
            $definition = Get-ServiceDefinition $config $config.projects[0] 'watch'
            $output = @(Invoke-ServiceStart -Config $config -Definition $definition 6>&1)
            $output[-1] | Should -Be 0
            ($output -join "`n") | Should -Match '已在运行'
        }

        It 'refuses with SERVICES_FULL and exit 3 at maxServices' {
            $port = Get-UnusedPort
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; devServerPort = $port }) -Extra @{ maxServices = 2 })
            Set-RunningState 'a' 'one'
            Set-RunningState 'b' 'two'
            $output = @(Invoke-ServiceStart -Config $config -Definition (Get-ServiceDefinition $config $config.projects[0] 'dev') 6>&1 | ForEach-Object { if ($_ -is [int]) { $_ } else { "$_" } })
            $output[-1] | Should -Be 3
            $output | Should -Contain 'SERVICES_FULL=2'
            $output | Should -Contain 'RUNNING=a/one,b/two'
        }

        It 'leaves a port that something else listens on alone' {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            try {
                $port = $listener.LocalEndpoint.Port
                $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                        @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; devServerPort = $port }))
                $output = @(Invoke-ServiceStart -Config $config -Definition (Get-ServiceDefinition $config $config.projects[0] 'dev') 6>&1)
                $output[-1] | Should -Be 0
                ($output -join "`n") | Should -Match '不是 local-offload 启动的服务'
                Test-Path -LiteralPath (Get-ServiceStatePath 'a' 'dev') | Should -BeFalse
            } finally { $listener.Stop() }
        }
    }

    Describe 'Get-FreeDevPort' {
        It 'skips ports other projects and services use, and the CDP port' {
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(
                    @{ name = 'a'; workingPath = $script:A; reasoningPath = '/a'; services = @{ api = @{ command = 'x'; port = 5175 } } },
                    @{ name = 'b'; workingPath = $script:B; reasoningPath = '/b'; devServerPort = 5174 }
                ) -Extra @{ cdpPort = 5176 })
            Get-FreeDevPort $config | Should -Be 5177
        }

        It 'gives the first project the top-level port' {
            Get-FreeDevPort (Read-LocalOffloadConfig -Path (New-TestConfig -Extra @{ devServerPort = 5300 })) | Should -Be 5300
        }
    }

    Describe 'run-task.ps1 svc-*' {
        BeforeAll {
            $script:RunConfig = New-TestConfig -Projects @(
                @{ name = 'a'; workingPath = $script:A; reasoningPath = '/srv/a' },
                @{ name = 'b'; workingPath = $script:B; reasoningPath = '/srv/b'; services = @{ api = @{ command = 'x'; port = 8082 } } })
        }

        It 'svc-list needs no project' {
            $result = Invoke-RunTask -Task svc-list -ConfigPath $script:RunConfig -ReasoningPathB64 (ConvertTo-Base64Url '/elsewhere')
            $result.ExitCode | Should -Be 0
            $result.Output | Should -Match 'SERVICE=b/api'
            $result.Kv['RUNNING'] | Should -Be '0'
        }

        It 'svc-start -Port with no service on that port prints NO_SERVICE and exits 5' {
            $result = Invoke-RunTask -Task svc-start -Port 1 -ConfigPath $script:RunConfig -ReasoningPathB64 (ConvertTo-Base64Url '/elsewhere')
            $result.ExitCode | Should -Be 5
            $result.Kv['NO_SERVICE'] | Should -Be '1'
        }

        It 'svc-list in a project lists only that project''s services' {
            $result = Invoke-RunTask -Task svc-list -ConfigPath $script:RunConfig -ReasoningPathB64 (ConvertTo-Base64Url '/srv/a')
            $result.ExitCode | Should -Be 0
            $result.Output | Should -Match 'SERVICE=a/dev'
            $result.Output | Should -Not -Match 'SERVICE=b/'
            (Invoke-RunTask -Task svc-list -All -ConfigPath $script:RunConfig -ReasoningPathB64 (ConvertTo-Base64Url '/srv/a')).Output | Should -Match 'SERVICE=b/api'
        }

        It 'gives the second project''s dev service a port of its own' {
            $result = Invoke-RunTask -Task projects -ConfigPath $script:RunConfig
            $lines = $result.Output -split "`n" | Where-Object { $_ -like 'PROJECT=*' }
            ($lines[0] -split "`t")[3] | Should -Be '5173'
            ($lines[1] -split "`t")[3] | Should -Not -Be '5173'
            ($lines[1] -split "`t")[4] | Should -Match '^dev:\d+,api:8082$'
            ($lines[1] -split "`t")[5] | Should -Be '-'
        }

        It 'svc-start with an unknown service exits 1 and names the defined ones' {
            $result = Invoke-RunTask -Task svc-start -Service nope -ConfigPath $script:RunConfig -ReasoningPathB64 (ConvertTo-Base64Url '/srv/b')
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match 'dev, api'
        }
    }

    Describe 'project-add and project-remove' {
        It 'gives each new project a free dev server port' {
            $config = New-TestConfig -Extra @{ devServerPort = 47310 }
            $first = Invoke-RunTask -Task project-add -Project one -WorkingPathB64 (ConvertTo-Base64Url $script:A) -ReasoningPathB64 (ConvertTo-Base64Url '/srv/one') -ConfigPath $config
            $first.ExitCode | Should -Be 0
            $first.Kv['DEV_SERVER_PORT'] | Should -Be '47310'
            $second = Invoke-RunTask -Task project-add -Project two -WorkingPathB64 (ConvertTo-Base64Url $script:B) -ReasoningPathB64 (ConvertTo-Base64Url '/srv/two') -ConfigPath $config
            $second.Kv['DEV_SERVER_PORT'] | Should -Be '47311'
            $raw = Get-Content -LiteralPath $config -Raw | ConvertFrom-Json
            $raw.projects[0].PSObject.Properties['devServerPort'] | Should -BeNullOrEmpty
            $raw.projects[1].devServerPort | Should -Be 47311
        }

        It 'stops the project''s services on removal (project-remove calls Stop-ProjectServices)' {
            # In-process: project-remove itself would also start a Mutagen daemon for the test profile.
            $config = Read-LocalOffloadConfig -Path (New-TestConfig -Projects @(@{ name = 'two'; workingPath = $script:B; reasoningPath = '/srv/two' }))
            # A recorded process that is gone (a live one would be this test run).
            Write-ServiceState 'two' 'ghost' ([pscustomobject]@{ pid = 999999; port = 0; startedAt = '2020-01-01T00:00:00Z' })
            $output = @(Stop-ProjectServices -Config $config -ProjectEntry $config.projects[0] 6>&1)
            $output[-1] | Should -Be 0
            ($output -join "`n") | Should -Match 'two/ghost'
            Test-Path -LiteralPath (Get-ServiceStatePath 'two' 'ghost') | Should -BeFalse
            (Get-Content -LiteralPath (Join-Path $script:WorkingDir 'run-task.ps1') -Raw) | Should -Match 'Stop-ProjectServices -Config \$config -ProjectEntry \$entry'
        }
    }

    Describe 'services run side by side' -Tag 'Windows' {
        It 'starts two projects'' services at once, replaces one on the same port, stops them all' {
            $p1 = Get-UnusedPort
            $p2 = Get-UnusedPort
            while ($p2 -eq $p1) { $p2 = Get-UnusedPort }
            $p3 = Get-UnusedPort
            while ($p3 -in $p1, $p2) { $p3 = Get-UnusedPort }
            $listen = '$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, {{port}}); $l.Start(); Start-Sleep 300'
            $config = New-TestConfig -Projects @(
                @{ name = 'lo-svc-test-a'; workingPath = $script:A; reasoningPath = '/srv/a'; services = @{ dev = @{ command = $listen; port = $p1 }; idle = 'Start-Sleep 300' } },
                @{ name = 'lo-svc-test-b'; workingPath = $script:B; reasoningPath = '/srv/b'; services = @{ dev = @{ command = $listen; port = $p2 }; same = @{ command = $listen; port = $p2 }; other = @{ command = $listen; port = $p3 } } })
            try {
                (Invoke-RunTask -Task svc-start -ConfigPath $config -Project lo-svc-test-a).ExitCode | Should -Be 0
                (Invoke-RunTask -Task svc-start -Service idle -ConfigPath $config -Project lo-svc-test-a).ExitCode | Should -Be 0
                (Invoke-RunTask -Task svc-start -Port $p2 -ConfigPath $config -ReasoningPathB64 (ConvertTo-Base64Url '/srv/b')).ExitCode | Should -Be 0
                $list = Invoke-RunTask -Task svc-list -ConfigPath $config
                $list.Kv['RUNNING'] | Should -Be '3'
                $list.Output | Should -Match "SERVICE=lo-svc-test-a/dev`t$p1`trunning"
                $list.Output | Should -Match "SERVICE=lo-svc-test-b/dev`t$p2`trunning"
                Test-TcpPort -Port $p1 | Should -BeTrue
                Test-TcpPort -Port $p2 | Should -BeTrue
                # Same port: the running service is stopped first.
                $same = Invoke-RunTask -Task svc-start -Service same -ConfigPath $config -Project lo-svc-test-b
                $same.ExitCode | Should -Be 0
                $same.Output | Should -Match 'lo-svc-test-b/dev'
                $list = Invoke-RunTask -Task svc-list -ConfigPath $config
                $list.Output | Should -Match "SERVICE=lo-svc-test-b/dev`t$p2`tstopped"
                $list.Output | Should -Match "SERVICE=lo-svc-test-b/same`t$p2`trunning"
                (Invoke-RunTask -Task svc-logs -Service same -ConfigPath $config -Project lo-svc-test-b).Output | Should -Match 'svc\+lo-svc-test-b\+same'
                # The cap counts every running service (a/dev, a/idle, b/same).
                $raw = Get-Content -LiteralPath $config -Raw | ConvertFrom-Json
                $raw | Add-Member -NotePropertyName maxServices -NotePropertyValue 3
                Set-Content -LiteralPath $config -Value ($raw | ConvertTo-Json -Depth 10) -Encoding utf8
                $full = Invoke-RunTask -Task svc-start -Service other -ConfigPath $config -Project lo-svc-test-b
                $full.ExitCode | Should -Be 3
                $full.Kv['SERVICES_FULL'] | Should -Be '3'
            } finally {
                (Invoke-RunTask -Task svc-stop -All -ConfigPath $config -Project lo-svc-test-a).ExitCode | Should -Be 0
                (Invoke-RunTask -Task svc-stop -All -ConfigPath $config -Project lo-svc-test-b).ExitCode | Should -Be 0
            }
            (Invoke-RunTask -Task svc-list -ConfigPath $config).Kv['RUNNING'] | Should -Be '0'
            Test-TcpPort -Port $p1 | Should -BeFalse
            Test-TcpPort -Port $p2 | Should -BeFalse
        }

        It 'dev-start and dev-stop work on the dev service' {
            $port = Get-UnusedPort
            $config = New-TestConfig -Projects @(
                @{ name = 'lo-svc-test-c'; workingPath = $script:A; reasoningPath = '/srv/c'; devServerPort = $port
                    tasks = @{ 'dev-start' = '$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, {{devServerPort}}); $l.Start(); Start-Sleep 300' } })
            try {
                (Invoke-RunTask -Task dev-start -ConfigPath $config -Project lo-svc-test-c).ExitCode | Should -Be 0
                Test-TcpPort -Port $port | Should -BeTrue
            } finally {
                (Invoke-RunTask -Task dev-stop -ConfigPath $config -Project lo-svc-test-c).ExitCode | Should -Be 0
            }
            Test-TcpPort -Port $port | Should -BeFalse
        }
    }
}
