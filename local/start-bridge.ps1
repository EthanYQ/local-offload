#Requires -Version 7.0
<#
.SYNOPSIS
    启动 LocalOffload 桥接：Mutagen 双向同步 + 保活 SSH 反向隧道（22/9222）。

.EXAMPLE
    pwsh -NoProfile -File .\local\start-bridge.ps1
    pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
#>
[CmdletBinding()]
param(
    [switch]$WithChrome,
    [string]$ConfigPath,
    [switch]$SkipMutagen,
    [switch]$SkipTunnel
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

function New-ConfigFromPrompt {
    param([string]$TargetPath)
    if (-not $TargetPath) { $TargetPath = Join-Path (Get-LocalOffloadDir) 'config.local.json' }
    if ([Console]::IsInputRedirected) {
        throw "缺少 $TargetPath，且当前不是交互式终端。`n请复制 local/config.example.json 为 local/config.local.json 并填写 remoteHost / remoteProjectPath / localProjectPath。"
    }

    $examplePath = Join-Path (Get-LocalOffloadDir) 'config.example.json'
    $template = Get-Content -LiteralPath $examplePath -Raw -Encoding utf8 | ConvertFrom-Json

    Write-Host '首次配置：local/config.local.json 不存在，请填写以下信息。'
    $remoteHost = Read-Host '远程 SSH 主机（~/.ssh/config 别名或 user@ip）'
    if ([string]::IsNullOrWhiteSpace($remoteHost)) { throw 'remoteHost 不能为空。' }

    $remoteProjectPath = Read-Host '远程项目目录（Linux 绝对路径）'
    if ([string]::IsNullOrWhiteSpace($remoteProjectPath)) { throw 'remoteProjectPath 不能为空。' }

    $localProjectPath = Read-Host '本地项目目录（Windows 绝对路径）'
    if ([string]::IsNullOrWhiteSpace($localProjectPath)) { throw 'localProjectPath 不能为空。' }
    $localProjectPath = [Environment]::ExpandEnvironmentVariables($localProjectPath)
    if (-not (Test-Path -LiteralPath $localProjectPath)) { throw "本地目录不存在：$localProjectPath" }
    $localProjectPath = (Resolve-Path -LiteralPath $localProjectPath).Path

    $template.remoteHost = $remoteHost
    $template.remoteProjectPath = $remoteProjectPath
    $template.localProjectPath = $localProjectPath

    $directory = Split-Path -Parent $TargetPath
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $json = $template | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($TargetPath, $json, [System.Text.UTF8Encoding]::new($false))
    Write-Host "已生成配置：$TargetPath"
    Write-Host '如需调整端口、Chrome 路径或任务表，请编辑该文件后重新运行。'
}

function Ensure-MutagenSession {
    param([Parameter(Mandatory)]$Config)

    $mutagenCommand = Get-Command mutagen -ErrorAction SilentlyContinue
    if (-not $mutagenCommand) {
        throw 'Mutagen 未安装。请运行 local/setup-host.ps1 -Install，或参考 https://github.com/mutagen-io/mutagen/releases'
    }
    $mutagen = $mutagenCommand.Source
    $session = Get-MutagenSessionName -LocalProjectPath $Config.localProjectPath

    $existingOutput = (& $mutagen sync list $session 2>&1 | Out-String)
    $exists = ($LASTEXITCODE -eq 0)

    if ($exists) {
        Write-Host "Mutagen 会话已存在：$session"
        if ($existingOutput -match 'Paused|paused') {
            Write-Host '会话处于暂停状态，正在恢复 ...'
            & $mutagen sync resume $session 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "恢复 Mutagen 会话失败：$session" }
        }
    } else {
        $remotePath = $Config.remoteProjectPath.Replace("'", "'\''")
        Write-Host "确保远程目录存在：$($Config.remoteHost):$($Config.remoteProjectPath)"
        & ssh -o ConnectTimeout=10 $Config.remoteHost "mkdir -p -- '$remotePath'" 2>&1 | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Host '警告：无法预先创建远程目录（Mutagen 可能仍会尝试创建）。' -ForegroundColor Yellow
        }

        Write-Host "创建 Mutagen 双向同步会话：$session"
        $arguments = @(
            'sync', 'create',
            '--name', $session,
            '--sync-mode=two-way-resolved',
            '--ignore=node_modules',
            '--ignore=.git',
            '--ignore=dist',
            '--ignore=.claude',
            $Config.localProjectPath,
            "$($Config.remoteHost):$($Config.remoteProjectPath)"
        )
        & $mutagen @arguments 2>&1 | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "创建 Mutagen 会话失败：$session" }
    }

    $deadline = (Get-Date).AddSeconds(60)
    $lastOutput = ''
    while ((Get-Date) -lt $deadline) {
        $lastOutput = (& $mutagen sync list $session 2>&1 | Out-String)
        if ($lastOutput -match 'Watching for changes|Watching') {
            Write-Host "Mutagen 状态：watching（会话 $session）"
            return $session
        }
        if ($lastOutput -match 'Unable to connect|connection refused|Permission denied|error') { break }
        Start-Sleep -Seconds 1
    }

    Write-Host '警告：未在 60 秒内确认 Mutagen 进入 watching 状态，当前输出如下：' -ForegroundColor Yellow
    Write-Host $lastOutput
    return $session
}

function Start-ReverseTunnel {
    param([Parameter(Mandatory)]$Config)

    $state = Read-StateJson -Name 'ssh-tunnel.json'
    if ($state -and $state.pid) {
        $running = Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue
        $commandLine = if ($running) { Get-ProcessCommandLine -ProcessId ([int]$state.pid) } else { $null }
        if ($running -and $commandLine -and $commandLine -match '\bssh(\.exe)?\b' -and $commandLine -match '\-R') {
            if ($state.remoteHost -eq $Config.remoteHost) {
                Write-Host "SSH 反向隧道已在运行（PID $($state.pid)）。"
                return [int]$state.pid
            }
            throw "已有指向 $($state.remoteHost) 的隧道（PID $($state.pid)）。请先运行 local/stop-bridge.ps1。"
        }
        Remove-StateJson -Name 'ssh-tunnel.json'
    }

    if (-not (Test-TcpPort -Port 22)) {
        Write-Host '警告：本机 127.0.0.1:22 未监听，请确认 OpenSSH Server 已启动。' -ForegroundColor Yellow
    }

    $ssh = (Get-Command ssh -ErrorAction Stop).Source
    $stdoutLog = Join-Path (Get-LocalOffloadDir) 'ssh-tunnel.log'
    $stderrLog = Join-Path (Get-LocalOffloadDir) 'ssh-tunnel.err.log'

    $arguments = @(
        '-N',
        '-o', 'ExitOnForwardFailure=yes',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ServerAliveCountMax=3',
        '-R', "127.0.0.1:$($Config.sshReversePort):127.0.0.1:22",
        '-R', "127.0.0.1:$($Config.cdpPort):127.0.0.1:$($Config.cdpPort)",
        $Config.remoteHost
    )

    Write-Host "建立 SSH 反向隧道：$($Config.remoteHost)（远程 2222→本机 22，$($Config.cdpPort)→本机 $($Config.cdpPort)）"
    $process = Start-Process -FilePath $ssh -ArgumentList $arguments `
        -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
        -WindowStyle Hidden -PassThru

    Start-Sleep -Seconds 2
    if ($process.HasExited) {
        Write-Host "SSH 隧道启动后立即退出（exit $($process.ExitCode)）。错误输出：" -ForegroundColor Red
        Show-LogTail -Path $stderrLog -Lines 30
        return 0
    }

    Write-StateJson -Name 'ssh-tunnel.json' -Value ([pscustomobject]@{
            pid        = $process.Id
            remoteHost = $Config.remoteHost
            sshPort    = $Config.sshReversePort
            cdpPort    = $Config.cdpPort
            startedAt  = (Get-Date).ToString('o')
            command    = ($arguments -join ' ')
        }) | Out-Null

    Write-Host "SSH 反向隧道已启动（PID $($process.Id)）。"
    return [int]$process.Id
}

function Test-RemoteTunnel {
    param([Parameter(Mandatory)]$Config)
    $pattern = "127\.0\.0\.1:($($Config.sshReversePort)|$($Config.cdpPort))"
    $remoteCommand = "ss -ltn 2>/dev/null | grep -E '$pattern'"
    $output = (& ssh -o BatchMode=yes -o ConnectTimeout=10 $Config.remoteHost $remoteCommand 2>&1 | Out-String)
    $exitCode = $LASTEXITCODE
    if ($exitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($output)) {
        Write-Host '远程监听检查：'
        Write-Host $output.TrimEnd()
        return $true
    }
    Write-Host "警告：无法通过 SSH 验证远程端口（exit $exitCode）。隧道可能仍在建立，或远程缺少 ss。" -ForegroundColor Yellow
    if (-not [string]::IsNullOrWhiteSpace($output) -and $output.Trim()) { Write-Host $output.TrimEnd() }
    return $false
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
            Write-Host '警告：schtasks /run 失败，请确认当前用户已交互式登录。' -ForegroundColor Yellow
            return $false
        }
    } else {
        Write-Host "警告：计划任务 $taskName 不存在，直接在当前会话启动（可能没有完整 GPU 加速）。" -ForegroundColor Yellow
        $scriptPath = Join-Path $PSScriptRoot 'chrome-cdp.ps1'
        $arguments = @('-NoProfile', '-File', $scriptPath, '-Action', 'start', '-ConfigPath', $Config.configPath)
        & (Get-PwshExecutable) @arguments | Out-Host
    }

    $version = Wait-CdpReady -Port $Config.cdpPort -TimeoutSec 30
    if ($version) {
        Write-CdpSummary -Version $version -Port $Config.cdpPort
        return $true
    }
    Write-Host "警告：30 秒内 CDP（127.0.0.1:$($Config.cdpPort)）未就绪，请查看 local/chrome-cdp.log。" -ForegroundColor Yellow
    return $false
}

# ---------------------------------------------------------------- main
try {
    $config = Read-LocalOffloadConfig -Path $ConfigPath -AllowMissing
    if (-not $config) {
        New-ConfigFromPrompt -TargetPath $ConfigPath
        $config = Read-LocalOffloadConfig -Path $ConfigPath
    }
    if (-not $ConfigPath) { $ConfigPath = $config.configPath }
    Assert-BridgeConfig -Config $config

    Write-Host ''
    Write-Host '=== LocalOffload 桥接启动 ===' -ForegroundColor Cyan
    Write-Host "远程主机 : $($config.remoteHost)"
    Write-Host "本地项目 : $($config.localProjectPath)"
    Write-Host "远程项目 : $($config.remoteProjectPath)"
    Write-Host ''

    $session = $null
    if (-not $SkipMutagen) {
        $session = Ensure-MutagenSession -Config $config
    }

    if (-not $SkipTunnel) {
        $tunnelPid = Start-ReverseTunnel -Config $config
        if ($tunnelPid -eq 0) { throw 'SSH 反向隧道未能启动。' }
        Start-Sleep -Milliseconds 800
        [void](Test-RemoteTunnel -Config $config)
    }

    $chromeReady = $true
    if ($WithChrome) {
        $chromeReady = Enable-DebugChrome -Config $config
    }

    Write-Host ''
    Write-Host '桥接已就绪。远程 Linux 端可执行：' -ForegroundColor Green
    Write-Host "  ssh -p $($config.sshReversePort) $env:USERNAME@127.0.0.1"
    Write-Host "  curl http://127.0.0.1:$($config.cdpPort)/json/version"
    Write-Host "  ssh -p $($config.sshReversePort) $env:USERNAME@127.0.0.1 'pwsh -NoProfile -File `"$(Join-Path (Get-LocalOffloadDir) 'run-task.ps1')`" -Task chrome-start'"
    if ($session) { Write-Host "  Mutagen 会话：$session" }
    if (-not $chromeReady) {
        Write-Host '注意：隧道/同步已建立，但调试 Chrome 未就绪。' -ForegroundColor Yellow
        exit 1
    }
    exit 0
} catch {
    Write-Host "错误：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
