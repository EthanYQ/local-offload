# Why schtasks.exe failed: its own error (exit 1) or not running properly (any other code).

BeforeAll {
    . (Join-Path $PSScriptRoot '../../working/common.ps1')
}

Describe 'Get-SchtasksFailureText' {
    It 'keeps the given reason for exit 1' {
        Get-SchtasksFailureText -ExitCode 1 -Reason 'no such task' | Should -Be 'no such task'
    }

    It 'names the exit code and security software for <_>' -ForEach -1, 5, -1073741790 {
        $text = Get-SchtasksFailureText -ExitCode $_ -Reason 'no such task'
        $text | Should -Match "exit $_"
        $text | Should -Match '安全软件'
        $text | Should -Not -Match 'no such task'
    }
}
