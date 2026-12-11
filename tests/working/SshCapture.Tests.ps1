BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')

    # A stand-in for ssh.exe: a batch file that ignores its arguments.
    function New-FakeSsh {
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Body)
        $path = Join-Path $TestDrive "$Name.cmd"
        [System.IO.File]::WriteAllText($path, "@echo off`r`n$Body`r`n")
        return $path
    }

    function Get-CaptureFiles {
        @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter "lo-ssh-$PID-*" -ErrorAction SilentlyContinue)
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'ConvertTo-WindowsCommandLine' {
    It 'gives each argument back unchanged to a program that parses its command line' {
        $arguments = @('plain', 'two words', 'say "hi"', 'bash -c "$(echo eA== | base64 -d)"', 'C:\dir with space\', 'a\\"b', '', '中文 空格', "mkdir -p -- '/srv/项目 x' && echo __END__")
        $script = Join-Path $TestDrive 'echo-args.ps1'
        [System.IO.File]::WriteAllText($script, '$args | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$_)) }')
        $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-PwshExecutable))
        $psi.Arguments = "-NoProfile -File $(ConvertTo-WindowsCommandLine @($script)) $(ConvertTo-WindowsCommandLine $arguments)"
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $process = [System.Diagnostics.Process]::Start($psi)
        $lines = @($process.StandardOutput.ReadToEnd() -split "`r?`n" | Where-Object { $_ -ne '' })
        $process.WaitForExit()
        $decoded = @($lines | ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) })
        # pwsh drops an empty argument; compare the others.
        $decoded | Should -Be @($arguments | Where-Object { $_ -ne '' })
    }

    It 'quotes an empty argument' {
        ConvertTo-WindowsCommandLine @('a', '', 'b') | Should -BeExactly 'a "" b'
    }
}

Describe 'Invoke-SshCapture' -Tag 'Windows' {
    It 'reads output that arrives after a pause, returns at the sentinel and stops the process' {
        $ssh = New-FakeSsh 'gap' "echo A`r`nping -n 2 127.0.0.1 >nul`r`necho B`r`necho __END__`r`nping -n 30 127.0.0.1 >nul"
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $capture = Invoke-SshCapture -ReasoningHost 'reasoning' -Command 'x' -Sentinel '__END__' -TimeoutSec 20 -SshPath $ssh
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 10
        $capture.Ok | Should -BeTrue
        $capture.TimedOut | Should -BeFalse
        @($capture.Output.Trim() -split "`n" | ForEach-Object { $_.Trim() }) | Should -Be @('A', 'B', '__END__')
        Get-CaptureFiles | Should -BeNullOrEmpty
    }

    It 'times out when the sentinel never comes' {
        $ssh = New-FakeSsh 'silent' "echo A`r`nping -n 30 127.0.0.1 >nul"
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $capture = Invoke-SshCapture -ReasoningHost 'reasoning' -Command 'x' -Sentinel '__END__' -TimeoutSec 2 -SshPath $ssh
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 8
        $capture.Ok | Should -BeFalse
        $capture.TimedOut | Should -BeTrue
        $capture.Output | Should -Match 'A'
        Get-CaptureFiles | Should -BeNullOrEmpty
    }

    It 'without a sentinel returns the exit code, output and error output' {
        $ssh = New-FakeSsh 'exit3' "echo out-line`r`necho err-line 1>&2`r`nexit /b 3"
        $capture = Invoke-SshCapture -ReasoningHost 'reasoning' -Command 'x' -TimeoutSec 10 -SshPath $ssh
        $capture.Ok | Should -BeFalse
        $capture.ExitCode | Should -Be 3
        $capture.Output | Should -Match 'out-line'
        $capture.Error | Should -Match 'err-line'
    }
}
