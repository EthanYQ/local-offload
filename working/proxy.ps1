#Requires -Version 7.0
<#
.SYNOPSIS
    The network proxy of the working side. Default: direct connections.
.DESCRIPTION
    status   prints PROXY=direct|set|invalid and SSH_PROXY=on|off (never the URL)
    set      stores the URL (scheme://host:port; http, socks5 or socks5h) and puts the
             ProxyCommand block for the reasoning host into ~/.ssh/config. Without -Url the
             URL is read without echo, so it stays out of the transcript of any caller.
    clear    back to direct connections: removes the file and the ssh block
    apply    rewrites the ssh block from the current file (after a manual edit, or when
             reasoningHost changed)
    The file is $env:LOCAL_OFFLOAD_PROXY_FILE, default %USERPROFILE%\.local-offload\proxy.url.
    The proxy details are private: the agent asks the user before reading or changing them.
    A running tunnel and Mutagen keep their connections: restart the bridge to move them.
    Exit codes: 0 done, 1 error, 2 invalid URL.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][ValidateSet('status', 'set', 'clear', 'apply')][string]$Action = 'status',
    [string]$Url,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

function Get-ReasoningHostOrNull {
    try { return (Read-LocalOffloadConfig -Path $ConfigPath).reasoningHost } catch { return $null }
}

function Sync-Block {
    $reasoningHost = Get-ReasoningHostOrNull
    if (-not $reasoningHost) {
        Write-Host '警告：读不到 config.local.json 的 reasoningHost，ssh 配置未改。配置好后运行 working/proxy.ps1 apply。' -ForegroundColor Yellow
        return 1
    }
    $result = Sync-SshProxyBlock -ReasoningHost $reasoningHost
    if ($result -eq 'no-connect') { return 1 }
    if ($result -ne 'unchanged') { Write-Host '隧道和 Mutagen 的现有连接不变：重启 bridge（run-task.ps1 -Task bridge-restart，或 stop-bridge 后 start-bridge）后生效。' }
    return 0
}

try {
    $file = Get-ProxyFilePath
    switch ($Action) {
        'status' {
            Write-Host "PROXY=$(Get-ProxyState)"
            Write-Host "SSH_PROXY=$(if (Test-SshProxyBlock) { 'on' } else { 'off' })"
            exit 0
        }
        'set' {
            if (-not $Url) {
                $Url = Read-Host -Prompt '代理 URL（scheme://host:port；http、socks5 或 socks5h）' -MaskInput
            }
            $Url = $Url -replace '\s', ''
            if (-not (Test-ProxyUrl $Url)) {
                Write-Host '错误：不是合法的代理 URL。格式 scheme://host:port（http、socks5 或 socks5h），不含用户名和密码。' -ForegroundColor Red
                exit 2
            }
            New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
            [System.IO.File]::WriteAllText($file, "$Url`n", [System.Text.UTF8Encoding]::new($false))
            Write-Host "代理已写入 $file。之后的任务、--cmd、self-update 和下载经代理连接。"
            Write-Host 'PROXY=set'
            exit (Sync-Block)
        }
        'clear' {
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
            Write-Host '代理已清除：工作端改回直连。'
            Write-Host 'PROXY=direct'
            exit (Sync-Block)
        }
        'apply' { exit (Sync-Block) }
    }
} catch {
    Write-Host "错误：$($_.Exception.Message)"
    exit 1
}
