BeforeAll {
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    # Commits in the temporary repositories need an identity; nothing reads the user's.
    $script:SavedGitEnv = @{}
    foreach ($name in 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') {
        $script:SavedGitEnv[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $(if ($name -like '*EMAIL') { 'test@example.invalid' } else { 'test' }))
    }

    function Invoke-Git {
        param([string]$Dir)
        $output = @(& git -C $Dir @args 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed in ${Dir}: $($output -join ' ')" }
        return ($output -join "`n").Trim()
    }

    # A bare origin, a source clone that commits and tags, and an install cloned from origin
    # (on main at the newest commit). Tags: v1.0.0 (lightweight), v1.1.0 (annotated), then
    # one untagged commit on main.
    function New-ReleaseRepos {
        param([switch]$NoTags)
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $repos = @{ Origin = Join-Path $root 'origin.git'; Src = Join-Path $root 'src'; Install = Join-Path $root 'install' }
        & git init -q --bare -b main $repos.Origin
        & git init -q -b main $repos.Src
        New-Item -ItemType Directory -Path (Join-Path $repos.Src 'working') | Out-Null
        Copy-Item -Path (Join-Path $script:WorkingDir '*.ps1') -Destination (Join-Path $repos.Src 'working')
        Set-Content -LiteralPath (Join-Path $repos.Src 'PROTOCOL') -Value '3'
        Invoke-Git $repos.Src add -A | Out-Null
        Invoke-Git $repos.Src commit -q -m 'first' | Out-Null
        if (-not $NoTags) { Invoke-Git $repos.Src tag v1.0.0 | Out-Null }
        Add-ReleaseCommit -Repos $repos -Name 'second'
        if (-not $NoTags) { Invoke-Git $repos.Src tag -a v1.1.0 -m 'v1.1.0' | Out-Null }
        Add-ReleaseCommit -Repos $repos -Name 'untagged'
        Invoke-Git $repos.Src remote add origin $repos.Origin | Out-Null
        Invoke-Git $repos.Src push -q origin main --tags | Out-Null
        & git clone -q $repos.Origin $repos.Install 2>&1 | Out-Null
        return $repos
    }

    function Add-ReleaseCommit {
        param($Repos, [string]$Name)
        Set-Content -LiteralPath (Join-Path $Repos.Src "$Name.txt") -Value $Name
        Invoke-Git $Repos.Src add -A | Out-Null
        Invoke-Git $Repos.Src commit -q -m $Name | Out-Null
    }

    function Invoke-SelfUpdate {
        param($Repos, [string[]]$Extra = @())
        # No config: self-update must not need one.
        $lines = @(& pwsh -NoProfile -File (Join-Path $Repos.Install 'working\run-task.ps1') -Task self-update @Extra `
                -ConfigPath (Join-Path $Repos.Install 'no-such-config.json') 2>&1 | ForEach-Object { "$_" })
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($lines -join "`n") }
    }

    function Get-Head { param($Repos) Invoke-Git $Repos.Install rev-parse HEAD }
    function Get-Branch { param($Repos) Invoke-Git $Repos.Install rev-parse --abbrev-ref HEAD }
    function Get-Commit { param($Repos, [string]$Ref) Invoke-Git $Repos.Src rev-parse "$Ref^{commit}" }
}

AfterAll {
    foreach ($name in $script:SavedGitEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $script:SavedGitEnv[$name]) }
}

Describe 'self-update' {
    It 'moves the install to the newest v* tag on the branch release, not to newer untagged commits' {
        $repos = New-ReleaseRepos
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 0 -Because $result.Output
        Get-Branch $repos | Should -Be 'release'
        Get-Head $repos | Should -Be (Get-Commit $repos 'v1.1.0')
        Get-Head $repos | Should -Not -Be (Get-Commit $repos 'main')
        $result.Output | Should -Match 'v1\.1\.0'
        $version = @(& pwsh -NoProfile -File (Join-Path $repos.Install 'working\run-task.ps1') -Task __version__)
        $version | Should -Contain 'REV=v1.1.0'
    }

    It 'leaves a later commit on main out until it is tagged, then fast-forwards release to the tag' {
        $repos = New-ReleaseRepos
        (Invoke-SelfUpdate $repos).ExitCode | Should -Be 0
        Add-ReleaseCommit -Repos $repos -Name 'later'
        Invoke-Git $repos.Src push -q origin main | Out-Null
        (Invoke-SelfUpdate $repos).ExitCode | Should -Be 0
        Get-Head $repos | Should -Be (Get-Commit $repos 'v1.1.0')

        Invoke-Git $repos.Src tag -a v1.10.0 -m 'v1.10.0' | Out-Null
        Invoke-Git $repos.Src tag v1.11.0-rc1 | Out-Null
        Invoke-Git $repos.Src push -q origin --tags | Out-Null
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 0 -Because $result.Output
        Get-Branch $repos | Should -Be 'release'
        # Version sort (v1.10.0 is newer than v1.1.0); pre-release tags are not releases.
        Get-Head $repos | Should -Be (Get-Commit $repos 'v1.10.0')
    }

    It 'exits 2 and changes nothing when the checkout has uncommitted changes' {
        $repos = New-ReleaseRepos
        $before = Get-Head $repos
        Add-Content -LiteralPath (Join-Path $repos.Install 'PROTOCOL') -Value 'local edit'
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 2
        $result.Output | Should -Match 'PROTOCOL'
        Get-Branch $repos | Should -Be 'main'
        Get-Head $repos | Should -Be $before
    }

    It 'follows the main tip with -Channel main, also from the branch release' {
        $repos = New-ReleaseRepos
        (Invoke-SelfUpdate $repos).ExitCode | Should -Be 0
        Get-Branch $repos | Should -Be 'release'
        Add-ReleaseCommit -Repos $repos -Name 'later'
        Invoke-Git $repos.Src push -q origin main | Out-Null
        $result = Invoke-SelfUpdate $repos -Extra @('-Channel', 'main')
        $result.ExitCode | Should -Be 0 -Because $result.Output
        Get-Branch $repos | Should -Be 'main'
        Get-Head $repos | Should -Be (Get-Commit $repos 'main')
    }

    It 'switches to a local release that is only behind and fast-forwards it' {
        $repos = New-ReleaseRepos
        (Invoke-SelfUpdate $repos).ExitCode | Should -Be 0
        Invoke-Git $repos.Install switch -q main | Out-Null
        Add-ReleaseCommit -Repos $repos -Name 'later'
        Invoke-Git $repos.Src tag -a v1.2.0 -m 'v1.2.0' | Out-Null
        Invoke-Git $repos.Src push -q origin main --tags | Out-Null
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 0 -Because $result.Output
        Get-Branch $repos | Should -Be 'release'
        Get-Head $repos | Should -Be (Get-Commit $repos 'v1.2.0')
    }

    It 'does not switch to a diverged local release: exit 1, still on main' {
        $repos = New-ReleaseRepos
        Invoke-Git $repos.Install switch -q -c release v1.0.0 | Out-Null
        Set-Content -LiteralPath (Join-Path $repos.Install 'local.txt') -Value 'local'
        Invoke-Git $repos.Install add -A | Out-Null
        Invoke-Git $repos.Install commit -q -m 'local' | Out-Null
        Invoke-Git $repos.Install switch -q main | Out-Null
        $before = Get-Head $repos
        $diverged = Invoke-Git $repos.Install rev-parse release
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'release 与 v1\.1\.0 已分叉'
        Get-Branch $repos | Should -Be 'main'
        Get-Head $repos | Should -Be $before
        Invoke-Git $repos.Install rev-parse release | Should -Be $diverged
    }

    It 'on release with local commits past the tag: exit 0 with a note, not a release claim' {
        $repos = New-ReleaseRepos
        (Invoke-SelfUpdate $repos).ExitCode | Should -Be 0
        Set-Content -LiteralPath (Join-Path $repos.Install 'local.txt') -Value 'local'
        Invoke-Git $repos.Install add -A | Out-Null
        Invoke-Git $repos.Install commit -q -m 'local' | Out-Null
        $before = Get-Head $repos
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Not -Match '发布版本：v1\.1\.0'
        $result.Output | Should -Match '1 个超出 v1\.1\.0 的本地提交'
        Get-Head $repos | Should -Be $before
    }

    It 'refuses a checkout on another branch' {
        $repos = New-ReleaseRepos
        Invoke-Git $repos.Install switch -q -c topic | Out-Null
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match '分支 topic'
        Get-Branch $repos | Should -Be 'topic'
    }

    It 'refuses a detached HEAD when there is no release tag yet' {
        $repos = New-ReleaseRepos -NoTags
        Invoke-Git $repos.Install switch -q --detach HEAD~1 | Out-Null
        $before = Get-Head $repos
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match '游离 HEAD.*-Channel main'
        Get-Head $repos | Should -Be $before
    }

    It 'fast-forwards the current branch and says so when the remote has no v* tag yet' {
        $repos = New-ReleaseRepos -NoTags
        Invoke-Git $repos.Install reset -q --hard HEAD~1 | Out-Null
        $result = Invoke-SelfUpdate $repos
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match '没有发布标签'
        Get-Branch $repos | Should -Be 'main'
        Get-Head $repos | Should -Be (Get-Commit $repos 'main')
    }
}
