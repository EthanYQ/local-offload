#Requires -Version 7.0
<#
.SYNOPSIS
    启动 LocalOffload 桥接（全局环境，与项目无关）：保活 SSH 反向隧道（22/9222）、扩展隧道、Mutagen 守护进程，以及看门狗（bridge-watchdog.ps1：断线重连、空闲关闭）。

.DESCRIPTION
    不创建任何项目的 Mutagen 会话：那是项目初始化的事，由推理端在项目目录里
    运行 reasoning/pair.sh --init 完成（配对、创建或恢复该项目的会话）。只恢复配置中
    syncOnStart 为 true 的项目的已暂停会话。这里只在桌面会话
    启动 Mutagen 守护进程，推理端经 SSH 创建的会话由它建立连接。

.EXAMPLE
    pwsh -NoProfile -File .\working\start-bridge.ps1

.PARAMETER WithChrome
    另外立即启动调试 Chrome。一般不需要：推理端在第一次浏览器调用前按需启动它。
#>
[CmdletBinding()]
param(
    [switch]$WithChrome,
    [string]$ConfigPath,
    # Do not start the Mutagen daemon or resume any session.
    [switch]$SkipMutagen,
    [switch]$SkipTunnel,
    # Start the tunnel's ssh.exe with no window of any kind (bridge-restart.ps1 runs this in the
    # desktop session while the user may be typing): a hidden console window can flash a
    # terminal and take the keyboard focus.
    [switch]$Headless,
    # Run by the watchdog after a lost connection: the watchdog and anything else still
    # running keep the code they were started with, so bridge.json keeps its code hash.
    [switch]$Reconnect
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

# Starts the main tunnel unless it runs: the one ssh-tunnel.json tracks, or an untracked one
# with exactly this config's forwards (adopted: the state file is written again). Other
# untracked tunnels of this config are stopped first. Returns the ssh.exe PID, 0 on failure.
function Start-ReverseTunnel {
    param([Parameter(Mandatory)]$Config)

    $state = Read-StateJson -Name 'ssh-tunnel.json'
    $tracked = Get-TrackedProcess -State $state
    if ($tracked) {
        if ($state.reasoningHost -eq $Config.reasoningHost) {
            return [int]$tracked.Id
        }
        throw "已有指向 $($state.reasoningHost) 的隧道（PID $($tracked.Id)）。请先运行 working/stop-bridge.ps1。"
    }
    # The recorded process is gone (or the PID now belongs to another process).
    if ($state) { Remove-StateJson -Name 'ssh-tunnel.json' }

    $forwards = @(
        "127.0.0.1:$($Config.sshReversePort):127.0.0.1:22",
        "127.0.0.1:$($Config.cdpPort):127.0.0.1:$($Config.cdpPort)"
    )
    $orphans = @(Find-UntrackedBridgeProcess -Kind main -Config $Config)
    if ($orphans.Count -eq 1 -and (Test-SameForwards $orphans[0].Specs $forwards) -and $orphans[0].CreationDate) {
        $orphan = $orphans[0]
        Write-TunnelState -ProcessId $orphan.Id -StartedAt ([datetime]$orphan.CreationDate) -Config $Config -Command "(adopted) $($orphan.Specs -join ' ') $($orphan.Host)"
        Write-Host "SSH 反向隧道已在运行，但没有状态文件：已接管（PID $($orphan.Id)）。"
        return $orphan.Id
    }
    if ($orphans.Count) {
        Write-Host "停止未记录在状态文件中的 SSH 隧道（PID $(($orphans | ForEach-Object Id) -join ', ')）..."
        $alive = @(Stop-ProcessTrees -ProcessIds @($orphans | ForEach-Object Id))
        if ($alive.Count) {
            Write-StopFailure -What '旧的 SSH 反向隧道' -ProcessIds $alive
            throw '旧的 SSH 反向隧道仍占用端口，未启动新的隧道。'
        }
    }

    if (-not (Test-TcpPort -Port 22)) {
        Write-Host '警告：本机 127.0.0.1:22 未监听，请确认 OpenSSH Server 已启动。' -ForegroundColor Yellow
    }

    [void](Clear-ReasoningListeners -Config $Config -Ports @([int]$Config.sshReversePort, [int]$Config.cdpPort))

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

        Start-Sleep -Seconds 2
        if (-not $process.HasExited) {
            $script:TunnelStarted = $true
            Write-TunnelState -ProcessId $process.Id -StartedAt $process.StartTime -Config $Config -Command ($arguments -join ' ')
            return [int]$process.Id
        }
        $failedPort = Get-ForwardFailurePort -LogPath $stderrLog
        if ($failedPort -and $attempt -eq 1 -and (Clear-ReasoningListeners -Config $Config -Ports @($failedPort)).Cleared -contains $failedPort) {
            Write-Host "推理端端口 $failedPort 已释放，重试一次。"
            continue
        }
        Write-Host "SSH 隧道启动后立即退出（exit $($process.ExitCode)）。错误输出：" -ForegroundColor Red
        Show-LogTail -Path $stderrLog -Lines 30
        if ($failedPort) { Write-ForwardFailureHint -Port $failedPort -Config $Config }
        return 0
    }
    return 0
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

function Test-RemoteTunnel {
    param([Parameter(Mandatory)]$Config)
    $pattern = "127\.0\.0\.1:($($Config.sshReversePort)|$($Config.cdpPort))"
    # Bounded: from some sessions ssh.exe does not exit after the remote command.
    $capture = Invoke-SshCapture -ReasoningHost $Config.reasoningHost -Command "ss -ltn 2>/dev/null | grep -E '$pattern'; echo __LOCAL_OFFLOAD_END__" -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec 20
    $output = ($capture.Output -replace '(?m)^__LOCAL_OFFLOAD_END__\r?\n?', '').TrimEnd()
    if ($capture.Ok -and $output) {
        return $true
    }
    $why = if ($capture.TimedOut) { '超时' } elseif ($capture.Ok) { '未找到监听' } else { "exit $($capture.ExitCode)" }
    Write-Host "警告：无法通过 SSH 验证推理端口（$why）。隧道可能仍在建立，或推理端缺少 ss。" -ForegroundColor Yellow
    foreach ($text in @($output, $capture.Error.Trim())) { if ($text) { Write-Host $text } }
    return $false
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
# over SSH by the project init (pair.sh --init), or resumed by Resume-StartupSync; the daemon running here makes their connections. Returns $false when it could not start.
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

# The end of every successful start: a green OK bar (yellow with warnings), the state of
# each part, then the warnings. $null marks a part this run did not start or check.
function Write-BridgeSummary {
    param($Config, [int]$TunnelPid, $MutagenUp, [string]$WorkingProxy, $ReasoningProxy, $ChromeReady, [string[]]$Warnings, [string[]]$Synced)
    Write-Host ''
    if (@($Warnings).Count -or $ChromeReady -eq $false) { Write-Banner -Text '就绪，有警告  见下方说明' -Color Yellow }
    else { Write-Banner -Text 'OK  桥接已就绪' -Color Green }
    $rows = [ordered]@{ '推理端' = $Config.reasoningHost }
    $rows['隧道'] = if ($TunnelPid) { "运行中，推理端 $($Config.sshReversePort)→22、$($Config.cdpPort)→$($Config.cdpPort)" } else { '未启动（-SkipTunnel）' }
    if ($TunnelPid) {
        $extensionPorts = @(Get-ExtensionForwardSpecs -Config $Config | ForEach-Object { ($_ -split ':')[1] })
        if ($extensionPorts.Count) {
            $rows['扩展隧道'] = if ((Get-ExtensionTunnel).Process) { "运行中，推理端 $($extensionPorts -join '、')" } else { '未运行' }
        }
        $duties = @(
            if ($Config.tunnelReconnect) { '断线自动重连' }
            if ($Config.tunnelIdleHours -gt 0) { "空闲 $($Config.tunnelIdleHours) 小时后停止桥接" }
        )
        $rows['看门狗'] = if (-not $duties.Count) { '关闭' } elseif (Get-BridgeWatchdog) { $duties -join '；' } else { '未运行' }
    }
    $rows['Mutagen'] = if ($null -eq $MutagenUp) { '未启动（-SkipMutagen）' } elseif ($MutagenUp) { '运行中' } else { '未运行' }
    if (@($Synced).Count) { $rows['同步'] = "$($Synced -join '、')（随桥接启动）" }
    $reasoning = if ($null -eq $ReasoningProxy) { '未检查' } else { Format-ProxyState $ReasoningProxy }
    $rows['代理'] = "工作端 $(Format-ProxyState $WorkingProxy)；推理端 $reasoning"
    if ($null -ne $ChromeReady) { $rows['调试 Chrome'] = if ($ChromeReady) { '就绪' } else { '未就绪' } }
    foreach ($key in $rows.Keys) {
        $value = [string]$rows[$key]
        $bad = $value -match '无法连通|无效|未运行|未就绪'
        Write-Host ('  {0}：{1}' -f $key, $value) -ForegroundColor $(if ($bad) { 'Yellow' } else { 'Gray' })
    }
    foreach ($warning in @($Warnings)) { Write-Host "警告：$warning" -ForegroundColor Yellow }
}

# ---------------------------------------------------------------- main
try {
    $config = Read-LocalOffloadConfig -Path $ConfigPath -AllowMissing
    $firstRun = -not $config
    if ($firstRun) {
        New-ConfigFromPrompt -TargetPath $ConfigPath
        $config = Read-LocalOffloadConfig -Path $ConfigPath
    }
    if (-not $ConfigPath) { $ConfigPath = $config.configPath }
    Assert-BridgeConfig -Config $config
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
    $mutagenUp = $null
    $synced = @()
    $reasoningProxy = $null
    $tunnelPid = 0
    if (-not $SkipMutagen) {
        $mutagenUp = Start-MutagenDaemon
        if (-not $mutagenUp) { $warnings += 'Mutagen 守护进程未运行；项目同步不可用。' }
    }
    if (-not $SkipTunnel) {
        $tunnelPid = Start-ReverseTunnel -Config $config
        if ($tunnelPid -eq 0) {
            if ($workingProxy -eq 'unreachable') { throw 'SSH 反向隧道未能启动：工作端代理无法连通。启动代理程序，或运行 working/proxy.ps1 clear 改回直连，然后重新启动桥接。' }
            throw 'SSH 反向隧道未能启动。'
        }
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
        Start-Sleep -Milliseconds 800
        [void](Test-RemoteTunnel -Config $config)
        $reasoningProxy = Get-ReasoningProxyState -ReasoningHost $config.reasoningHost
        if ($reasoningProxy -eq 'unreachable') {
            $warnings += '推理端代理无法连通：推理端的 git fetch、self-update 和 npm 会失败（不会改为直连）。在推理端启动代理程序，或运行 reasoning/proxy.sh clear 改回直连。'
        } elseif ($reasoningProxy -eq 'invalid') {
            $warnings += '推理端代理文件无效：在推理端运行 reasoning/proxy.sh set 修正，或 reasoning/proxy.sh clear 改回直连。'
        }
        # The watchdog first: a failing extension step must never leave the idle close off.
        try {
            if (-not (Start-BridgeWatchdog -Config $config)) { $warnings += '看门狗未能启动；隧道断开后不会重连，空闲时也不会关闭。' }
        } catch {
            $warnings += "看门狗未能启动：$($_.Exception.Message)"
        }
        # Ports of user extensions (docs/extending.md) ride a second tunnel; the main tunnel
        # does not depend on it.
        try {
            if (@(Get-ExtensionForwardSpecs -Config $config).Count -or (Get-ExtensionTunnel).State) {
                $extensionOutput = @(Start-ExtensionTunnel -Config $config 6>&1)
                $extensionCode = @($extensionOutput | Where-Object { $_ -is [int] })[-1]
                if ($extensionCode -ne 0) {
                    $extensionOutput | Where-Object { $_ -isnot [int] } | ForEach-Object { Write-Host $_ }
                    $warnings += '扩展隧道未能启动（见上方输出与 working/ext-tunnel.log）；主隧道不受影响。'
                }
            }
        } catch {
            $warnings += "扩展隧道未能启动：$($_.Exception.Message)；主隧道不受影响。"
        }
    }

    # After the tunnel: a sync that is slow to connect must not hold it up.
    if ($mutagenUp) {
        try {
            $startup = Resume-StartupSync -Config $config -Mutagen (Get-MutagenExecutable)
            $synced = @($startup.Active)
            $warnings += @($startup.Warnings)
        } catch {
            $warnings += "项目同步未能恢复：$($_.Exception.Message)"
        }
    }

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
        -ReasoningProxy $reasoningProxy -ChromeReady $(if ($WithChrome) { $chromeReady } else { $null }) -Warnings $warnings -Synced $synced
    if (-not $chromeReady) {
        Write-Host '注意：隧道已建立，但调试 Chrome 未就绪。' -ForegroundColor Yellow
        exit 1
    }
    # 3: up, with warnings above (start-bridge.cmd keeps its window open for them).
    if ($warnings.Count) { exit 3 }
    exit 0
} catch {
    Write-Host ''
    Write-Banner -Text '失败  桥接未能启动' -Color Red
    Write-Host "错误：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
