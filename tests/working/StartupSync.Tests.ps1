# syncProjects: an extension names the projects whose paused sync is resumed for it. The project
# field it replaced, syncOnStart, is only warned about.
BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')

    # A stand-in for mutagen. `sync list <s>` prints <s>.txt (exit 1 without it); `sync resume <s>`
    # is written to calls.log, fails with <s>.fail and hangs with <s>.slow.
    function script:New-FakeMutagen {
        $dir = Join-Path $TestDrive ('mutagen-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        if ($IsWindows) {
            $path = Join-Path $dir 'mutagen.cmd'
            $lines = '@echo off', 'if "%2"=="list" goto list', '>>"%~dp0calls.log" echo %2 %3',
            'if exist "%~dp0%3.slow" ping -n 20 127.0.0.1 >nul', 'if exist "%~dp0%3.fail" (echo cannot connect& exit /b 1)', 'exit /b 0',
            ':list', 'if not exist "%~dp0%3.txt" exit /b 1', 'type "%~dp0%3.txt"', 'exit /b 0'
            [System.IO.File]::WriteAllText($path, ($lines -join "`r`n") + "`r`n")
        } else {
            $path = Join-Path $dir 'mutagen'
            $lines = '#!/bin/sh', 'd=$(dirname "$0")', 'if [ "$2" = list ]; then cat "$d/$3.txt" 2>/dev/null; exit $?; fi',
            'echo "$2 $3" >>"$d/calls.log"', '[ ! -e "$d/$3.slow" ] || sleep 20', '[ ! -e "$d/$3.fail" ] || { echo cannot connect; exit 1; }'
            [System.IO.File]::WriteAllText($path, ($lines -join "`n") + "`n")
            chmod +x $path
        }
        return $path
    }
    function script:Set-FakeSession {
        param([string]$Mutagen, [string]$Project, [string]$Status, [switch]$Fail, [switch]$Slow)
        $base = Join-Path (Split-Path -Parent $Mutagen) (Get-MutagenSessionName -WorkingProjectPath (Join-Path $TestDrive $Project))
        if ($Status) { Set-Content -LiteralPath "$base.txt" -Value "Name: x", "Status: $Status" }
        if ($Fail) { Set-Content -LiteralPath "$base.fail" -Value '' }
        if ($Slow) { Set-Content -LiteralPath "$base.slow" -Value '' }
    }
    function script:Get-Resumed {
        param([string]$Mutagen)
        $log = Join-Path (Split-Path -Parent $Mutagen) 'calls.log'
        if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log).Count } else { 0 }
    }
    # A config with these paired projects (name -> its syncOnStart, $null for none).
    function script:New-SyncConfig {
        param([hashtable]$Projects)
        $list = @(foreach ($name in ($Projects.Keys | Sort-Object)) {
                $entry = @{ name = $name; workingPath = (Join-Path $TestDrive $name); reasoningPath = "/srv/$name" }
                if ($null -ne $Projects[$name]) { $entry.syncOnStart = $Projects[$name] }
                $entry
            })
        return (Read-LocalOffloadConfig -Path (New-TestConfig -Projects $list))
    }
    function script:Add-TestExtension {
        param($Config, [string]$Name, [hashtable]$Manifest)
        $dir = Join-Path $Config.extensionsPath $Name
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'extension.json'), (ConvertTo-Json -InputObject (@{ schema = 1 } + $Manifest) -Depth 5))
    }
    # run-task.ps1's extension tasks, without its main part.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WorkingDir 'run-task.ps1'), [ref]$null, [ref]$null)
    foreach ($name in 'Get-NamedExtension', 'Resume-ProjectsOfExtensions', 'Invoke-ExtReload', 'Invoke-ExtStart') {
        $function = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
        if (-not $function) { throw "$name not found in working/run-task.ps1 (renamed or moved?)" }
        . ([scriptblock]::Create($function.Extent.Text))
    }
    function Get-RequiredConfig { return $script:Config }
}

AfterAll { $env:USERPROFILE = $script:SavedProfile }

Describe 'syncOnStart, the dropped project field' {
    It 'is kept as written when the project list is rewritten, and added to no other project' {
        $config = New-SyncConfig @{ on = $true; off = $false; unset = $null }
        Save-ConfigProjects -Config $config
        $raw = (Get-Content -LiteralPath $config.configPath -Raw | ConvertFrom-Json).projects
        ($raw | Where-Object name -EQ 'on').syncOnStart | Should -BeTrue
        ($raw | Where-Object name -EQ 'off').syncOnStart | Should -BeFalse
        ($raw | Where-Object name -EQ 'off').PSObject.Properties.Name | Should -Contain 'syncOnStart'
        ($raw | Where-Object name -EQ 'unset').PSObject.Properties.Name | Should -Not -Contain 'syncOnStart'
    }

    It 'gives a warning that names the projects and the field to use' {
        $text = Get-LegacySyncWarning -Config (New-SyncConfig @{ on = $true; unset = $null })
        $text | Should -Match '项目 on 的 syncOnStart.*syncProjects'
        $text | Should -Not -Match 'unset'
        Get-LegacySyncWarning -Config (New-SyncConfig @{ unset = $null }) | Should -BeExactly ''
    }

    It 'resumes nothing by itself' {
        $mutagen = New-FakeMutagen
        Set-FakeSession $mutagen on '[Paused]'
        $step = Invoke-ExtensionStartup -Config (New-SyncConfig @{ on = $true }) -ResumeSync -Mutagen $mutagen
        $step.Extensions.Count | Should -Be 0
        Get-Resumed $mutagen | Should -Be 0
    }
}

Describe 'Resume-ExtensionSync' {
    It 'resumes the paused session of a project the extension names, and no other' {
        $mutagen = New-FakeMutagen
        Set-FakeSession $mutagen on '[Paused]'
        Set-FakeSession $mutagen off '[Paused]'
        $result = Resume-ExtensionSync -Config (New-SyncConfig @{ on = $null; off = $null }) -Extension ([pscustomobject]@{ name = 'tool'; syncProjects = @('on') }) -Mutagen $mutagen
        $result.Active | Should -Be 'on'
        $result.Problems | Should -BeNullOrEmpty
        Get-Resumed $mutagen | Should -Be 1
    }

    It 'leaves a running session alone' {
        $mutagen = New-FakeMutagen
        Set-FakeSession $mutagen on 'Watching for changes'
        $result = Resume-ExtensionSync -Config (New-SyncConfig @{ on = $null }) -Extension ([pscustomobject]@{ name = 'tool'; syncProjects = @('on') }) -Mutagen $mutagen
        $result.Active | Should -Be 'on'
        Get-Resumed $mutagen | Should -Be 0
    }

    It 'reports an unpaired project and a missing, a failing and a hanging session, and goes on' {
        $mutagen = New-FakeMutagen
        Set-FakeSession $mutagen b-fails '[Paused]' -Fail
        Set-FakeSession $mutagen c-hangs '[Paused]' -Slow
        Set-FakeSession $mutagen d-good '[Paused]'
        $config = New-SyncConfig @{ 'a-missing' = $null; 'b-fails' = $null; 'c-hangs' = $null; 'd-good' = $null }
        $extension = [pscustomobject]@{ name = 'tool'; syncProjects = @('nobody', 'a-missing', 'b-fails', 'c-hangs', 'd-good') }
        $result = Resume-ExtensionSync -Config $config -Extension $extension -Mutagen $mutagen -TimeoutSec 4
        $result.Active | Should -Be 'd-good'
        $result.Problems.Count | Should -Be 4
        $result.Problems[0] | Should -Match 'nobody 没有配对'
        $result.Problems[1] | Should -Match 'a-missing.*pair\.sh --init'
        $result.Problems[2] | Should -Match 'b-fails.*cannot connect'
        $result.Problems[3] | Should -Match 'c-hangs.*4 秒'
    }

    It 'reports each project when Mutagen does not run' {
        $result = Resume-ExtensionSync -Config (New-SyncConfig @{ on = $null }) -Extension ([pscustomobject]@{ name = 'tool'; syncProjects = @('on') }) -Mutagen ''
        @($result.Active).Count | Should -Be 0
        $result.Problems | Should -Match '项目 on .*Mutagen 没有运行'
    }
}

Describe 'which extensions get their projects resumed' {
    BeforeEach {
        $script:Mutagen = New-FakeMutagen
        $script:Config = New-SyncConfig @{ one = $null; two = $null; three = $null; four = $null }
        foreach ($name in 'one', 'two', 'three', 'four') { Set-FakeSession $script:Mutagen $name '[Paused]' }
        Add-TestExtension $script:Config aaa @{ syncProjects = @('one') }
        Add-TestExtension $script:Config bbb @{ syncProjects = @('two') }
        Add-TestExtension $script:Config disabled @{ enabled = $false; syncProjects = @('three') }
        Add-TestExtension $script:Config invalid @{ name = 'a b'; syncProjects = @('four') }
        Mock Get-MutagenExecutable { $script:Mutagen }
        function script:Get-ResumedNames {
            $log = Join-Path (Split-Path -Parent $script:Mutagen) 'calls.log'
            $lines = if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log) } else { @() }
            @(foreach ($name in 'one', 'two', 'three', 'four') {
                    $session = Get-MutagenSessionName -WorkingProjectPath (Join-Path $TestDrive $name)
                    if (@($lines | Where-Object { $_.Trim() -eq "resume $session" }).Count) { $name }
                })
        }
    }

    It 'the bridge start: every enabled, valid one; an invalid one is a problem of its own' {
        $step = Invoke-ExtensionStartup -Config $script:Config -ResumeSync -Mutagen $script:Mutagen
        Get-ResumedNames | Should -Be @('one', 'two')
        ($step.Extensions | Where-Object name -EQ 'aaa').status | Should -Be '同步 one'
        ($step.Extensions | Where-Object name -EQ 'disabled').status | Should -Be '已停用'
        $bad = $step.Extensions | Where-Object { $_.problems.Count }
        $bad.name | Should -Be 'a b'
        $bad.problems | Should -Match "extension\.json 无效"
    }

    It 'the bridge start without -ResumeSync: none' {
        (Invoke-ExtensionStartup -Config $script:Config -Mutagen $script:Mutagen).Extensions.Count | Should -Be 4
        Get-ResumedNames | Should -BeNullOrEmpty
    }

    It 'ext-reload: every enabled, valid one, also when the tunnel failed' {
        Mock Start-ExtensionTunnel { 1 }
        Invoke-ExtReload | Should -Be 1
        Get-ResumedNames | Should -Be @('one', 'two')
    }

    It 'ext-start: only the one it starts; with nothing else to start, that is all it does' {
        Mock Start-ExtensionTunnel { 0 }
        $Extension = 'bbb'
        Invoke-ExtStart | Should -Be 0
        Get-ResumedNames | Should -Be @('two')
    }

    It 'ext-start: a sync that fails is only a warning' {
        Mock Start-ExtensionTunnel { 0 }
        Set-FakeSession $script:Mutagen two '[Paused]' -Fail
        $Extension = 'bbb'
        $output = @(Invoke-ExtStart 6>&1)
        $output[-1] | Should -Be 0
        ($output | Out-String) | Should -Match '警告：扩展 bbb：项目 two .*cannot connect'
    }
}
