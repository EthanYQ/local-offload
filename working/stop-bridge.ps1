#Requires -Version 7.0
<#
.SYNOPSIS
    停止 LocalOffload 桥接：看门狗、SSH 反向隧道、Mutagen 会话，可选调试 Chrome。

.EXAMPLE
    pwsh -NoProfile -File .\working\stop-bridge.ps1
    pwsh -NoProfile -File .\working\stop-bridge.ps1 -StopChrome
    pwsh -NoProfile -File .\working\stop-bridge.ps1 -TerminateMutagen
    pwsh -NoProfile -File .\working\stop-bridge.ps1 -KeepSync   # bridge-restart.ps1: projects keep syncing
#>
[CmdletBinding()]
param(
    [switch]$StopChrome,
    [switch]$TerminateMutagen,
    # Leave the projects' Mutagen sessions running (they do not use the tunnel).
    [switch]$KeepSync,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

# Stops the main tunnel: the one ssh-tunnel.json tracks and any ssh.exe forwarding this
# config's ports to reasoningHost that no state file tracks. Drops ssh-tunnel.json only
# once its process is gone. Returns $true when no tunnel process is left.
function Stop-ReverseTunnel {
    param($Config)

    $state = Read-StateJson -Name 'ssh-tunnel.json'
    $tracked = Get-TrackedProcess -State $state
    $trackedId = if ($tracked) { $tracked.Id } else { 0 }
    $targets = @(@($trackedId | Where-Object { $_ }) + @(Find-UntrackedBridgeProcess -Kind main -Config $Config -TrackedId $trackedId | ForEach-Object Id))
    $alive = @()

    if ($targets.Count -eq 0) {
        Write-Host '没有发现本工具启动的 SSH 反向隧道。'
    } else {
        foreach ($processId in $targets) { Write-Host "停止 SSH 反向隧道进程 PID $processId ..." }
        $alive = @(Stop-ProcessTrees -ProcessIds $targets)
        if ($alive.Count -gt 0) {
            Write-StopFailure -What 'SSH 反向隧道' -ProcessIds $alive
        } else {
            Write-Host 'SSH 反向隧道已停止。'
        }
    }
    if ($trackedId -notin $alive) {
        Remove-StateJson -Name 'ssh-tunnel.json'
        Remove-StateJson -Name 'bridge.json'
    }
    return ($alive.Count -eq 0)
}

# Stops the watchdog, the main tunnel and the extension tunnel. Returns the names of the
# ones with a process left running (empty when everything stopped).
function Stop-BridgeProcesses {
    param($Config)
    $survivors = @()
    $watchdog = Stop-BridgeWatchdog
    if ($watchdog.Stopped) { Write-Host '已停止看门狗。' }
    if ($watchdog.Failed) { $survivors += '看门狗' }
    if (-not (Stop-ReverseTunnel -Config $Config)) { $survivors += 'SSH 反向隧道' }
    if (-not (Stop-ExtensionTunnel -Config $Config)) { $survivors += '扩展隧道' }
    return $survivors
}

function Stop-MutagenSync {
    param($Config, [switch]$Terminate)
    if (-not $Config -or $Config.projects.Count -eq 0) {
        Write-Host '配置里没有项目，跳过 Mutagen。'
        return
    }

    $mutagen = Get-MutagenExecutable
    if (-not $mutagen) {
        Write-Host 'Mutagen 未安装，跳过。'
        return
    }
    foreach ($project in $Config.projects) {
        Stop-ProjectSync -Mutagen $mutagen -Project $project -Terminate:$Terminate
    }
}

function Stop-ProjectSync {
    param($Mutagen, $Project, [switch]$Terminate)
    $mutagen = $Mutagen
    $session = Get-MutagenSessionName -WorkingProjectPath $Project.workingPath

    & $mutagen sync list $session *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Mutagen 会话不存在：$session（项目 $($Project.name)）"
        return
    }

    if ($Terminate) {
        Write-Host "终止 Mutagen 会话：$session（项目 $($Project.name)）"
        & $mutagen sync terminate $session 2>&1 | Out-Host
    } else {
        Write-Host "暂停 Mutagen 会话：$session（项目 $($Project.name)；$(if ($Project.syncOnStart) { '下次启动桥接时恢复' } else { '推理端在该项目里运行 pair.sh --init 时恢复' })）"
        & $mutagen sync pause $session 2>&1 | Out-Host
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Host "警告：Mutagen 操作失败（exit $LASTEXITCODE）。" -ForegroundColor Yellow
    } else {
        Write-Host 'Mutagen 会话已停止活动同步。'
    }
}

function Stop-DebugChrome {
    $scriptPath = Join-Path $PSScriptRoot 'chrome-cdp.ps1'
    $arguments = @('-NoProfile', '-NonInteractive', '-File', $scriptPath, '-Action', 'stop')
    if ($ConfigPath) { $arguments += @('-ConfigPath', $ConfigPath) }
    & (Get-PwshExecutable) @arguments 2>&1 | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Host '警告：停止调试 Chrome 失败。' -ForegroundColor Yellow
    }
}

# Stops the bridge and returns the exit code: 0 stopped, 1 a process survived or an error.
function Invoke-StopBridge {
    try {
        $config = Read-LocalOffloadConfig -Path $ConfigPath -AllowMissing
        if ($config) {
            Write-Host "桥接目标：$($config.reasoningHost)，$($config.projects.Count) 个项目"
        } else {
            Write-Host '未找到 config.local.json，仅按运行状态清理。'
        }

        Write-Host ''
        Write-Host '=== LocalOffload 桥接停止 ===' -ForegroundColor Cyan
        $survivors = @(Stop-BridgeProcesses -Config $config)
        if (-not $KeepSync) { Stop-MutagenSync -Config $config -Terminate:$TerminateMutagen }
        if ($StopChrome) { Stop-DebugChrome }

        Write-Host ''
        if ($survivors.Count) {
            Write-Host "桥接未完全停止：$($survivors -join '、')仍在运行（见上方警告）。" -ForegroundColor Yellow
            return 1
        }
        Write-Host '桥接已停止。' -ForegroundColor Green
        return 0
    } catch {
        Write-Host "错误：$($_.Exception.Message)" -ForegroundColor Red
        return 1
    }
}

# ---------------------------------------------------------------- main
exit (Invoke-StopBridge)
