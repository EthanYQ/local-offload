BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    # A space and Chinese characters in every path: they travel as base64url.
    $script:Root = Join-Path $TestDrive '项目 测试'
    $script:Profile = Join-Path $script:Root '用户 profile'
    New-Item -ItemType Directory -Path $script:Root, $script:Profile -Force | Out-Null

    function New-ProjectFolder {
        param([string]$Name, [switch]$GitDir, [string]$GitFile)
        $path = Join-Path $script:Root "工作 $Name"
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $path 'index.html') -Value '<p>keep</p>'
        if ($GitDir) {
            New-Item -ItemType Directory -Path (Join-Path $path '.git\objects') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $path '.git\HEAD') -Value 'ref: refs/heads/main'
        }
        if ($GitFile) { Set-Content -LiteralPath (Join-Path $path '.git') -Value $GitFile }
        return $path
    }

    $script:Paths = @{
        alpha = New-ProjectFolder alpha
        beta  = New-ProjectFolder beta -GitDir
        gamma = New-ProjectFolder gamma -GitFile 'gitdir: C:/elsewhere/.git/worktrees/gamma'
        delta = New-ProjectFolder delta
        eps   = New-ProjectFolder eps -GitDir
        zeta  = New-ProjectFolder zeta -GitDir
        eta   = New-ProjectFolder eta -GitDir
    }
    $script:Config = New-TestConfig -Projects @(
        foreach ($name in 'alpha', 'beta', 'gamma', 'delta', 'eps', 'zeta', 'eta') {
            @{ name = $name; workingPath = $script:Paths[$name]; reasoningPath = "/srv/项目 $name" }
        }
    )
    $script:NewReasoning = ConvertTo-Base64Url '/srv/项目 new'

    function Invoke-Prepare {
        param([string]$Path)
        Invoke-RunTask -Task project-prepare -ConfigPath $script:Config -WorkingPathB64 (ConvertTo-Base64Url $Path) -ReasoningPathB64 $script:NewReasoning
    }

    function Get-Backups {
        param([string]$Path)
        @(Get-ChildItem -LiteralPath (Split-Path -Parent $Path) -Directory -Force |
                Where-Object { $_.Name -like "$(Split-Path -Leaf $Path).local-offload-bak-*" })
    }

    # Child processes inherit this: git backups land under $TestDrive, never in the real profile.
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = $script:Profile
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'project-prepare' {
    It 'creates a missing folder' {
        $path = Join-Path $script:Root '新 目录\missing app'
        $result = Invoke-Prepare $path
        $result.ExitCode | Should -Be 0
        $result.Kv['PREPARED'] | Should -Be $path
        $result.Kv['MOVED_TO'] | Should -BeExactly ''
        Test-Path -LiteralPath $path -PathType Container | Should -BeTrue
    }

    It 'leaves an empty folder as it is' {
        $path = Join-Path $script:Root '空 文件夹'
        New-Item -ItemType Directory -Path $path | Out-Null
        $result = Invoke-Prepare $path
        $result.ExitCode | Should -Be 0
        $result.Kv['PREPARED'] | Should -Be $path
        $result.Kv['MOVED_TO'] | Should -BeExactly ''
        @(Get-Backups $path).Count | Should -Be 0
    }

    It 'moves a non-empty folder aside, .git included, and leaves an empty one' {
        $path = Join-Path $script:Root '旧 项目'
        New-Item -ItemType Directory -Path (Join-Path $path '.git') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $path 'a.txt') -Value 'user data'
        Set-Content -LiteralPath (Join-Path $path '.git\HEAD') -Value 'ref: refs/heads/main'
        $result = Invoke-Prepare $path
        $result.ExitCode | Should -Be 0
        $result.Kv['PREPARED'] | Should -Be $path
        $backup = $result.Kv['MOVED_TO']
        $backup | Should -Match '\.local-offload-bak-\d{8}-\d{6}$'
        $backup.StartsWith("$path.local-offload-bak-") | Should -BeTrue
        Get-Content -LiteralPath (Join-Path $backup 'a.txt') | Should -Be 'user data'
        Test-Path -LiteralPath (Join-Path $backup '.git\HEAD') | Should -BeTrue
        @(Get-ChildItem -LiteralPath $path -Force).Count | Should -Be 0
    }

    It 'with -CopyFromB64 copies node_modules and dist into a new folder and leaves the source as it is' -Tag 'Windows' {
        $source = Join-Path $script:Root '源 检出'
        foreach ($file in 'index.html', '.git\HEAD', 'node_modules\pkg\index.js', 'dist\app.js',
            'packages\ui\node_modules\dep\x.js', 'packages\ui\src\a.ts', '.git\dist\no.txt') {
            $full = Join-Path $source $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
            Set-Content -LiteralPath $full -Value $file
        }
        $before = @(Get-ChildItem -LiteralPath $source -Recurse -Force -File).Count
        $path = Join-Path $script:Root '源 检出-mirror'
        $result = Invoke-RunTask -Task project-prepare -ConfigPath $script:Config -WorkingPathB64 (ConvertTo-Base64Url $path) -ReasoningPathB64 $script:NewReasoning -CopyFromB64 (ConvertTo-Base64Url $source)
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Kv['PREPARED'] | Should -Be $path
        $result.Kv['MOVED_TO'] | Should -BeExactly ''
        $result.Kv['COPY_WARNING'] | Should -BeExactly ''
        @($result.Kv['COPIED'] -split ';' | Sort-Object) | Should -Be @('dist', 'node_modules', 'packages\ui\node_modules')
        Get-Content -LiteralPath (Join-Path $path 'node_modules\pkg\index.js') | Should -Be 'node_modules\pkg\index.js'
        Get-Content -LiteralPath (Join-Path $path 'packages\ui\node_modules\dep\x.js') | Should -Be 'packages\ui\node_modules\dep\x.js'
        Test-Path -LiteralPath (Join-Path $path 'dist\app.js') | Should -BeTrue
        # Only those folders: sources come from the first sync, .git never.
        Test-Path -LiteralPath (Join-Path $path 'index.html') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $path 'packages\ui\src') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $path '.git') | Should -BeFalse
        @(Get-ChildItem -LiteralPath $source -Recurse -Force -File).Count | Should -Be $before
        @(Get-Backups $source).Count | Should -Be 0
    }

    It 'with -CopyFromB64 points copied junctions into the new folder (a pnpm layout), and keeps outside ones' -Tag 'Windows' {
        $source = Join-Path $script:Root '源 pnpm'
        $store = Join-Path $source 'node_modules\.pnpm\pkg@1.0.0\node_modules\pkg'
        New-Item -ItemType Directory -Path $store -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $store 'index.js'), (New-Object byte[] 300))
        New-Item -ItemType Junction -Path (Join-Path $source 'node_modules\pkg') -Target $store | Out-Null
        $outside = Join-Path $script:Root '外部 global'
        New-Item -ItemType Directory -Path $outside -Force | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $source 'node_modules\linked') -Target $outside | Out-Null
        $path = Join-Path $script:Root '源 pnpm-mirror'
        $result = Invoke-RunTask -Task project-prepare -ConfigPath $script:Config -WorkingPathB64 (ConvertTo-Base64Url $path) -ReasoningPathB64 $script:NewReasoning -CopyFromB64 (ConvertTo-Base64Url $source)
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Kv['COPY_BYTES'] | Should -Be '300'
        $result.Kv['COPY_WARNING'] | Should -BeExactly ''
        $link = Get-Item -LiteralPath (Join-Path $path 'node_modules\pkg') -Force
        $link.LinkType | Should -Be 'Junction'
        @($link.Target)[0] | Should -Be (Join-Path $path 'node_modules\.pnpm\pkg@1.0.0\node_modules\pkg')
        @((Get-Item -LiteralPath (Join-Path $path 'node_modules\linked') -Force).Target)[0] | Should -Be $outside
        # The source's own links are untouched.
        @((Get-Item -LiteralPath (Join-Path $source 'node_modules\pkg') -Force).Target)[0] | Should -Be $store
        Test-Path -LiteralPath (Join-Path $store 'index.js') | Should -BeTrue
    }

    It 'with -CopyFromB64 prints COPY_BYTES, and over -CopyLimitBytes exits 3 creating nothing' -Tag 'Windows' {
        $source = Join-Path $script:Root '源 大'
        foreach ($file in 'node_modules\a.bin', 'dist\b.bin', 'src\c.bin') {
            $full = Join-Path $source $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
            [System.IO.File]::WriteAllBytes($full, (New-Object byte[] 1000))
        }
        $path = Join-Path $script:Root '源 大-mirror'
        $prepareArgs = @('-Task', 'project-prepare', '-ConfigPath', $script:Config, '-WorkingPathB64', (ConvertTo-Base64Url $path),
            '-ReasoningPathB64', $script:NewReasoning, '-CopyFromB64', (ConvertTo-Base64Url $source))
        $result = Invoke-RunTask @prepareArgs -CopyLimitBytes 1999
        $result.ExitCode | Should -Be 3 -Because $result.Output
        $result.Kv['COPY_BYTES'] | Should -Be '2000'
        @($result.Kv['COPY_TOO_LARGE'] -split ';' | Sort-Object) | Should -Be @('dist', 'node_modules')
        Test-Path -LiteralPath $path | Should -BeFalse
        $result = Invoke-RunTask @prepareArgs -CopyLimitBytes 2000
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Kv['COPY_BYTES'] | Should -Be '2000'
        Test-Path -LiteralPath (Join-Path $path 'node_modules\a.bin') | Should -BeTrue
    }

    It 'with -CopyFromB64 refuses a non-empty target, a missing source and overlapping folders, moving nothing' -Tag 'Windows' {
        $source = Join-Path $script:Root '源 二'
        New-Item -ItemType Directory -Path (Join-Path $source 'node_modules') -Force | Out-Null
        $full = Join-Path $script:Root '满 目标'
        New-Item -ItemType Directory -Path $full -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $full 'keep.txt') -Value 'keep'
        $cases = @(
            @{ Target = $full; Source = $source },
            @{ Target = (Join-Path $script:Root '新 目标'); Source = (Join-Path $script:Root '没有 这个') },
            @{ Target = (Join-Path $source 'mirror'); Source = $source }
        )
        foreach ($case in $cases) {
            $result = Invoke-RunTask -Task project-prepare -ConfigPath $script:Config -WorkingPathB64 (ConvertTo-Base64Url $case.Target) -ReasoningPathB64 $script:NewReasoning -CopyFromB64 (ConvertTo-Base64Url $case.Source)
            $result.ExitCode | Should -Be 2 -Because $result.Output
            $result.Kv['REFUSED'] | Should -Not -BeNullOrEmpty
        }
        Get-Content -LiteralPath (Join-Path $full 'keep.txt') | Should -Be 'keep'
        @(Get-Backups $full).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $source 'mirror') | Should -BeFalse
    }

    It 'refuses a path that is a file' {
        $path = Join-Path $script:Root '一个 文件.txt'
        Set-Content -LiteralPath $path -Value 'x'
        $result = Invoke-Prepare $path
        $result.ExitCode | Should -Be 2
        $result.Kv['REFUSED'] | Should -Not -BeNullOrEmpty
        Get-Content -LiteralPath $path | Should -Be 'x'
    }

    It 'refuses the workingPath of a paired project and leaves it untouched' {
        $result = Invoke-Prepare $script:Paths.alpha
        $result.ExitCode | Should -Be 2
        $result.Kv['REFUSED'] | Should -Match 'alpha'
        Test-Path -LiteralPath (Join-Path $script:Paths.alpha 'index.html') | Should -BeTrue
        @(Get-Backups $script:Paths.alpha).Count | Should -Be 0
    }

    It 'refuses a folder that contains a paired project' {
        $result = Invoke-Prepare $script:Root
        $result.ExitCode | Should -Be 2
        $result.Kv['REFUSED'] | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:Paths.alpha 'index.html') | Should -BeTrue
    }

    It 'refuses %USERPROFILE%, %USERPROFILE%\.local-offload, the skill checkout, workingDevRoot and their parents' {
        $devRoot = Join-Path $script:Root '开发 根目录'
        New-Item -ItemType Directory -Path (Join-Path $devRoot 'app') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $devRoot 'app\a.txt') -Value 'x'
        New-Item -ItemType Directory -Path (Join-Path $script:Profile '.local-offload') -Force | Out-Null
        $config = New-TestConfig -Extra @{ workingDevRoot = $devRoot }
        $skill = Split-Path -Parent $script:WorkingDir
        foreach ($path in $script:Profile, (Join-Path $script:Profile '.local-offload'), $skill, $devRoot, "$devRoot\") {
            $result = Invoke-RunTask -Task project-prepare -ConfigPath $config -WorkingPathB64 (ConvertTo-Base64Url $path) -ReasoningPathB64 $script:NewReasoning
            $result.ExitCode | Should -Be 2 -Because $path
            $result.Kv['REFUSED'] | Should -Match '不是项目目录'
        }
        Test-Path -LiteralPath (Join-Path $devRoot 'app\a.txt') | Should -BeTrue
        @(Get-Backups $devRoot).Count | Should -Be 0
        # A project folder inside workingDevRoot is fine.
        $inside = Invoke-RunTask -Task project-prepare -ConfigPath $config -WorkingPathB64 (ConvertTo-Base64Url (Join-Path $devRoot 'app')) -ReasoningPathB64 $script:NewReasoning
        $inside.ExitCode | Should -Be 0 -Because $inside.Output
    }

    It 'refuses a reasoning-side folder that is already paired with another working-side folder' {
        $path = Join-Path $script:Root '另一个 目录'
        New-Item -ItemType Directory -Path $path | Out-Null
        Set-Content -LiteralPath (Join-Path $path 'a.txt') -Value 'x'
        $result = Invoke-RunTask -Task project-prepare -ConfigPath $script:Config -WorkingPathB64 (ConvertTo-Base64Url $path) -ReasoningPathB64 (ConvertTo-Base64Url '/srv/项目 alpha')
        $result.ExitCode | Should -Be 2
        $result.Kv['REFUSED'] | Should -Match 'alpha'
        Test-Path -LiteralPath (Join-Path $path 'a.txt') | Should -BeTrue
    }

    It 'refuses a reasoning-side folder inside a paired project, with or without a trailing slash' {
        $path = Join-Path $script:Root '子 目录'
        foreach ($reasoning in '/srv/项目 alpha/sub', '/srv/项目 alpha/') {
            $result = Invoke-RunTask -Task project-prepare -ConfigPath $script:Config -WorkingPathB64 (ConvertTo-Base64Url $path) -ReasoningPathB64 (ConvertTo-Base64Url $reasoning)
            $result.ExitCode | Should -Be 2
            $result.Kv['REFUSED'] | Should -Match 'alpha'
        }
    }

    It 'exits 1 with ERROR and moves nothing when a file is held open' -Tag 'Windows' {
        $path = Join-Path $script:Root '占用 目录'
        New-Item -ItemType Directory -Path (Join-Path $path 'src') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $path 'a.txt') -Value 'x'
        Set-Content -LiteralPath (Join-Path $path 'src\b.txt') -Value 'y'
        $lock = [System.IO.File]::Open((Join-Path $path 'src\b.txt'), 'Open', 'Read', 'None')
        try {
            $result = Invoke-Prepare $path
        } finally {
            $lock.Close()
        }
        $result.ExitCode | Should -Be 1
        $result.Kv['ERROR'] | Should -Match ([regex]::Escape("close programs using $path"))
        Test-Path -LiteralPath (Join-Path $path 'a.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $path 'src\b.txt') | Should -BeTrue
        @(Get-Backups $path).Count | Should -Be 0
    }

    It 'stops the dev server that dev-start runs in that folder first' -Tag 'Windows' {
        $path = Join-Path $script:Root 'vite 目录'
        New-Item -ItemType Directory -Path $path | Out-Null
        Set-Content -LiteralPath (Join-Path $path 'a.txt') -Value 'x'
        $process = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 60' -WorkingDirectory $path -PassThru
        $stateDir = Join-Path $script:WorkingDir '.state'
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
        $statePath = Join-Path $stateDir 'vite.json'
        $saved = if (Test-Path -LiteralPath $statePath) { Get-Content -LiteralPath $statePath -Raw }
        try {
            @{ project = 'x'; pid = $process.Id; port = 5999; cwd = $path; startedAt = $process.StartTime.ToString('o') } |
                ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8
            $result = Invoke-Prepare $path
            $result.ExitCode | Should -Be 0
            $result.Kv['MOVED_TO'] | Should -Match '\.local-offload-bak-\d{8}-\d{6}$'
            # A killed process can take a moment to show as exited.
            $process.WaitForExit(5000) | Should -BeTrue
            Test-Path -LiteralPath $statePath | Should -BeFalse
        } finally {
            if (-not $process.HasExited) { $process.Kill() }
            if ($saved) { Set-Content -LiteralPath $statePath -Value $saved -NoNewline }
        }
    }
}

Describe 'project-detach-git' {
    It 'moves a .git folder to the git-backups folder in the user profile' -Tag 'Windows' {
        $result = Invoke-RunTask -Task project-detach-git -ConfigPath $script:Config -Project beta
        $result.ExitCode | Should -Be 0
        $moved = $result.Kv['MOVED_TO']
        $backups = [regex]::Escape((Join-Path $script:Profile '.local-offload\git-backups'))
        $moved | Should -Match "^$backups\\beta-\d{8}-\d{6}\\\.git$"
        Get-Content -LiteralPath (Join-Path $moved 'HEAD') | Should -Be 'ref: refs/heads/main'
        Test-Path -LiteralPath (Join-Path $moved 'objects') -PathType Container | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Paths.beta '.git') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Paths.beta 'index.html') | Should -BeTrue
    }

    It 'moves a .git file (a worktree link) too' -Tag 'Windows' {
        $result = Invoke-RunTask -Task project-detach-git -ConfigPath $script:Config -Project gamma
        $result.ExitCode | Should -Be 0
        $moved = $result.Kv['MOVED_TO']
        $moved | Should -Match '\\gamma-\d{8}-\d{6}\\\.git$'
        Get-Content -LiteralPath $moved | Should -Match '^gitdir: '
        Test-Path -LiteralPath (Join-Path $script:Paths.gamma '.git') | Should -BeFalse
    }

    Context 'across volumes (simulated with LOCAL_OFFLOAD_TEST_DETACH)' {
        AfterEach { Remove-Item Env:LOCAL_OFFLOAD_TEST_DETACH -ErrorAction SilentlyContinue }

        It 'copies .git, checks the copy and removes the renamed original' -Tag 'Windows' {
            $env:LOCAL_OFFLOAD_TEST_DETACH = 'cross-volume'
            $result = Invoke-RunTask -Task project-detach-git -ConfigPath $script:Config -Project zeta
            $result.ExitCode | Should -Be 0
            $moved = $result.Kv['MOVED_TO']
            $moved | Should -Match '\\zeta-\d{8}-\d{6}\\\.git$'
            Get-Content -LiteralPath (Join-Path $moved 'HEAD') | Should -Be 'ref: refs/heads/main'
            Test-Path -LiteralPath (Join-Path $script:Paths.zeta '.git') | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:Root -Force | Where-Object Name -like '*zeta.local-offload-git-*').Count | Should -Be 0
        }

        It 'keeps the renamed .git whole and names it when the copy is incomplete' {
            $env:LOCAL_OFFLOAD_TEST_DETACH = 'short-copy'
            $result = Invoke-RunTask -Task project-detach-git -ConfigPath $script:Config -Project eta
            $result.ExitCode | Should -Be 1
            $result.Kv['ERROR'] | Should -Match 'incomplete'
            $staged = @(Get-ChildItem -LiteralPath $script:Root -Force | Where-Object Name -like '*eta.local-offload-git-*')
            $staged.Count | Should -Be 1
            $result.Kv['ERROR'] | Should -Match ([regex]::Escape(".git is whole in $($staged[0].FullName)"))
            Get-Content -LiteralPath (Join-Path $staged[0].FullName 'HEAD') | Should -Be 'ref: refs/heads/main'
            Test-Path -LiteralPath (Join-Path $staged[0].FullName 'objects') | Should -BeTrue
            @(Get-ChildItem -LiteralPath (Join-Path $script:Profile '.local-offload\git-backups') -Force | Where-Object Name -like 'eta-*').Count | Should -Be 0
        }
    }

    It 'prints an empty MOVED_TO when there is no .git' {
        $result = Invoke-RunTask -Task project-detach-git -ConfigPath $script:Config -Project delta
        $result.ExitCode | Should -Be 0
        $result.Kv.ContainsKey('MOVED_TO') | Should -BeTrue
        $result.Kv['MOVED_TO'] | Should -BeExactly ''
    }

    It 'exits 4 for an unknown project' {
        $result = Invoke-RunTask -Task project-detach-git -ConfigPath $script:Config -Project no-such-project
        $result.ExitCode | Should -Be 4
        $result.Kv['UNPAIRED'] | Should -Be 'no-such-project'
    }
}

Describe 'project-lookup PAIRED_HAS_GIT' {
    It 'is 1 for a paired project with .git and 0 after project-detach-git' {
        $reasoning = ConvertTo-Base64Url '/srv/项目 eps'
        $before = Invoke-RunTask -Task project-lookup -ConfigPath $script:Config -ReasoningPathB64 $reasoning
        $before.ExitCode | Should -Be 0
        $before.Kv['PAIRED'] | Should -Be 'eps'
        $before.Kv['PAIRED_HAS_GIT'] | Should -Be '1'
        (Invoke-RunTask -Task project-detach-git -ConfigPath $script:Config -Project eps).ExitCode | Should -Be 0
        $after = Invoke-RunTask -Task project-lookup -ConfigPath $script:Config -ReasoningPathB64 $reasoning
        $after.Kv['PAIRED_HAS_GIT'] | Should -Be '0'
    }

    It 'is 0 when the folder is not paired' {
        $result = Invoke-RunTask -Task project-lookup -ConfigPath $script:Config -ReasoningPathB64 $script:NewReasoning
        $result.ExitCode | Should -Be 0
        $result.Kv['PAIRED'] | Should -BeExactly ''
        $result.Kv['PAIRED_HAS_GIT'] | Should -Be '0'
    }
}

Describe 'built-in task list' {
    It 'names the new project tasks' {
        $result = Invoke-RunTask -Task no-such-task -ConfigPath $script:Config -Project alpha
        $result.Output | Should -Match 'project-prepare'
        $result.Output | Should -Match 'project-detach-git'
    }
}
