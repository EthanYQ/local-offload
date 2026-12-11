BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\working')).Path
    . (Join-Path $script:WorkingDir 'common.ps1')
    $script:LocalOffloadDir = Join-Path $TestDrive 'working'
    New-Item -ItemType Directory -Path $script:LocalOffloadDir -Force | Out-Null
    $script:Profile = Join-Path $TestDrive 'profile'
    New-Item -ItemType Directory -Path $script:Profile -Force | Out-Null
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = $script:Profile
    $script:Config = New-TestConfig
    $script:Unpaired = ConvertTo-Base64Url '/srv/gamma'
    $script:Pwsh = (Get-Process -Id $PID).Path

    function Wait-Gone {
        param([int]$ProcessId, [int]$Seconds = 15)
        $deadline = (Get-Date).AddSeconds($Seconds)
        while ((Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        return -not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
    }

    function Wait-File {
        param([string]$Path, [int]$Seconds = 20)
        $deadline = (Get-Date).AddSeconds($Seconds)
        while (-not ((Test-Path -LiteralPath $Path) -and (Get-Content -LiteralPath $Path -Raw)) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        return (Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue)
    }

    # Starts run-task.ps1 -CommandBase64 with its standard input on a pipe this test holds,
    # as work-task.sh does over SSH. Returns the Process; its StandardInput is the pipe.
    function Start-RunTaskHeld {
        param([string]$Command, [string[]]$Extra = @())
        $psi = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', (Join-Path $script:WorkingDir 'run-task.ps1'),
                '-CommandBase64', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Command)),
                '-ConfigPath', $script:Config, '-ReasoningPathB64', $script:Unpaired, '-NoFlush') + $Extra) {
            $psi.ArgumentList.Add($argument)
        }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($psi)
        $script:Stdout = $process.StandardOutput.ReadToEndAsync()
        $script:Stderr = $process.StandardError.ReadToEndAsync()
        return $process
    }

    # A PowerShell command (for -CommandBase64) that starts a long sleep as a child process
    # and writes the child's PID to $PidFile.
    function New-SleeperCommand {
        param([string]$PidFile)
        $escaped = $PidFile.Replace("'", "''")
        return "`$p = Start-Process -FilePath '$($script:Pwsh)' -ArgumentList '-NoProfile','-Command','Start-Sleep 120' -PassThru -WindowStyle Hidden; Set-Content -LiteralPath '$escaped' -Value `$p.Id; Start-Sleep 120"
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
}

Describe 'Wait-CallerGone' {
    BeforeEach {
        # A named pipe with a 4 KiB buffer (the default 0 blocks every write until it is read).
        # The writer (server) and the reader (client) are separate handles,
        # as sshd's end and run-task's standard input are.
        $name = 'lo-test-' + [guid]::NewGuid().ToString('N')
        $script:Writer = [System.IO.Pipes.NamedPipeServerStream]::new($name, 'Out', 1, 'Byte', 'None', 0, 4096)
        $script:Reader = [System.IO.Pipes.NamedPipeClientStream]::new('.', $name, 'In')
        $script:Reader.Connect(5000)
        $script:Writer.WaitForConnection()
    }
    AfterEach {
        $script:Writer.Dispose(); $script:Reader.Dispose()
    }

    It 'returns gone when the writer closes the pipe, unread data or not' -Tag 'Windows' {
        $script:Writer.Write([byte[]](1, 2, 3), 0, 3)
        $script:Writer.Flush()
        $job = [powershell]::Create().AddScript({ param($w) Start-Sleep -Milliseconds 300; $w.Dispose() }).AddArgument($script:Writer)
        $handle = $job.BeginInvoke()
        Wait-CallerGone -Handle $script:Reader.SafePipeHandle.DangerousGetHandle() -TimeoutSec 10 -PollMilliseconds 100 | Should -Be 'gone'
        $job.EndInvoke($handle)
    }

    It 'returns timeout while the writer keeps the pipe open' -Tag 'Windows' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-CallerGone -Handle $script:Reader.SafePipeHandle.DangerousGetHandle() -TimeoutSec 1 | Should -Be 'timeout'
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
    }

    It 'only waits for the timeout without a handle' {
        Wait-CallerGone -TimeoutSec 1 | Should -Be 'timeout'
    }
}

Describe 'Stop-DescendantProcesses' -Tag 'Windows' {
    It 'stops the children of a process and leaves the process itself running' {
        $pidFile = Join-Path $TestDrive 'desc.pid'
        $parent = Start-Process -FilePath $script:Pwsh -ArgumentList '-NoProfile', '-Command', (New-SleeperCommand -PidFile $pidFile) -PassThru -WindowStyle Hidden
        try {
            $childId = [int](Wait-File $pidFile)
            $childId | Should -BeGreaterThan 0
            @(Stop-DescendantProcesses -ProcessId $parent.Id).Count | Should -Be 0
            Wait-Gone $childId | Should -BeTrue
            Get-Process -Id $parent.Id -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        } finally {
            Stop-ProcessTree -ProcessId $parent.Id | Out-Null
        }
    }
}

Describe 'run-task.ps1 -TimeoutSec and -WatchCaller' {
    It 'stops the command and its children after -TimeoutSec and exits 124' -Tag 'Windows' {
        $pidFile = Join-Path $TestDrive 'timeout.pid'
        $process = Start-RunTaskHeld -Command (New-SleeperCommand -PidFile $pidFile) -Extra @('-TimeoutSec', '3')
        try {
            $childId = [int](Wait-File $pidFile)
            $process.WaitForExit(30000) | Should -BeTrue
            $process.ExitCode | Should -Be 124
            Wait-Gone $childId | Should -BeTrue
            $script:Stdout.Result | Should -Match '--timeout'
            Get-Content -LiteralPath (Join-Path $script:WorkingDir 'run-task.log') -Raw | Should -Match "PID $($process.Id)"
        } finally {
            if (-not $process.HasExited) { Stop-ProcessTree -ProcessId $process.Id | Out-Null }
        }
    }

    It 'stops the command and its children when standard input closes' -Tag 'Windows' {
        $pidFile = Join-Path $TestDrive 'watch.pid'
        $process = Start-RunTaskHeld -Command (New-SleeperCommand -PidFile $pidFile) -Extra @('-WatchCaller')
        try {
            $childId = [int](Wait-File $pidFile)
            $process.HasExited | Should -BeFalse
            $process.StandardInput.Close()
            $process.WaitForExit(30000) | Should -BeTrue
            $process.ExitCode | Should -Be 125
            Wait-Gone $childId | Should -BeTrue
        } finally {
            if (-not $process.HasExited) { Stop-ProcessTree -ProcessId $process.Id | Out-Null }
        }
    }

    It 'gives the command NUL as input and returns its exit code while the input stays open' -Tag 'Windows' {
        $process = Start-RunTaskHeld -Command 'cmd /c "set /p x=& echo read-done"; exit 3' -Extra @('-WatchCaller')
        try {
            $process.WaitForExit(30000) | Should -BeTrue
            $process.ExitCode | Should -Be 3
            $script:Stdout.Result | Should -Match 'read-done'
        } finally {
            if (-not $process.HasExited) { Stop-ProcessTree -ProcessId $process.Id | Out-Null }
        }
    }

    It 'rejects a negative -TimeoutSec' {
        $result = Invoke-RunTask -CommandBase64 ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('1'))) -ConfigPath $script:Config -TimeoutSec -1
        $result.ExitCode | Should -Not -Be 0
    }
}

Describe 'Invoke-WithoutInheritedStdHandles' -Tag 'Windows' {
    It 'keeps a long-lived Start-Process child off the caller''s output pipe' {
        $common = (Join-Path $script:WorkingDir 'common.ps1').Replace("'", "''")
        $log = (Join-Path $TestDrive 'child.log').Replace("'", "''")
        $script = @"
. '$common'
`$p = Invoke-WithoutInheritedStdHandles { Start-Process -FilePath '$($script:Pwsh)' -ArgumentList '-NoProfile','-Command','Start-Sleep 20' -RedirectStandardOutput '$log' -WindowStyle Hidden -PassThru }
Write-Output "CHILD=`$(`$p.Id)"
"@
        $psi = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', $script) { $psi.ArgumentList.Add($argument) }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $outer = [System.Diagnostics.Process]::Start($psi)
        $read = $outer.StandardOutput.ReadToEndAsync()
        $childId = 0
        try {
            # Without the fix the pipe stays open until the child's 20 s sleep ends.
            $read.Wait(12000) | Should -BeTrue
            if ($read.Result -match 'CHILD=(\d+)') { $childId = [int]$Matches[1] }
            $childId | Should -BeGreaterThan 0
            Get-Process -Id $childId -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        } finally {
            if ($childId) { Stop-ProcessTree -ProcessId $childId | Out-Null }
            if (-not $outer.HasExited) { Stop-ProcessTree -ProcessId $outer.Id | Out-Null }
        }
    }
}
