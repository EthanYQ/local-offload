#Requires -Version 7.0
<#
.SYNOPSIS
    在本窗口打开推理端的 agent 终端；连接断开后自动重连，回到同一个会话。

.DESCRIPTION
    经 ssh 在推理端运行 reasoning/agent-session.sh：agent 在推理端的 tmux 会话里运行（新会话由
    reasoning/pasta-netns.sh 放入 pasta 网络命名空间，见 reasoning/setup-pasta.sh），终端断开时
    继续工作。本机只显示终端，不运行 agent。

    - 连接断开（ssh 退出 255）时自动重连，间隔 5、10、20、40、60 秒；按 Ctrl+C 停止重连。
    - 关闭窗口不会结束 agent。再次打开时回到最近使用的、没有窗口显示的会话；没有则新建。
    - 结束会话：在 agent 中退出，再在 shell 中 exit。

.PARAMETER Dir
    推理端的目录，默认 config.local.json 的 reasoningDevRoot。

.PARAMETER Command
    新会话在推理端运行的命令。默认由推理端决定：继续该目录最近的对话；它已在别处打开时开始新对话。

.PARAMETER New
    总是新建会话，不接回没有窗口的会话。

.EXAMPLE
    pwsh -NoProfile -File .\working\agent-terminal.ps1
    pwsh -NoProfile -File .\working\agent-terminal.ps1 -New -Command claude
#>
[CmdletBinding()]
param(
    [string]$Dir,
    [string]$Command,
    [switch]$New,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

function ConvertTo-Base64UrlText {
    param([Parameter(Mandatory)][string]$Text)
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-AgentSessionCommand {
    param([Parameter(Mandatory)][string]$Client, [Parameter(Mandatory)][string]$Dir, [string]$Command, [switch]$New)
    $line = "~/.claude/skills/local-offload/reasoning/agent-session.sh --client $Client --dir-b64 $(ConvertTo-Base64UrlText $Dir)"
    if ($Command) { $line += " --command-b64 $(ConvertTo-Base64UrlText $Command)" }
    if ($New) { $line += ' --new' }
    return $line
}

# A connection that broke leaves the terminal in the state the remote program set: full
# screen buffer, mouse reports, bracketed paste, extended keys, hidden cursor. Undo it.
function Get-TerminalResetText {
    $e = [char]27
    return (@('?1000l', '?1002l', '?1003l', '?1006l', '?1004l', '?2004l', '>4;0m', '<u', '?1049l', '?25h', '0m') | ForEach-Object { "$e[$_" }) -join ''
}

# Runs $Connect until it ends with something other than 255 (ssh's code for a lost or failed
# connection); that code is then in $script:ConnectExitCode. $Connect sets $LASTEXITCODE, and
# its output is never captured: ssh needs the console itself. A connection that held for a minute starts the waits over.
function Invoke-WithReconnect {
    param([Parameter(Mandatory)][scriptblock]$Connect, [scriptblock]$Wait = { param($Seconds) Start-Sleep -Seconds $Seconds })
    $failures = 0
    while ($true) {
        $since = Get-Date
        & $Connect
        $script:ConnectExitCode = $LASTEXITCODE
        [Console]::Write((Get-TerminalResetText))
        if ($script:ConnectExitCode -ne 255) { return }
        if (((Get-Date) - $since).TotalSeconds -ge 60) { $failures = 0 }
        $failures++
        $delay = Get-ReconnectDelay -Failures $failures
        Write-Host "与推理端的连接已断开，agent 仍在推理端运行。$delay 秒后重连（Ctrl+C 停止）..." -ForegroundColor Yellow
        & $Wait $delay
    }
}

# ---------------------------------------------------------------- main
try {
    $config = Read-LocalOffloadConfig -Path $ConfigPath
    if (-not $config.reasoningHost) { throw '配置缺少 reasoningHost。' }
    if (-not $Dir) { $Dir = $config.reasoningDevRoot }
    if (-not $Dir) { throw '配置缺少 reasoningDevRoot：用 -Dir 指定推理端目录。' }
    $ssh = (Get-Command ssh -ErrorAction Stop).Source
    # The same id on every reconnect: the reasoning side finds this window's session by it.
    $client = [guid]::NewGuid().ToString('N')
    $remote = Get-AgentSessionCommand -Client $client -Dir $Dir -Command $Command -New:$New
    Invoke-WithReconnect -Connect {
        & $ssh -t -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ConnectTimeout=15 $config.reasoningHost $remote
    }
    $code = $script:ConnectExitCode
    if ($code -eq 127) { Write-Host '推理端的 local-offload 版本较旧，没有 agent-session.sh：请先更新推理端。' -ForegroundColor Red }
    exit $code
} catch {
    Write-Host "错误：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
