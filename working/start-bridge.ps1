#Requires -Version 7.0
<#
.SYNOPSIS
    启动 LocalOffload 桥接（全局环境，与项目无关）：保活 SSH 反向隧道（22/9222）、扩展隧道、Mutagen 守护进程，以及看门狗（bridge-watchdog.ps1：断线重连、空闲关闭）。

.DESCRIPTION
    不创建任何项目的 Mutagen 会话：那是项目初始化的事，由推理端在项目目录里
    运行 reasoning/pair.sh --init 完成（配对、创建或恢复该项目的会话）。这里只在桌面会话
    启动 Mutagen 守护进程，推理端经 SSH 创建的会话由它建立连接；扩展需要的项目
    （extension.json 的 syncProjects）的已暂停会话在扩展步骤中恢复。

    只有从推理端经隧道连到本机 sshd 之后才算启动成功。退出码：0 就绪；3 就绪，有警告或
    扩展有问题；1 失败（tunnelReconnect 开启时，看门狗继续在后台重连）。

.EXAMPLE
    pwsh -NoProfile -File .\working\start-bridge.ps1

.PARAMETER WithChrome
    另外立即启动调试 Chrome。一般不需要：推理端在第一次浏览器调用前按需启动它。
#>
[CmdletBinding()]
param(
    [switch]$WithChrome,
    [string]$ConfigPath,
    # Do not start the Mutagen daemon or resume any session (with -Reconnect, the sessions
    # extensions need are still resumed).
    [switch]$SkipMutagen,
    [switch]$SkipTunnel,
    # Start the tunnel's ssh.exe with no window of any kind (bridge-restart.ps1 runs this in the
    # desktop session while the user may be typing): a hidden console window can flash a
    # terminal and take the keyboard focus.
    [switch]$Headless,
    # Run by the watchdog after a lost connection: the watchdog and anything else still
    # running keep the code they were started with, so bridge.json keeps its code hash.
    [switch]$Reconnect,
    # How long to wait for another start-bridge.ps1 that is still running.
    [ValidateRange(1, 3600)][int]$LockWaitSec = 120
)

$ErrorActionPreference = 'Stop'
$script:TunnelStarted = $false
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

function New-ConfigFromPrompt {
    param([string]$TargetPath)
    if (-not $TargetPath) { $TargetPath = Join-Path (Get-LocalOffloadDir) 'config.local.json' }
    if ([Console]::IsInputRedirected) {
        throw "缺少 $TargetPath，且当前不是交互式终端。`n请运行：pwsh -NoProfile -File `"$(Join-Path (Get-LocalOffloadDir) 'init-config.ps1')`" -ReasoningHost <host> -WorkingDevRoot <windows dir> -ReasoningDevRoot <linux dir>"
    }

    $examplePath = Join-Path (Get-LocalOffloadDir) 'config.example.json'
    $template = Get-Content -LiteralPath $examplePath -Raw -Encoding utf8 | ConvertFrom-Json

    Write-Host '首次配置：working/config.local.json 不存在，请填写以下信息。'
    $reasoningHost = Read-Host '推理端 SSH 主机（~/.ssh/config 别名或 user@ip）'
    if ([string]::IsNullOrWhiteSpace($reasoningHost)) { throw 'reasoningHost 不能为空。' }

    # The dev folders only: projects are paired later, from the reasoning side (pair.sh).
    $workingDevRoot = Read-Host '工作端开发目录（Windows 绝对路径，各项目的上级目录）'
    if ([string]::IsNullOrWhiteSpace($workingDevRoot)) { throw 'workingDevRoot 不能为空。' }
    $workingDevRoot = [Environment]::ExpandEnvironmentVariables($workingDevRoot)
    if (-not (Test-Path -LiteralPath $workingDevRoot -PathType Container)) { throw "工作端开发目录不存在：$workingDevRoot" }
    $workingDevRoot = (Resolve-Path -LiteralPath $workingDevRoot).Path.TrimEnd('\')

    $reasoningDevRoot = Read-Host '推理端开发目录（Linux 绝对路径，各项目的上级目录）'
    if ([string]::IsNullOrWhiteSpace($reasoningDevRoot)) { throw 'reasoningDevRoot 不能为空。' }

    $template.reasoningHost = $reasoningHost
    $template.workingDevRoot = $workingDevRoot
    $template.reasoningDevRoot = $reasoningDevRoot.TrimEnd('/')
    $template.projects = @()

    $directory = Split-Path -Parent $TargetPath
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $json = $template | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($TargetPath, $json, [System.Text.UTF8Encoding]::new($false))
    Write-Host "已生成配置：$TargetPath"
    Write-Host '如需调整端口、Chrome 路径或任务表，请编辑该文件后重新运行。'
}

# Starts the main tunnel unless it runs, and verifies it from the reasoning side. A running one
# is the one ssh-tunnel.json tracks, or an untracked one with exactly this config's forwards
# (adopted: the state file is written again); other untracked tunnels of this config are
# stopped first. A running tunnel that does not work while ssh and the local sshd do is
# replaced once. Returns Test-ReasoningForward's result plus ProcessId. After a failure the
# state file stays: to the watchdog, a dead process recorded there is a lost tunnel. Each part
# overwrites an old state file rather than removing it first, for the same reason.
function Start-ReverseTunnel {
    param([Parameter(Mandatory)]$Config)

    $ports = @([int]$Config.sshReversePort, [int]$Config.cdpPort)
    $forwards = @(
        "127.0.0.1:$($Config.sshReversePort):127.0.0.1:22",
        "127.0.0.1:$($Config.cdpPort):127.0.0.1:$($Config.cdpPort)"
    )
    $verifyLeft = $script:TunnelVerifySec
    $runningId = 0
    $state = Read-StateJson -Name 'ssh-tunnel.json'
    $tracked = Get-TrackedProcess -State $state
    if ($tracked) {
        if ($state.reasoningHost -ne $Config.reasoningHost) {
            throw "已有指向 $($state.reasoningHost) 的隧道（PID $($tracked.Id)）。请先运行 working/stop-bridge.ps1。"
        }
        $runningId = [int]$tracked.Id
    } else {
        $orphans = @(Find-UntrackedBridgeProcess -Kind main -Config $Config)
        if ($orphans.Count -eq 1 -and (Test-SameForwards $orphans[0].Specs $forwards) -and $orphans[0].CreationDate) {
            $orphan = $orphans[0]
            Write-TunnelState -ProcessId $orphan.Id -StartedAt ([datetime]$orphan.CreationDate) -Config $Config -Command "(adopted) $($orphan.Specs -join ' ') $($orphan.Host)"
            Write-Host "SSH 反向隧道已在运行，但没有状态文件：已接管（PID $($orphan.Id)）。"
            $runningId = [int]$orphan.Id
        } elseif ($orphans.Count) {
            Write-Host "停止未记录在状态文件中的 SSH 隧道（PID $(($orphans | ForEach-Object Id) -join ', ')）..."
            Stop-OldTunnel -ProcessIds @($orphans | ForEach-Object Id)
        }
    }

    if ($runningId) {
        $health = Wait-ReasoningForward -Config $Config -Ports $ports -SshPort $ports[0] -ProcessId $runningId -TimeoutSec $script:RunningTunnelVerifySec
        $verifyLeft -= $script:RunningTunnelVerifySec
        if ($health.Exited) {
            Write-Host "原有隧道的进程（PID $runningId）已结束，重新建立。"
        } elseif ($health.State -eq 'not-forwarded' -and $health.SshdOk) {
            Write-Host "原有隧道（PID $runningId）在运行，但推理端端口 $($health.Ports -join '、') 不通：停止后重建。"
            Stop-OldTunnel -ProcessIds @($runningId)
        } else {
            return ($health | Add-Member -NotePropertyName ProcessId -NotePropertyValue $runningId -PassThru)
        }
    }

    if (-not (Test-TcpPort -Port 22)) {
        Write-Host '警告：本机 127.0.0.1:22 未监听，请确认 OpenSSH Server 已启动。' -ForegroundColor Yellow
    }

    $cleared = Clear-ReasoningListeners -Config $Config -Ports $ports
    # Ports that may be held by someone else: their listener could answer in this tunnel's place.
    $portsFree = $cleared.Ok -and -not $cleared.Busy.Count

    $ssh = (Get-Command ssh -ErrorAction Stop).Source
    $stdoutLog = Join-Path (Get-LocalOffloadDir) 'ssh-tunnel.log'
    $stderrLog = Join-Path (Get-LocalOffloadDir) 'ssh-tunnel.err.log'

    $arguments = @(
        '-N', '-n',
        '-o', 'ExitOnForwardFailure=yes',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ServerAliveCountMax=3',
        '-o', 'ConnectTimeout=15',
        '-R', $forwards[0],
        '-R', $forwards[1],
        $Config.reasoningHost
    )

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        Write-Host '建立 SSH 反向隧道...'
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        # Without the caller's handles: run through `$WORK --cmd`, an inherited output pipe
        # would keep the call open for as long as the tunnel runs.
        $process = Invoke-WithoutInheritedStdHandles {
            if ($Headless) { Start-HeadlessProcess -FilePath $ssh -ArgumentList $arguments -ErrorLog $stderrLog }
            else {
                Start-Process -FilePath $ssh -ArgumentList $arguments `
                    -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
                    -WindowStyle Hidden -PassThru
            }
        }
        # Before anything can fail: an ssh.exe that ends at once must leave its state file too.
        # StartTime is $null, or throws, once the process has ended.
        $startedAt = try { $process.StartTime } catch { $null }
        if (-not $startedAt) { $startedAt = Get-Date }
        Write-TunnelState -ProcessId $process.Id -StartedAt $startedAt -Config $Config -Command ($arguments -join ' ')
        $script:TunnelStarted = $true

        Start-Sleep -Seconds 2
        $left = [Math]::Max(5, $verifyLeft - [int]$clock.Elapsed.TotalSeconds)
        $health = Wait-ReasoningForward -Config $Config -Ports $ports -SshPort $ports[0] -ProcessId $process.Id -TimeoutSec $left
        if ($health.State -eq 'ok' -and -not $portsFree) {
            Start-Sleep -Seconds 8
            if ($process.HasExited) { $health.State = 'not-forwarded'; $health.Ports = $ports; $health.Exited = $true }
        }
        $verifyLeft -= [int]$clock.Elapsed.TotalSeconds
        $health | Add-Member -NotePropertyName ProcessId -NotePropertyValue ([int]$process.Id)
        if (-not $health.Exited) {
            # Up but useless: ended, so that the watchdog sees a lost tunnel and starts it again.
            # With only the local sshd missing, the tunnel itself is fine and stays.
            if ($health.State -in 'unreachable', 'not-forwarded' -and $Config.tunnelReconnect) { [void](Stop-ProcessTrees -ProcessIds @($process.Id)) }
            return $health
        }

        $failedPort = Get-ForwardFailurePort -LogPath $stderrLog
        if ($failedPort -and $attempt -eq 1 -and (Clear-ReasoningListeners -Config $Config -Ports @($failedPort)).Cleared -contains $failedPort) {
            Write-Host "推理端端口 $failedPort 已释放，重试一次。"
            continue
        }
        Write-Host "SSH 隧道的进程已退出（exit $($process.ExitCode)）。错误输出：" -ForegroundColor Red
        Show-LogTail -Path $stderrLog -Lines 30
        if ($failedPort) {
            Write-ForwardFailureHint -Port $failedPort -Config $Config
            $health.State = 'not-forwarded'
            $health.Ports = @($failedPort)
        } elseif ($health.State -eq 'unreachable') {
            $last = (Read-SharedText $stderrLog) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1
            if ($last) { $health.Detail = $last.Trim() }
        }
        return $health
    }
}

function Stop-OldTunnel {
    param([Parameter(Mandatory)][int[]]$ProcessIds)
    $alive = @(Stop-ProcessTrees -ProcessIds $ProcessIds)
    if (-not $alive.Count) { return }
    Write-StopFailure -What '旧的 SSH 反向隧道' -ProcessIds $alive
    throw '旧的 SSH 反向隧道仍占用端口，未启动新的隧道。'
}

# What went wrong with the tunnel, and what to do about it.
function Get-TunnelFailureText {
    param([Parameter(Mandatory)]$Health, [Parameter(Mandatory)]$Config, [string]$WorkingProxy)
    switch ($Health.State) {
        'unreachable' {
            $text = "连不上推理端 $($Config.reasoningHost)：$($Health.Detail)。"
            if ($WorkingProxy -eq 'unreachable') { return "${text}工作端代理无法连通：启动代理程序，或运行 working/proxy.ps1 clear 改回直连。" }
            return "${text}检查本机网络、代理，以及推理端主机是否在线。"
        }
        'no-sshd' { return '推理端的端口已转发到本机，但本机 sshd（127.0.0.1:22）没有应答：启动 OpenSSH Server 服务（管理员 PowerShell：Start-Service sshd）。' }
        default {
            $text = "能连上推理端，但端口 $($Health.Ports -join '、') 没有转发到本机：推理端没有监听该端口，或端口被其他会话占用。详情见 working/ssh-tunnel.err.log。"
            if ($Health.SshdOk -eq $false) { $text += '本机 sshd（127.0.0.1:22）也没有应答。' }
            return $text
        }
    }
}

# The end of a start whose tunnel does not work: the watchdog goes on trying
# (tunnelReconnect), a red bar, the cause, and what happens next.
function Write-TunnelFailure {
    param([Parameter(Mandatory)]$Health, [Parameter(Mandatory)]$Config, [string]$WorkingProxy)
    $retrying = $false
    if ($Config.tunnelReconnect) {
        try { $retrying = [bool](Start-BridgeWatchdog -Config $Config) }
        catch { Write-Host "警告：看门狗未能启动：$($_.Exception.Message)" -ForegroundColor Yellow }
    } elseif (-not (Get-TrackedProcess -State (Read-StateJson -Name 'ssh-tunnel.json'))) {
        Remove-StateJson -Name 'ssh-tunnel.json'
    }
    # A tunnel left running (the local sshd does not answer either) is not lost to the watchdog.
    if ($Health.State -eq 'not-forwarded' -and (Get-TrackedProcess -State (Read-StateJson -Name 'ssh-tunnel.json'))) { $retrying = $false }
    Write-Host ''
    Write-Banner -Text '失败  桥接未连通' -Color Red
    Write-Host "错误：$(Get-TunnelFailureText -Health $Health -Config $Config -WorkingProxy $WorkingProxy)" -ForegroundColor Red
    if (-not $retrying) { Write-Host '不会自动重连：问题解决后重新启动桥接。' }
    elseif ($Health.State -eq 'no-sshd' -and -not $Health.Exited) { Write-Host '隧道保持运行：本机 sshd 启动后即可使用，断线后会自动重连。' }
    else { Write-Host '网络恢复后会自动重连（看门狗在后台重试），不需要再次启动。' }
}

function Write-TunnelState {
    param([int]$ProcessId, [datetime]$StartedAt, $Config, [string]$Command)
    Write-StateJson -Name 'ssh-tunnel.json' -Value ([pscustomobject]@{
            pid           = $ProcessId
            reasoningHost = $Config.reasoningHost
            sshPort       = $Config.sshReversePort
            cdpPort       = $Config.cdpPort
            startedAt     = $StartedAt.ToString('o')
            command       = $Command
        }) | Out-Null
}

# Start bridge-watchdog.ps1 in the background when tunnelReconnect is on or tunnelIdleHours is
# above 0 (or for a dry run with the test override LOCAL_OFFLOAD_IDLE_MINUTES); stop a running
# one when neither holds.
function Start-BridgeWatchdog {
    param([Parameter(Mandatory)]$Config)
    $dryRun = $env:LOCAL_OFFLOAD_WATCHDOG_DRYRUN -eq '1'
    $enabled = $Config.tunnelReconnect -or $Config.tunnelIdleHours -gt 0 -or ($dryRun -and [bool]$env:LOCAL_OFFLOAD_IDLE_MINUTES)
    $running = Get-BridgeWatchdog
    if (-not $enabled) {
        if ((Stop-BridgeWatchdog).Stopped) { Write-Host '断线重连和空闲关闭都已关闭：已停止看门狗。' }
        return $true
    }
    # A watchdog no state file tracks (its settings are unknown) is stopped, never adopted.
    $orphans = @(Find-UntrackedBridgeProcess -Kind watchdog -TrackedId $(if ($running) { $running.Id } else { 0 }) | ForEach-Object Id)
    if ($orphans.Count) {
        Write-Host "停止未记录在状态文件中的看门狗（PID $($orphans -join ', ')）。"
        $alive = @(Stop-ProcessTrees -ProcessIds $orphans)
        if ($alive.Count) { Write-StopFailure -What '看门狗' -ProcessIds $alive }
    }
    if ($running) { return $true }
    $watchdogPath = Join-Path (Get-LocalOffloadDir) 'bridge-watchdog.ps1'
    $command = "& '$($watchdogPath.Replace("'", "''"))' -ConfigPath '$($Config.configPath.Replace("'", "''"))'"
    # The detached process does not inherit this one's environment: pass the test overrides on.
    foreach ($name in 'LOCAL_OFFLOAD_IDLE_MINUTES', 'LOCAL_OFFLOAD_WATCHDOG_DRYRUN') {
        $value = [Environment]::GetEnvironmentVariable($name)
        if ($value) { $command = "`$env:$name = '$($value.Replace("'", "''"))'; $command" }
    }
    $logPath = Join-Path (Get-StateDirectory) 'watchdog.out.log'
    $processId = Start-DetachedCommand -Name 'watchdog' -Command $command -WorkingDirectory (Get-LocalOffloadDir) -LogPath $logPath
    if (-not $processId) {
        Write-Host '警告：看门狗未能启动；隧道断开后不会重连，空闲时也不会关闭。' -ForegroundColor Yellow
        return $false
    }
    Write-StateJson -Name 'watchdog.json' -Value ([pscustomobject]@{
            pid       = $processId
            startedAt = (Get-Date).ToString('o')
        }) | Out-Null
    return $true
}

function Enable-DebugChrome {
    param([Parameter(Mandatory)]$Config)
    $version = Get-CdpVersion -Port $Config.cdpPort
    if ($version) {
        Write-Host "调试 Chrome 已在运行。"
        Write-CdpSummary -Version $version -Port $Config.cdpPort
        return $true
    }

    $taskName = Get-ScheduledTaskName
    & schtasks.exe /query /tn $taskName *> $null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "通过计划任务 $taskName 唤醒调试 Chrome ..."
        & schtasks.exe /run /tn $taskName | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Host "警告：$(Get-SchtasksFailureText -ExitCode $LASTEXITCODE -Reason 'schtasks /run 失败，请确认当前用户已交互式登录。')" -ForegroundColor Yellow
            return $false
        }
    } else {
        $reason = Get-SchtasksFailureText -ExitCode $LASTEXITCODE -Reason "计划任务 $taskName 不存在。"
        Write-Host "警告：${reason}直接在当前会话启动（可能没有完整 GPU 加速）。" -ForegroundColor Yellow
        $scriptPath = Join-Path $PSScriptRoot 'chrome-cdp.ps1'
        $arguments = @('-NoProfile', '-File', $scriptPath, '-Action', 'start', '-ConfigPath', $Config.configPath)
        & (Get-PwshExecutable) @arguments | Out-Host
    }

    $version = Wait-CdpReady -Port $Config.cdpPort -TimeoutSec 30
    if ($version) {
        Write-CdpSummary -Version $version -Port $Config.cdpPort
        return $true
    }
    Write-Host "警告：30 秒内 CDP（127.0.0.1:$($Config.cdpPort)）未就绪，请查看 working/chrome-cdp.log。" -ForegroundColor Yellow
    return $false
}

# Start the Mutagen daemon in this (desktop) session. Project sessions are created or resumed
# over SSH by the project init (pair.sh --init), or resumed by Resume-ExtensionSync; the daemon
# running here makes their connections. Returns $false when it could not start.
function Start-MutagenDaemon {
    $mutagen = Get-MutagenExecutable
    if (-not $mutagen) {
        Write-Host '警告：Mutagen 未安装（setup-host.ps1 -Install），项目同步不可用。' -ForegroundColor Yellow
        return $false
    }
    $output = Invoke-WithoutInheritedStdHandles { & $mutagen daemon start 2>&1 | Out-String }
    if ($LASTEXITCODE -ne 0) {
        Write-Host "警告：Mutagen 守护进程未能启动：$($output.Trim())" -ForegroundColor Yellow
        return $false
    }
    return $true
}

# A colored bar with Text in it: the one line to look for at the end.
function Write-Banner {
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][System.ConsoleColor]$Color)
    $width = 52
    # CJK characters take two columns.
    $columns = 0
    foreach ($char in $Text.ToCharArray()) { $columns += $(if ([int]$char -ge 0x1100) { 2 } else { 1 }) }
    $line = '    ' + $Text + (' ' * [Math]::Max(0, $width - 4 - $columns))
    $blank = ' ' * [Math]::Max($width, $line.Length)
    $foreground = if ($Color -eq [System.ConsoleColor]::Yellow) { [System.ConsoleColor]::Black } else { [System.ConsoleColor]::White }
    Write-Host $blank -BackgroundColor $Color
    Write-Host $line -BackgroundColor $Color -ForegroundColor $foreground
    Write-Host $blank -BackgroundColor $Color
}

# The end of every start whose tunnel works: a green OK bar (yellow with warnings, with
# problems of extensions, or without a tunnel to verify), the state of each part, then the
# warnings. $null marks a part this run did not start or check. Extensions: the records of
# Invoke-ExtensionStartup.
function Write-BridgeSummary {
    param($Config, [int]$TunnelPid, $MutagenUp, [string]$WorkingProxy, $ReasoningProxy, $ChromeReady, [string[]]$Warnings, [object[]]$Extensions)
    Write-Host ''
    if (@($Warnings).Count -or $ChromeReady -eq $false) { Write-Banner -Text '就绪，有警告  见下方说明' -Color Yellow }
    elseif (@($Extensions | Where-Object { $_.problems.Count }).Count) { Write-Banner -Text '桥接已就绪，扩展有问题' -Color Yellow }
    elseif (-not $TunnelPid) { Write-Banner -Text '隧道未启动（-SkipTunnel）' -Color Yellow }
    else { Write-Banner -Text 'OK  桥接已就绪' -Color Green }
    $rows = [ordered]@{ '推理端' = $Config.reasoningHost }
    $rows['隧道'] = if ($TunnelPid) { "运行中，推理端 $($Config.sshReversePort)→22、$($Config.cdpPort)→$($Config.cdpPort)" } else { '未启动（-SkipTunnel）' }
    if ($TunnelPid) {
        $duties = @(
            if ($Config.tunnelReconnect) { '断线自动重连' }
            if ($Config.tunnelIdleHours -gt 0) { "空闲 $($Config.tunnelIdleHours) 小时后停止桥接" }
        )
        $rows['看门狗'] = if (-not $duties.Count) { '关闭' } elseif (Get-BridgeWatchdog) { $duties -join '；' } else { '未运行' }
    }
    $rows['Mutagen'] = if ($null -eq $MutagenUp) { '未启动（-SkipMutagen）' } elseif ($MutagenUp) { '运行中' } else { '未运行' }
    if (@($Extensions).Count) { $rows['扩展'] = @($Extensions | ForEach-Object { "$($_.name)（$($_.status)）" }) -join '；' }
    $reasoning = if ($null -eq $ReasoningProxy) { '未检查' } else { Format-ProxyState $ReasoningProxy }
    $rows['代理'] = "工作端 $(Format-ProxyState $WorkingProxy)；推理端 $reasoning"
    if ($null -ne $ChromeReady) { $rows['调试 Chrome'] = if ($ChromeReady) { '就绪' } else { '未就绪' } }
    foreach ($key in $rows.Keys) {
        $value = [string]$rows[$key]
        $bad = $value -match '无法连通|无效|未运行|未就绪|有问题'
        Write-Host ('  {0}：{1}' -f $key, $value) -ForegroundColor $(if ($bad) { 'Yellow' } else { 'Gray' })
    }
    foreach ($warning in @($Warnings)) { Write-Host "警告：$warning" -ForegroundColor Yellow }
    foreach ($extension in @($Extensions)) {
        foreach ($problem in $extension.problems) { Write-Host "扩展 $($extension.name)：$problem" -ForegroundColor Yellow }
    }
}

# ---------------------------------------------------------------- main
$startLock = $null
try {
    $config = Read-LocalOffloadConfig -Path $ConfigPath -AllowMissing
    $firstRun = -not $config
    if ($firstRun) {
        New-ConfigFromPrompt -TargetPath $ConfigPath
        $config = Read-LocalOffloadConfig -Path $ConfigPath
    }
    if (-not $ConfigPath) { $ConfigPath = $config.configPath }
    Assert-BridgeConfig -Config $config
    # One start at a time, until this process exits.
    $startLock = Enter-BridgeStartLock -TimeoutSec $LockWaitSec
    # A configured proxy carries every connection of this side, the tunnel and Mutagen
    # included (ssh ProxyCommand). An invalid proxy file stops here, before any connection.
    Set-ProxyEnvironment
    if ((Sync-SshProxyBlock -ReasoningHost $config.reasoningHost -Quiet) -eq 'no-connect') {
        throw '已配置代理，但找不到 connect.exe（Git for Windows 自带）：隧道不能经代理连接。安装 Git for Windows，或运行 working/proxy.ps1 clear 改回直连。'
    }

    Write-Host "=== LocalOffload 桥接 · $($config.reasoningHost) ===" -ForegroundColor Cyan
    # Only the state of each side's proxy, never its address.
    $workingProxy = Test-ProxyReachable
    if ($workingProxy -eq 'unreachable') { Write-Host '工作端代理无法连通。' -ForegroundColor Red }

    $warnings = @()
    if ($workingProxy -eq 'unreachable') {
        $warnings += '工作端代理无法连通：隧道、Mutagen 和联网任务都经过它，会连接失败（不会改为直连）。启动代理程序，或运行 working/proxy.ps1 clear 改回直连。'
    }
    $legacySync = Get-LegacySyncWarning -Config $config
    if ($legacySync) { $warnings += $legacySync }
    $mutagenUp = $null
    $reasoningProxy = $null
    $tunnelPid = 0
    if (-not $SkipMutagen) {
        $mutagenUp = Start-MutagenDaemon
        if (-not $mutagenUp) { $warnings += 'Mutagen 守护进程未运行；项目同步不可用。' }
    }
    if (-not $SkipTunnel) {
        $tunnel = Start-ReverseTunnel -Config $config
        $tunnelPid = $tunnel.ProcessId
        # The code this bridge runs, for bridge-restart -IfStale: recorded only with a tunnel
        # started here (an adopted or already running one may run older code).
        if ($script:TunnelStarted) {
            $previous = Read-StateJson -Name 'bridge.json'
            $keepHash = $Reconnect -and $previous -and $previous.PSObject.Properties['codeHash']
            Write-StateJson -Name 'bridge.json' -Value ([pscustomobject]@{
                    pid       = $tunnelPid
                    codeHash  = $(if ($keepHash) { $previous.codeHash } else { Get-BridgeCodeHash })
                    startedAt = (Get-Date).ToString('o')
                }) | Out-Null
        }
        if ($tunnel.State -ne 'ok') {
            Write-TunnelFailure -Health $tunnel -Config $config -WorkingProxy $workingProxy
            exit 1
        }
        $reasoningProxy = Get-ReasoningProxyState -ReasoningHost $config.reasoningHost
        if ($reasoningProxy -eq 'unreachable') {
            $warnings += '推理端代理无法连通：推理端的 git fetch、self-update 和 npm 会失败（不会改为直连）。在推理端启动代理程序，或运行 reasoning/proxy.sh clear 改回直连。'
        } elseif ($reasoningProxy -eq 'invalid') {
            $warnings += '推理端代理文件无效：在推理端运行 reasoning/proxy.sh set 修正，或 reasoning/proxy.sh clear 改回直连。'
        } elseif ($reasoningProxy -eq 'unknown') {
            $warnings += '推理端代理状态未知：推理端没有应答这次检查，它的 git fetch、self-update 和 npm 可能失败。在推理端运行 reasoning/proxy.sh check 查看。'
        }
        # The watchdog first: a failing extension step must never leave the idle close off.
        try {
            if (-not (Start-BridgeWatchdog -Config $config)) { $warnings += '看门狗未能启动；隧道断开后不会重连，空闲时也不会关闭。' }
        } catch {
            $warnings += "看门狗未能启动：$($_.Exception.Message)"
        }
    }

    # User extensions (docs/extending.md), after the main tunnel, which does not depend on
    # them: their ports ride a second tunnel, and the projects they need get their sync back.
    # A reconnect resumes it too: the start without a network that came before it did not.
    $extensionStep = Invoke-ExtensionStartup -Config $config -SkipTunnel:$SkipTunnel -ResumeSync:(-not $SkipMutagen -or $Reconnect) `
        -Mutagen $(if ($mutagenUp -ne $false) { Get-MutagenExecutable })
    $warnings += $extensionStep.Warnings
    $extensionProblems = @($extensionStep.Extensions | Where-Object { $_.problems.Count }).Count

    $chromeReady = $true
    if ($WithChrome) {
        $chromeReady = Enable-DebugChrome -Config $config
    }

    if ($firstRun) {
        Write-Host ''
        Write-Host '推理端首次配置所需的参数与交接消息：'
        Write-Host "  pwsh -NoProfile -File `"$(Join-Path (Get-LocalOffloadDir) 'handoff.ps1')`""
    }
    Write-BridgeSummary -Config $config -TunnelPid $tunnelPid -MutagenUp $mutagenUp -WorkingProxy $workingProxy `
        -ReasoningProxy $reasoningProxy -ChromeReady $(if ($WithChrome) { $chromeReady } else { $null }) -Warnings $warnings -Extensions $extensionStep.Extensions
    if (-not $chromeReady) {
        Write-Host '注意：隧道已建立，但调试 Chrome 未就绪。' -ForegroundColor Yellow
        exit 1
    }
    # 3: up, with warnings or extension problems above (start-bridge.cmd keeps its window open
    # for them).
    if ($warnings.Count -or $extensionProblems) { exit 3 }
    exit 0
} catch {
    Write-Host ''
    Write-Banner -Text '失败  桥接未能启动' -Color Red
    Write-Host "错误：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    if ($startLock) { $startLock.Dispose() }
}
