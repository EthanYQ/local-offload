#Requires -Version 7.0
<#
.SYNOPSIS
    重启桥接（主隧道、看门狗、扩展隧道），让它运行 self-update 拉下来的新代码。

.DESCRIPTION
    由计划任务 LocalOffload-BridgeRestart 在用户的桌面会话里运行（run-task.ps1 -Task bridge-restart
    触发），不经过 SSH 会话，所以主隧道停掉时它不会跟着结束。步骤：
      1. 等 DelaySec 秒，让触发它的 SSH 调用先返回；
      2. 开一条临时救援隧道：只转发 SSH（推理端 rescueReversePort → 工作端 22），RescueSec 秒后
         自动关闭。推理端在主隧道恢复前经它查看进度、读日志、处理失败。救援隧道建立不了时
         不重启，退出 1；
      3. stop-bridge.ps1 -KeepSync（项目同步不经隧道，保持运行；调试 Chrome 也不停）；
      4. start-bridge.ps1，失败时 5 秒后再试一次。
    进度和结果写入 working/.state/bridge-restart.json（status: running | rescue-failed | done，
    ok、stopExit、startExit），输出追加到 working/.state/bridge-restart.log。

.EXAMPLE
    pwsh -NoProfile -File .\working\bridge-restart.ps1
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [ValidateRange(0, 60)][int]$DelaySec = 3,
    [ValidateRange(60, 3600)][int]$RescueSec = 600,
    [switch]$NoRescue
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

$script:StartedAt = (Get-Date).ToString('o')

function Set-RestartState {
    param([Parameter(Mandatory)][string]$Status, [hashtable]$Extra = @{})
    $value = [ordered]@{ status = $Status; pid = $PID; startedAt = $script:StartedAt; updatedAt = (Get-Date).ToString('o') }
    foreach ($key in $Extra.Keys) { $value[$key] = $Extra[$key] }
    Write-StateJson -Name 'bridge-restart.json' -Value ([pscustomobject]$value) | Out-Null
}

# Whether the reasoning side listens on $Port (a reverse forward of ours has arrived).
function Test-ReasoningListener {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][int]$Port)
    $capture = Invoke-SshCapture -ReasoningHost $Config.reasoningHost -Command "ss -ltn 2>/dev/null | grep -q '127.0.0.1:$Port ' && echo LISTENING=1; echo __LOCAL_OFFLOAD_END__" -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec 20
    return ($capture.Ok -and $capture.Output -match 'LISTENING=1')
}

# The rescue tunnel's remote command: waits $Seconds, less when the reasoning side ends it
# early by creating ~/.cache/local-offload/rescue-end (a session in a namespace of its own
# cannot signal this process) or, before v1.12.5, by killing the sleep named
# local-offload-rescue. bash runs it, as the login shell may not know exec -a. No double
# quotes: it passes through PowerShell and ssh.exe.
function Get-RescueRemoteCommand {
    param([Parameter(Mandatory)][int]$Seconds)
    $script = 'mkdir -p ~/.cache/local-offload && cd ~/.cache/local-offload || exit 1; rm -f rescue-end; ' +
    "(exec -a local-offload-rescue sleep $Seconds) & p=`$!; " +
    'while kill -0 $p 2>/dev/null && [ ! -e rescue-end ]; do sleep 2; done; kill $p 2>/dev/null; rm -f rescue-end'
    return "exec bash -c '$script'"
}

# Starts the rescue tunnel: ssh -R <rescueReversePort>:127.0.0.1:22 that ends by itself after
# $Seconds (Get-RescueRemoteCommand). Detached through WMI, like the watchdog.
# Returns its PID once the reasoning side listens on the port, 0 otherwise.
function Start-RescueTunnel {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][int]$Seconds)
    $port = Get-RescueReversePort -Config $Config
    $previous = Get-TrackedProcess -State (Read-StateJson -Name 'rescue-tunnel.json')
    if ($previous) {
        Write-Host "停止上一次的救援隧道（PID $($previous.Id)）。"
        [void](Stop-ProcessTrees -ProcessIds @($previous.Id))
    }
    Remove-StateJson -Name 'rescue-tunnel.json'
    [void](Clear-ReasoningListeners -Config $Config -Ports @($port))

    $ssh = (Get-Command ssh -ErrorAction Stop).Source
    $quote = { param([string]$Text) "'$($Text.Replace("'", "''"))'" }
    $arguments = @('-n', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30', '-o', 'ServerAliveCountMax=3',
        '-R', "127.0.0.1:${port}:127.0.0.1:22", $Config.reasoningHost, (Get-RescueRemoteCommand -Seconds $Seconds))
    $command = "& $(& $quote $ssh) $(($arguments | ForEach-Object { & $quote $_ }) -join ' ')"
    $logPath = Join-Path (Get-StateDirectory) 'rescue-tunnel.log'
    Write-Host "建立救援隧道：推理端 127.0.0.1:$port → 工作端 22，$Seconds 秒后自动关闭。"
    $processId = Start-DetachedCommand -Name 'rescue-tunnel' -Command $command -WorkingDirectory (Get-LocalOffloadDir) -LogPath $logPath
    if (-not $processId) { return 0 }
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (-not (Get-Process -Id $processId -ErrorAction SilentlyContinue)) { break }
        if (Test-ReasoningListener -Config $Config -Port $port) {
            Write-StateJson -Name 'rescue-tunnel.json' -Value ([pscustomobject]@{
                    pid       = $processId
                    port      = $port
                    startedAt = (Get-Date).ToString('o')
                }) | Out-Null
            Write-Host "救援隧道已建立（PID $processId）。"
            return $processId
        }
    }
    Write-Host '救援隧道没有建立。日志：' -ForegroundColor Red
    Show-LogTail -Path $logPath -Lines 15
    [void](Stop-ProcessTrees -ProcessIds @($processId))
    return 0
}

function Invoke-BridgeScript {
    param([Parameter(Mandatory)][string]$Name, [string[]]$Arguments = @())
    $path = Join-Path (Get-LocalOffloadDir) $Name
    Write-Host ''
    Write-Host "--- $Name $($Arguments -join ' ')" -ForegroundColor Cyan
    & (Get-PwshExecutable) -NoProfile -NonInteractive -File $path @Arguments -ConfigPath $ConfigPath 2>&1 | Out-Host
    return $LASTEXITCODE
}

# ---------------------------------------------------------------- main
$logPath = Join-Path (Get-StateDirectory) 'bridge-restart.log'
$transcript = $false
try {
    try { Start-Transcript -LiteralPath $logPath -Append | Out-Null; $transcript = $true } catch { Write-Verbose $_.Exception.Message }
    Write-Host "===== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') bridge-restart（PID $PID）====="
    $config = Read-LocalOffloadConfig -Path $ConfigPath
    if (-not $ConfigPath) { $ConfigPath = $config.configPath }
    Set-RestartState -Status running
    if ($DelaySec -gt 0) { Start-Sleep -Seconds $DelaySec }

    $rescuePid = 0
    if (-not $NoRescue) {
        $rescuePid = Start-RescueTunnel -Config $config -Seconds $RescueSec
        if (-not $rescuePid) {
            Set-RestartState -Status rescue-failed -Extra @{ ok = $false }
            Write-Host '救援隧道建立不了：不重启桥接（当前桥接保持原样）。' -ForegroundColor Red
            exit 1
        }
    }

    $stopExit = Invoke-BridgeScript -Name 'stop-bridge.ps1' -Arguments @('-KeepSync')
    $startExit = 1
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $startExit = Invoke-BridgeScript -Name 'start-bridge.ps1' -Arguments @('-Headless')
        if ($startExit -in 0, 3) { break }
        if ($attempt -eq 1) {
            Write-Host "start-bridge.ps1 退出 $startExit，5 秒后重试一次。" -ForegroundColor Yellow
            Start-Sleep -Seconds 5
        }
    }
    # Started is not enough: when stop-bridge could not end the old tunnel (an elevated one,
    # say), start-bridge keeps it and exits 0. Only a bridge on this checkout's code counts.
    $codeState = Get-BridgeCodeState -Config $config
    $ok = ($startExit -in 0, 3) -and $codeState -eq 'current'
    Set-RestartState -Status done -Extra @{ ok = $ok; stopExit = $stopExit; startExit = $startExit; code = $codeState; rescuePid = $rescuePid; rescuePort = (Get-RescueReversePort -Config $config) }
    Write-Host ''
    if ($ok) { Write-Host '桥接已重启。' -ForegroundColor Green }
    elseif ($startExit -in 0, 3) { Write-Host "桥接仍在运行旧代码（stop-bridge.ps1 退出 $stopExit，代码状态 $codeState）：旧隧道没能停掉。" -ForegroundColor Red }
    else { Write-Host "桥接重启失败（start-bridge.ps1 退出 $startExit）。" -ForegroundColor Red }
    exit $(if ($ok) { 0 } else { 1 })
} catch {
    Write-Host "错误：$($_.Exception.Message)" -ForegroundColor Red
    try { Set-RestartState -Status done -Extra @{ ok = $false; error = $_.Exception.Message } } catch { Write-Verbose $_.Exception.Message }
    exit 1
} finally {
    if ($transcript) { try { Stop-Transcript | Out-Null } catch { Write-Verbose $_.Exception.Message } }
}
