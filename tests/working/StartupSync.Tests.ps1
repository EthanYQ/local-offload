# syncOnStart (ETH-138): start-bridge.ps1 resumes the paused sync of the projects that ask for it.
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
    function script:New-SyncConfig {
        param([hashtable]$Projects)
        $list = @(foreach ($name in ($Projects.Keys | Sort-Object)) {
                $entry = @{ name = $name; workingPath = (Join-Path $TestDrive $name); reasoningPath = "/srv/$name" }
                if ($null -ne $Projects[$name]) { $entry.syncOnStart = $Projects[$name] }
                $entry
            })
        return (New-TestConfig -Projects $list)
    }
}

AfterAll { $env:USERPROFILE = $script:SavedProfile }

Describe 'syncOnStart' {
    It 'is off by default, and a rewrite of the project list keeps it' {
        $path = New-SyncConfig @{ on = $true; off = $false; unset = $null }
        $config = Read-LocalOffloadConfig -Path $path
        ($config.projects | Where-Object syncOnStart).name | Should -Be 'on'
        Save-ConfigProjects -Config $config
        $raw = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).projects
        ($raw | Where-Object name -EQ 'on').syncOnStart | Should -BeTrue
        ($raw | Where-Object name -EQ 'unset').PSObject.Properties.Name | Should -Not -Contain 'syncOnStart'
    }

    It 'resumes the paused session of a project that asks for it, and no other' {
        $mutagen = New-FakeMutagen
        Set-FakeSession $mutagen on '[Paused]'
        Set-FakeSession $mutagen off '[Paused]'
        $result = Resume-StartupSync -Config (Read-LocalOffloadConfig -Path (New-SyncConfig @{ on = $true; off = $null })) -Mutagen $mutagen
        $result.Active | Should -Be 'on'
        $result.Warnings | Should -BeNullOrEmpty
        Get-Resumed $mutagen | Should -Be 1
    }

    It 'leaves a running session alone' {
        $mutagen = New-FakeMutagen
        Set-FakeSession $mutagen on 'Watching for changes'
        $result = Resume-StartupSync -Config (Read-LocalOffloadConfig -Path (New-SyncConfig @{ on = $true })) -Mutagen $mutagen
        $result.Active | Should -Be 'on'
        Get-Resumed $mutagen | Should -Be 0
    }

    It 'warns about a missing, a failing and a hanging session, and goes on' {
        $mutagen = New-FakeMutagen
        Set-FakeSession $mutagen b-fails '[Paused]' -Fail
        Set-FakeSession $mutagen c-hangs '[Paused]' -Slow
        Set-FakeSession $mutagen d-good '[Paused]'
        $config = Read-LocalOffloadConfig -Path (New-SyncConfig @{ 'a-missing' = $true; 'b-fails' = $true; 'c-hangs' = $true; 'd-good' = $true })
        $result = Resume-StartupSync -Config $config -Mutagen $mutagen -TimeoutSec 4
        $result.Active | Should -Be 'd-good'
        $result.Warnings.Count | Should -Be 3
        $result.Warnings[0] | Should -Match 'a-missing.*pair\.sh --init'
        $result.Warnings[1] | Should -Match 'b-fails.*cannot connect'
        $result.Warnings[2] | Should -Match 'c-hangs.*4 秒'
    }

    It 'does nothing without such a project' {
        $result = Resume-StartupSync -Config (Read-LocalOffloadConfig -Path (New-SyncConfig @{ off = $null })) -Mutagen (Join-Path $TestDrive 'nowhere')
        @($result.Active).Count | Should -Be 0
        @($result.Warnings).Count | Should -Be 0
    }
}
