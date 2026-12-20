BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:WorkingDir = Join-Path $PSScriptRoot '..\..\working'
    $script:SavedProfile = $env:USERPROFILE
    $env:USERPROFILE = Join-Path $TestDrive 'profile'
    . (Join-Path $script:WorkingDir 'common.ps1')
    $script:Secret = 'http://10.9.8.7:3128'
    $script:SavedEnv = @{}
    foreach ($name in 'LOCAL_OFFLOAD_PROXY_FILE', 'LOCAL_OFFLOAD_SSH_CONFIG', 'LOCAL_OFFLOAD_CONNECT', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY') {
        $script:SavedEnv[$name] = [Environment]::GetEnvironmentVariable($name)
    }
}

AfterAll {
    $env:USERPROFILE = $script:SavedProfile
    foreach ($name in $script:SavedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $script:SavedEnv[$name]) }
}

Describe 'network proxy' {
    BeforeEach {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $env:LOCAL_OFFLOAD_PROXY_FILE = Join-Path $dir 'proxy.url'
        $env:LOCAL_OFFLOAD_SSH_CONFIG = Join-Path $dir 'ssh_config'
        $env:LOCAL_OFFLOAD_CONNECT = Join-Path $dir 'connect.exe'
        Set-Content -LiteralPath $env:LOCAL_OFFLOAD_CONNECT -Value '' -NoNewline
        foreach ($name in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY') { Remove-Item "env:$name" -ErrorAction SilentlyContinue }
    }

    Describe 'Test-ProxyUrl' {
        It 'accepts <url>' -ForEach @(
            @{ url = 'http://127.0.0.1:8080' }, @{ url = 'socks5://proxy.lan:1080/' }, @{ url = 'socks5h://h:1' }
        ) {
            Test-ProxyUrl $url | Should -BeTrue
        }
        It 'rejects <url>' -ForEach @(
            @{ url = '' }, @{ url = 'ftp://h:1' }, @{ url = 'http://h' }, @{ url = 'http://u:p@h:8080' },
            @{ url = 'http://[::1]:8080' }, @{ url = 'http://h:70000' }, @{ url = 'h:8080' }
        ) {
            Test-ProxyUrl $url | Should -BeFalse
        }
    }

    Describe 'Get-ProxyState and Set-ProxyEnvironment' {
        It 'is direct without a file and leaves the variables unset' {
            Get-ProxyState | Should -Be 'direct'
            Set-ProxyEnvironment
            $env:HTTPS_PROXY | Should -BeNullOrEmpty
        }

        It 'sets every proxy variable and keeps localhost direct' {
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value $script:Secret
            Get-ProxyState | Should -Be 'set'
            Set-ProxyEnvironment
            $env:HTTP_PROXY | Should -Be $script:Secret
            $env:HTTPS_PROXY | Should -Be $script:Secret
            $env:ALL_PROXY | Should -Be $script:Secret
            $env:NO_PROXY | Should -Be 'localhost,127.0.0.1,::1'
        }

        It 'clears inherited variables for direct' {
            $env:HTTPS_PROXY = 'http://stale:1'
            Set-ProxyEnvironment
            $env:HTTPS_PROXY | Should -BeNullOrEmpty
        }

        It 'throws on an invalid file without its contents' {
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value 'garbage-secret'
            Get-ProxyState | Should -Be 'invalid'
            $message = try { Set-ProxyEnvironment; '' } catch { $_.Exception.Message }
            $message | Should -Not -BeNullOrEmpty
            $message | Should -Not -Match 'garbage-secret'
        }
    }

    Describe 'Test-ProxyReachable and Format-ProxyState' {
        It 'is direct without a file and invalid for a bad one' {
            Test-ProxyReachable | Should -Be 'direct'
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value 'garbage-secret'
            Test-ProxyReachable | Should -Be 'invalid'
        }

        It 'tells a listening port from a closed one' {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $port = $listener.LocalEndpoint.Port
            try {
                Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value "http://127.0.0.1:$port"
                Test-ProxyReachable | Should -Be 'reachable'
            } finally { $listener.Stop() }
            Test-ProxyReachable -TimeoutMs 2000 | Should -Be 'unreachable'
        }

        It 'describes every state without proxy details' -ForEach @(
            @{ state = 'direct' }, @{ state = 'reachable' }, @{ state = 'unreachable' }, @{ state = 'invalid' }, @{ state = 'unknown' }
        ) {
            $text = Format-ProxyState $state
            $text | Should -Not -BeNullOrEmpty
            $text | Should -Not -Match '\d+\.\d+|:\d'
        }
    }

    Describe 'Get-ProxyLauncherLines' {
        It 'is empty for direct' {
            Get-ProxyLauncherLines | Should -BeNullOrEmpty
        }
        It 'reads the file at launch and does not contain the URL' {
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value $script:Secret
            $lines = Get-ProxyLauncherLines
            $lines | Should -Not -Match '10\.9\.8\.7'
            $lines | Should -Match 'proxy\.url'
            { [scriptblock]::Create($lines) } | Should -Not -Throw
        }
    }

    Describe 'Sync-SshProxyBlock' {
        It 'leaves a direct setup without a block alone' {
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Value "Host r`n  HostName 1.2.3.4`n" -NoNewline
            Sync-SshProxyBlock -ReasoningHost 'r' -Quiet | Should -Be 'unchanged'
            @(Get-ChildItem -LiteralPath (Split-Path $env:LOCAL_OFFLOAD_SSH_CONFIG) -Filter '*local-offload-bak*').Count | Should -Be 0
        }

        It 'puts the block first, keeps the rest, backs up, and never writes the URL' {
            $original = "ServerAliveInterval 60`nHost r`n  HostName 1.2.3.4`n"
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Value $original -NoNewline
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value $script:Secret
            Sync-SshProxyBlock -ReasoningHost 'user@r' -Quiet | Should -Be 'added'
            $text = Get-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Raw
            $text | Should -BeLike '# >>> local-offload proxy >>>*'
            $text | Should -Match '(?m)^Host r$'
            $text | Should -Match 'ProxyCommand ".*proxy-connect\.cmd" ".*connect\.exe" %h %p'
            $text | Should -Match '(?m)^Host \*$'
            $text | Should -Not -Match '10\.9\.8\.7'
            $text.EndsWith($original) | Should -BeTrue
            $backup = @(Get-ChildItem -LiteralPath (Split-Path $env:LOCAL_OFFLOAD_SSH_CONFIG) -Filter '*local-offload-bak*')
            $backup.Count | Should -Be 1
            Get-Content -LiteralPath $backup[0].FullName -Raw | Should -Be $original
            Sync-SshProxyBlock -ReasoningHost 'user@r' -Quiet | Should -Be 'unchanged'
        }

        It 'keeps CRLF line endings' {
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Value "Host r`r`n  HostName 1.2.3.4`r`n" -NoNewline
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value $script:Secret
            Sync-SshProxyBlock -ReasoningHost 'r' -Quiet | Should -Be 'added'
            (Get-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Raw) -replace "`r`n", '' | Should -Not -Match "`n"
        }

        It 'updates the block when the host changes and removes it for direct' {
            $original = "Host r`n  HostName 1.2.3.4`n"
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Value $original -NoNewline
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value $script:Secret
            Sync-SshProxyBlock -ReasoningHost 'r' -Quiet | Should -Be 'added'
            Sync-SshProxyBlock -ReasoningHost 'r2' -Quiet | Should -Be 'updated'
            Get-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Raw | Should -Match '(?m)^Host r2$'
            Test-SshProxyBlock | Should -BeTrue
            Remove-Item -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE
            Sync-SshProxyBlock -ReasoningHost 'r2' -Quiet | Should -Be 'removed'
            Get-Content -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG -Raw | Should -Be $original
            Test-SshProxyBlock | Should -BeFalse
        }

        It 'keeps the block for an invalid file, so ssh refuses instead of going direct' {
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value 'garbage'
            Sync-SshProxyBlock -ReasoningHost 'r' -Quiet | Should -Be 'added'
            Test-SshProxyBlock | Should -BeTrue
        }

        It 'creates the file when there is none' {
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value $script:Secret
            Sync-SshProxyBlock -ReasoningHost 'r' -Quiet | Should -Be 'added'
            Test-Path -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG | Should -BeTrue
        }

        It 'reports no-connect and changes nothing without connect.exe' {
            $env:LOCAL_OFFLOAD_CONNECT = Join-Path $TestDrive 'missing\connect.exe'
            Set-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -Value $script:Secret
            Sync-SshProxyBlock -ReasoningHost 'r' -Quiet | Should -Be 'no-connect'
            Test-Path -LiteralPath $env:LOCAL_OFFLOAD_SSH_CONFIG | Should -BeFalse
        }
    }

    Describe 'proxy.ps1' {
        BeforeEach {
            $script:Config = New-TestConfig
        }
        It 'set stores the URL, adds the block and never prints the URL' {
            $out = & pwsh -NoProfile -File (Join-Path $script:WorkingDir 'proxy.ps1') set -Url $script:Secret -ConfigPath $script:Config 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0
            $out | Should -Not -Match '10\.9\.8\.7'
            $out | Should -Match 'PROXY=set'
            (Get-Content -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE -TotalCount 1) | Should -Be $script:Secret
            Test-SshProxyBlock | Should -BeTrue
            $status = & pwsh -NoProfile -File (Join-Path $script:WorkingDir 'proxy.ps1') status -ConfigPath $script:Config 2>&1 | Out-String
            $status | Should -Match 'PROXY=set'
            $status | Should -Match 'SSH_PROXY=on'
        }
        It 'rejects an invalid URL with exit 2' {
            & pwsh -NoProfile -File (Join-Path $script:WorkingDir 'proxy.ps1') set -Url 'http://u:p@h:1' -ConfigPath $script:Config *> $null
            $LASTEXITCODE | Should -Be 2
            Test-Path -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE | Should -BeFalse
        }
        It 'clear returns to direct and removes the block' {
            & pwsh -NoProfile -File (Join-Path $script:WorkingDir 'proxy.ps1') set -Url $script:Secret -ConfigPath $script:Config *> $null
            $out = & pwsh -NoProfile -File (Join-Path $script:WorkingDir 'proxy.ps1') clear -ConfigPath $script:Config 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0
            $out | Should -Match 'PROXY=direct'
            Test-Path -LiteralPath $env:LOCAL_OFFLOAD_PROXY_FILE | Should -BeFalse
            Test-SshProxyBlock | Should -BeFalse
        }
    }
}
