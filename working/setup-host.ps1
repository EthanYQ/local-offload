#Requires -Version 7.0
<#
.SYNOPSIS
    初始化 Windows 宿主：检查/安装 pwsh、OpenSSH Server、Mutagen、Chrome，
    注册 LocalOffload-ChromeCDP 计划任务，并检查 authorized_keys 配置。

.EXAMPLE
    pwsh -NoProfile -File .\working\setup-host.ps1
    pwsh -NoProfile -File .\working\setup-host.ps1 -Install
    pwsh -NoProfile -File .\working\setup-host.ps1 -AuthorizedKeyPath .\remote-key.pub -FixAuthorizedKeysAcl
    pwsh -NoProfile -File .\working\setup-host.ps1 -Install -Elevate   # 从非管理员终端（如 agent）运行：弹一次 UAC
    pwsh -NoProfile -File .\working\setup-host.ps1 -SshdLoopbackOnly -Elevate   # sshd 只监听 127.0.0.1
    pwsh -NoProfile -File .\working\setup-host.ps1 -DesktopShortcut    # 桌面放双击启动、停止桥接的快捷方式

.NOTES
    -Elevate：当前进程未提权时，用 RunAs 以相同参数重新启动自身，等待结束，
    回放提权进程的输出（working/.state/setup-host-elevated.log），并以它的退出码退出。
    用户拒绝 UAC 时退出码为 3。已提权时 -Elevate 不起作用。
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$FixAuthorizedKeysAcl,
    [switch]$OpenFirewall,
    # sshd 只监听 127.0.0.1（-Install 时也会设置；与 -OpenFirewall 同用时不修改）。
    [switch]$SshdLoopbackOnly,
    [switch]$StopSshAgentService,
    [string]$AuthorizedKeyPath,
    [string]$ConfigPath,
    [string]$MutagenInstallDir,
    [switch]$SkipScheduledTask,
    [switch]$DesktopShortcut,
    [switch]$Elevate,
    # 内部使用：-Elevate 重启的提权进程把输出记录到这里。
    [string]$TranscriptPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console
Sync-SessionPath
# Downloads (Mutagen) go through the proxy when one is configured (working/proxy.ps1).
Set-ProxyEnvironment

if ($Elevate -and -not (Test-IsElevated)) {
    $log = Join-Path (Get-StateDirectory) 'setup-host-elevated.log'
    Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
    $forward = New-Object System.Collections.Generic.List[string]
    $forward.AddRange([string[]]@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath))
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Key -in @('Elevate', 'TranscriptPath')) { continue }
        if ($entry.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($entry.Value.IsPresent) { $forward.Add("-$($entry.Key)") }
        } else {
            $value = [string]$entry.Value
            # 相对路径在提权进程里会以 System32 为基准，先转成绝对路径。
            if ($entry.Key -in @('AuthorizedKeyPath', 'ConfigPath', 'MutagenInstallDir') -and $value) {
                $value = [System.IO.Path]::GetFullPath($value)
            }
            $forward.Add("-$($entry.Key)")
            $forward.Add($value)
        }
    }
    $forward.Add('-TranscriptPath')
    $forward.Add($log)
    # Start-Process 不会替我们加引号；结尾反斜杠要成对，否则会吞掉右引号。
    $argumentLine = ($forward | ForEach-Object { '"' + (($_ -replace '"', '\"') -replace '(\\+)$', '$1$1') + '"' }) -join ' '

    Write-Host '需要管理员权限：Windows 将弹出 UAC 确认框，请点击“是”。'
    try {
        $child = Start-Process -FilePath (Get-PwshExecutable) -ArgumentList $argumentLine -Verb RunAs -Wait -PassThru
    } catch {
        Write-Host "未获得管理员权限（UAC 被拒绝或不可用）：$($_.Exception.Message)" -ForegroundColor Red
        exit 3
    }
    if (Test-Path -LiteralPath $log) {
        Get-TranscriptBody @(Get-Content -LiteralPath $log -Encoding utf8) | Out-Host
    } else {
        Write-Host "提权进程没有留下输出：$log"
    }
    exit $child.ExitCode
}

if ($TranscriptPath) {
    Start-Transcript -LiteralPath $TranscriptPath -Force | Out-Null
}

$problems = New-Object System.Collections.Generic.List[string]

function Write-Check {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$Ok,
        [string]$Detail = ''
    )
    if ($Ok) {
        Write-Host ('[ OK ] {0,-18} {1}' -f $Name, $Detail) -ForegroundColor Green
    } else {
        Write-Host ('[MISS] {0,-18} {1}' -f $Name, $Detail) -ForegroundColor Yellow
    }
}

function Write-Section {
    param([string]$Title)
    Write-Host ''
    Write-Host "=== $Title ===" -ForegroundColor Cyan
}

# ---------------------------------------------------------------- PowerShell 7
function Test-Pwsh7 {
    Write-Section 'PowerShell 7'
    $pwshPath = $null
    try { $pwshPath = Get-PwshExecutable } catch { }
    if ($pwshPath) {
        $version = & $pwshPath -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
        Write-Check -Name 'pwsh' -Ok $true -Detail "$version ($pwshPath)"
        if ($pwshPath -match '\\Microsoft\\WindowsApps\\pwsh\.exe$') {
            $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
            $portable = @($machinePath -split ';' | Where-Object {
                    $_ -and $_ -notmatch 'WindowsApps' -and
                    (Test-Path -LiteralPath (Join-Path $_ 'pwsh.exe'))
                })
            if ($portable.Count -eq 0) {
                Write-Host '  警告：这是 Store 版 pwsh 的 App Execution Alias。' -ForegroundColor Yellow
                Write-Host '  sshd 在 Session 0 下通过该别名启动 pwsh 会报 Access denied。' -ForegroundColor Yellow
                Write-Host '  请安装非打包版 PowerShell 7 并置于机器 PATH 前部：'
                Write-Host '    winget install --id Microsoft.PowerShell --source winget'
                Write-Host '  或解压便携版 zip，把目录加入 Machine PATH。'
                $problems.Add('非打包版 pwsh（Store 别名无法被 sshd 执行）')
            }
        }
        return $true
    }
    Write-Check -Name 'pwsh' -Ok $false -Detail '未安装'
    Write-Host '  安装：winget install --id Microsoft.PowerShell --source winget'
    $problems.Add('PowerShell 7 (pwsh)')
    return $false
}

# ---------------------------------------------------------------- OpenSSH Server
function Get-OpenSshExecutable {
    $candidates = @(
        (Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'),
        (Join-Path $env:ProgramFiles 'OpenSSH\sshd.exe')
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

function Install-OpenSshServer {
    if (-not (Test-IsElevated)) {
        throw '安装 OpenSSH Server 需要管理员权限，请以管理员身份重新运行。'
    }
    # winget 的 MSI 安装确定、快速；DISM 可选功能在部分机器上会长时间卡在 CBS。
    Write-Host '尝试通过 winget 安装 Microsoft.OpenSSH.Preview ...'
    & winget install --id Microsoft.OpenSSH.Preview --source winget --silent --accept-package-agreements --accept-source-agreements | Out-Host
    if ((Get-OpenSshExecutable) -or (Get-Service sshd -ErrorAction SilentlyContinue)) {
        if (Get-OpenSshExecutable) { return }
    }

    Write-Host 'winget 安装未成功，改为尝试 Windows 可选功能（可能较慢）...'
    & dism.exe /Online /Add-Capability /CapabilityName:OpenSSH.Server~~~~0.0.1.0 /NoRestart | Out-Host
    $dismExit = $LASTEXITCODE
    if ($dismExit -notin @(0, 3010) -and -not (Get-OpenSshExecutable) -and -not (Get-Service sshd -ErrorAction SilentlyContinue)) {
        throw 'OpenSSH Server 安装失败。请手动安装：设置 → 系统 → 可选功能 → OpenSSH 服务器。'
    }
}

function Ensure-OpenSshService {
    if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
        $sshdExe = Get-OpenSshExecutable
        if ($sshdExe) {
            $installScript = Join-Path (Split-Path -Parent $sshdExe) 'install-sshd.ps1'
            if (Test-Path -LiteralPath $installScript) {
                Write-Host "注册 sshd 服务：$installScript"
                & $installScript
            } else {
                # winget MSI / 可选功能收尾后可能只剩二进制；直接注册服务。
                Write-Host "未找到 install-sshd.ps1，使用 sc.exe 注册 sshd 服务：$sshdExe"
                & sc.exe create sshd binPath= "`"$sshdExe`"" start= auto DisplayName= "OpenSSH SSH Server" | Out-Host
                & sc.exe description sshd 'OpenSSH SSH Server' | Out-Host
            }
        }
    }
    $service = Get-Service sshd -ErrorAction SilentlyContinue
    if (-not $service) { throw '未找到 sshd 服务。' }

    Set-Service -Name sshd -StartupType Automatic
    if ($service.Status -ne 'Running') {
        Write-Host '启动 sshd 服务 ...'
        Start-Service sshd
    }
    if ($OpenFirewall) {
        if (-not (Get-NetFirewallRule -DisplayName 'OpenSSH Server (sshd)' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
                -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
            Write-Host '已创建防火墙规则 OpenSSH-Server-In-TCP（按 -OpenFirewall 要求）。'
        }
    }
}

# The bridge forwards the reasoning side's 127.0.0.1:2222 to 127.0.0.1:22 through the tunnel,
# so sshd only needs the loopback listener. Without ListenAddress sshd listens on every
# interface (LAN, Tailscale, ...) and other hosts could reach port 22 directly.
# Returns 'ok', 'config' (sshd_config lets it listen elsewhere) or 'restart' (sshd_config is
# right, but the running sshd still listens elsewhere).
function Get-SshdListenState {
    param([Parameter(Mandatory)][string]$ConfigPath)
    $active = @(Get-Content -LiteralPath $ConfigPath -Encoding utf8 -ErrorAction Stop | Where-Object { $_ -match '^\s*ListenAddress[\s=]' })
    $other = @($active | Where-Object { $_ -notmatch '^\s*ListenAddress[\s=]+(127\.0\.0\.1(:22)?|::1|\[::1\](:22)?)\s*(#.*)?$' })
    if ($other.Count -gt 0 -or -not ($active -match '127\.0\.0\.1')) { return 'config' }
    if (-not (Test-LoopbackOnly -Address (Get-SshdListenAddress))) { return 'restart' }
    return 'ok'
}

# Restarts sshd and waits until it listens on 127.0.0.1:22 and nowhere else.
function Restart-SshdLoopback {
    param([int]$TimeoutSec = 10)
    Restart-Service -Name sshd -Force -ErrorAction Stop
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        $bound = @(Get-SshdListenAddress)
        if ($bound -contains '127.0.0.1' -and (Test-LoopbackOnly -Address $bound)) { return $true }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 500
    }
    Write-Host "  sshd 监听地址：$(if ($bound.Count) { $bound -join ', ' } else { '无（22 端口未监听）' })"
    return $false
}

# Makes sshd listen on 127.0.0.1 only: edits sshd_config (old file kept as a backup), checks
# it with sshd -t and restarts sshd. When the check, the restart or the new listener fails,
# the old file comes back. Returns 'ok', 'changed', 'needs-admin' or 'failed'.
function Set-SshdLoopbackOnly {
    param([Parameter(Mandatory)][string]$ConfigPath, [int]$TimeoutSec = 10)
    $state = Get-SshdListenState -ConfigPath $ConfigPath
    if ($state -eq 'ok') { return 'ok' }
    if (-not (Test-IsElevated)) { return 'needs-admin' }
    if ($state -eq 'restart') {
        try {
            if (Restart-SshdLoopback -TimeoutSec $TimeoutSec) { return 'changed' }
        } catch { Write-Host "  重启 sshd 失败：$($_.Exception.Message)" }
        return 'failed'
    }
    $sshdExe = Get-OpenSshExecutable
    if (-not $sshdExe) { return 'failed' }
    $backup = "$ConfigPath.local-offload-bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item -LiteralPath $ConfigPath -Destination $backup -Force
    Write-Host "  原文件已备份：$backup"
    $out = New-Object System.Collections.Generic.List[string]
    $inserted = $false
    foreach ($line in @(Get-Content -LiteralPath $ConfigPath -Encoding utf8)) {
        if ($line -match '^\s*ListenAddress[\s=]') {
            $out.Add('# local-offload: was ' + $line.Trim())
            continue
        }
        # A global option: after a Match line it would be refused.
        if (-not $inserted -and $line -match '^\s*Match[\s=]') {
            $out.Add('ListenAddress 127.0.0.1')
            $inserted = $true
        }
        $out.Add($line)
    }
    if (-not $inserted) { $out.Add('ListenAddress 127.0.0.1') }
    [System.IO.File]::WriteAllLines($ConfigPath, $out, [System.Text.UTF8Encoding]::new($false))
    $test = & $sshdExe -t 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Copy-Item -LiteralPath $backup -Destination $ConfigPath -Force
        Write-Host "  sshd -t 未通过，已恢复原文件：$($test.Trim())"
        return 'failed'
    }
    try {
        if (Restart-SshdLoopback -TimeoutSec $TimeoutSec) { return 'changed' }
    } catch { Write-Host "  重启 sshd 失败：$($_.Exception.Message)" }
    Copy-Item -LiteralPath $backup -Destination $ConfigPath -Force
    Write-Host '  已恢复原 sshd_config，重新启动 sshd。'
    try { Restart-Service -Name sshd -Force -ErrorAction Stop }
    catch { Write-Host "  sshd 未能启动：$($_.Exception.Message)。请运行 Start-Service sshd。" -ForegroundColor Red }
    return 'failed'
}

# Reports where sshd listens. Changes it only with -Change, and never with -LanWanted
# (-OpenFirewall: the user wants SSH from the LAN).
function Test-SshdListen {
    param([Parameter(Mandatory)][string]$ConfigPath, [switch]$Change, [switch]$LanWanted)
    $fix = '  修复（会弹出 UAC）：pwsh -NoProfile -File .\working\setup-host.ps1 -SshdLoopbackOnly -Elevate'
    try {
        if ($LanWanted) {
            if ((Get-SshdListenState -ConfigPath $ConfigPath) -eq 'config') {
                Write-Check -Name 'sshd-listen' -Ok $true -Detail '指定了 -OpenFirewall：保留局域网 SSH，不修改监听地址'
            } else {
                Write-Check -Name 'sshd-listen' -Ok $true -Detail 'sshd_config 只监听 127.0.0.1；需要局域网 SSH 时，删除其中的 ListenAddress 并重启 sshd'
            }
            return
        }
        $result = if ($Change) { Set-SshdLoopbackOnly -ConfigPath $ConfigPath } else { Get-SshdListenState -ConfigPath $ConfigPath }
        switch ($result) {
            'ok' { Write-Check -Name 'sshd-listen' -Ok $true -Detail '仅 127.0.0.1:22' }
            'changed' { Write-Check -Name 'sshd-listen' -Ok $true -Detail '已改为仅监听 127.0.0.1:22，并重启 sshd' }
            'failed' {
                Write-Check -Name 'sshd-listen' -Ok $false -Detail '未能改为仅监听 127.0.0.1（原因见上）'
                $problems.Add('sshd 监听地址')
            }
            default {
                $detail = if ($result -eq 'restart') { 'sshd_config 已限定 127.0.0.1，但 sshd 仍监听其他地址，需要重启' } else { 'sshd 监听所有网卡，桥接只需要 127.0.0.1' }
                Write-Check -Name 'sshd-listen' -Ok $false -Detail $detail
                Write-Host $fix
                $problems.Add('sshd 监听 127.0.0.1 以外的地址')
            }
        }
    } catch {
        Write-Check -Name 'sshd-listen' -Ok $false -Detail $_.Exception.Message
        $problems.Add('sshd 监听地址')
    }
}

# 桥接不使用 ssh-agent 服务，但 OpenSSH 的安装程序会启用并启动它。系统级 agent 以
# LocalSystem 运行，SourceTree 等 GUI 工具读取该进程时报 Access is denied。
function Get-SshAgentState {
    $service = Get-Service -Name ssh-agent -ErrorAction SilentlyContinue
    if (-not $service) { return $null }
    return @{ Running = ("$($service.Status)" -ne 'Stopped'); StartType = "$($service.StartType)" }
}

function Disable-SshAgentService {
    Stop-Service -Name ssh-agent -Force
    Set-Service -Name ssh-agent -StartupType Disabled
}

# 执行安装步骤，然后把 ssh-agent 服务恢复到之前的状态；之前没有该服务时将其禁用。
function Invoke-KeepingSshAgent {
    param([Parameter(Mandatory)][scriptblock]$Action)
    $before = Get-SshAgentState
    try {
        & $Action
    } finally {
        $after = Get-SshAgentState
        if ($after) {
            if (-not $before) { $before = @{ Running = $false; StartType = 'Disabled' } }
            if ($after.Running -and -not $before.Running) { Stop-Service -Name ssh-agent -Force }
            if ($after.StartType -ne $before.StartType) { Set-Service -Name ssh-agent -StartupType $before.StartType }
        }
    }
}

function Test-OpenSshServer {
    Write-Section 'OpenSSH Server'
    $sshdExe = Get-OpenSshExecutable
    $service = Get-Service sshd -ErrorAction SilentlyContinue

    if (-not $sshdExe -and -not $service) {
        Write-Check -Name 'sshd' -Ok $false -Detail '未安装'
        if ($Install) {
            Invoke-KeepingSshAgent {
                Install-OpenSshServer
                Ensure-OpenSshService
            }
            $sshdExe = Get-OpenSshExecutable
            $service = Get-Service sshd -ErrorAction SilentlyContinue
        } else {
            Write-Host '  安装：pwsh -NoProfile -File .\working\setup-host.ps1 -Install'
            Write-Host '  （或：设置 → 系统 → 可选功能 → 添加 OpenSSH 服务器）'
            $problems.Add('OpenSSH Server')
            return $false
        }
    }

    if ($sshdExe -and -not $service -and $Install) {
        Invoke-KeepingSshAgent { Ensure-OpenSshService }
        $service = Get-Service sshd -ErrorAction SilentlyContinue
    }

    if (-not $service) {
        Write-Check -Name 'sshd 服务' -Ok $false -Detail '可执行文件存在但服务未注册'
        $problems.Add('sshd 服务')
        return $false
    }

    $startType = (Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction SilentlyContinue).StartMode
    if ($Install) {
        Set-Service -Name sshd -StartupType Automatic
        if ((Get-Service sshd).Status -ne 'Running') { Start-Service sshd }
        if ($OpenFirewall -and -not (Get-NetFirewallRule -DisplayName 'OpenSSH Server (sshd)' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
                -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
        }
        $service = Get-Service sshd
        $startType = (Get-CimInstance Win32_Service -Filter "Name='sshd'").StartMode
    }

    $running = $service.Status -eq 'Running'
    Write-Check -Name 'sshd' -Ok $running -Detail "Status=$($service.Status), StartMode=$startType"
    if (-not $running) {
        Write-Host '  启动：Start-Service sshd'
        $problems.Add('sshd 未运行')
    }
    if ($startType -ne 'Auto') {
        Write-Host '  设置开机启动：Set-Service sshd -StartupType Automatic'
        $problems.Add('sshd 未设置自动启动')
    }
    $sshdConfig = Join-Path $env:ProgramData 'ssh\sshd_config'
    Write-Host "  sshd_config: $sshdConfig"
    Test-SshdListen -ConfigPath $sshdConfig -Change:($Install -or $SshdLoopbackOnly) -LanWanted:$OpenFirewall

    $agentService = Get-Service ssh-agent -ErrorAction SilentlyContinue
    if ($agentService) {
        if ($StopSshAgentService) {
            Write-Host '停止并禁用系统级 ssh-agent 服务（避免与 SourceTree 等用户级 agent 冲突）...'
            Disable-SshAgentService
            Write-Check -Name 'ssh-agent' -Ok $true -Detail 'Status=Stopped, StartMode=Disabled'
        } elseif ($agentService.Status -eq 'Running' -or $agentService.StartType -eq 'Automatic') {
            Write-Host '  提示：系统级 ssh-agent 正在运行/自动启动，可能与 SourceTree 等用户级 agent 冲突。'
            Write-Host '  修复：pwsh -NoProfile -File .\working\setup-host.ps1 -StopSshAgentService'
        }
    }
    return $running
}

# ---------------------------------------------------------------- Mutagen
function Install-Mutagen {
    $arch = switch ($env:PROCESSOR_ARCHITECTURE) {
        'ARM64' { 'arm64' }
        'AMD64' { 'amd64' }
        default { '386' }
    }
    Write-Host "查询 Mutagen 最新版本（windows/$arch）..."
    $downloadUrl = $null
    try {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/mutagen-io/mutagen/releases/latest' `
            -Headers @{ 'User-Agent' = 'local-offload-setup' } -TimeoutSec 60
        $asset = $release.assets | Where-Object { $_.name -match "^mutagen_windows_$arch_v.*\.zip$" } | Select-Object -First 1
        if ($asset) { $downloadUrl = $asset.browser_download_url }
    } catch {
        Write-Host "GitHub API 不可用（$($_.Exception.Message)），改用固定版本 v0.18.1。"
    }
    if (-not $downloadUrl) {
        $fallbackTag = 'v0.18.1'
        $downloadUrl = "https://github.com/mutagen-io/mutagen/releases/download/$fallbackTag/mutagen_windows_${arch}_$fallbackTag.zip"
    }

    $installRoot = if ([string]::IsNullOrWhiteSpace($MutagenInstallDir)) {
        Join-Path $env:LOCALAPPDATA 'Mutagen'
    } else {
        [System.IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($MutagenInstallDir))
    }
    $zipPath = Join-Path $installRoot 'mutagen.zip'
    $binRoot = Join-Path $installRoot 'bin'
    Write-Host "Mutagen 安装目录：$installRoot"
    New-Item -ItemType Directory -Path $installRoot -Force | Out-Null
    if (Test-Path -LiteralPath $binRoot) { Remove-Item -LiteralPath $binRoot -Recurse -Force }

    Write-Host "下载：$downloadUrl"
    Invoke-WebRequest -Uri $downloadUrl -OutFile $zipPath -TimeoutSec 300
    Expand-Archive -LiteralPath $zipPath -DestinationPath $binRoot -Force
    Remove-Item -LiteralPath $zipPath -Force

    $exe = Get-ChildItem -LiteralPath $binRoot -Recurse -Filter 'mutagen.exe' -File | Select-Object -First 1
    if (-not $exe) { throw '解压后未找到 mutagen.exe。' }
    $binDir = $exe.DirectoryName

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = @($userPath -split ';' | Where-Object { $_ })
    if ($parts -notcontains $binDir) {
        [Environment]::SetEnvironmentVariable('Path', (($parts + $binDir) -join ';'), 'User')
        Write-Host "已把 $binDir 加入用户 PATH（新终端生效）。"
    }
    $env:Path = "$binDir;$env:Path"
}

function Test-Mutagen {
    Write-Section 'Mutagen'
    $mutagen = Get-MutagenExecutable
    if (-not $mutagen) {
        Write-Check -Name 'mutagen' -Ok $false -Detail '未安装'
        if ($Install) {
            Install-Mutagen
            $mutagen = Get-MutagenExecutable
        } else {
            Write-Host '  安装：pwsh -NoProfile -File .\working\setup-host.ps1 -Install'
            Write-Host '  或手动下载：https://github.com/mutagen-io/mutagen/releases'
            $problems.Add('Mutagen')
            return $false
        }
    }
    if (-not $mutagen) {
        Write-Check -Name 'mutagen' -Ok $false -Detail '安装后仍未找到，请重开终端'
        $problems.Add('Mutagen')
        return $false
    }
    $version = (& $mutagen version 2>&1 | Select-Object -First 1)
    Write-Check -Name 'mutagen' -Ok $true -Detail "$version ($mutagen)"
    return $true
}

# ---------------------------------------------------------------- Chrome
function Test-Chrome {
    Write-Section 'Chrome'
    $config = Read-LocalOffloadConfig -Path $ConfigPath -AllowMissing
    $configured = if ($config) { $config.chromePath } else { '' }
    $chrome = Find-ChromeExecutable -ConfiguredPath $configured
    if (-not $chrome) {
        Write-Check -Name 'chrome' -Ok $false -Detail '未找到（可在 config.local.json 设置 chromePath）'
        Write-Host '  安装：winget install --id Google.Chrome --source winget'
        $problems.Add('Chrome')
        return $null
    }
    $version = (Get-Item -LiteralPath $chrome).VersionInfo.ProductVersion
    Write-Check -Name 'chrome' -Ok $true -Detail "$version ($chrome)"
    return $chrome
}

# ---------------------------------------------------------------- authorized_keys
function Get-EffectiveAuthorizedKeysPath {
    $sshdConfig = Join-Path $env:ProgramData 'ssh\sshd_config'
    $adminBlock = $true
    if (Test-Path -LiteralPath $sshdConfig) {
        $content = Get-Content -LiteralPath $sshdConfig -Raw
        $adminBlock = $content -match 'administrators_authorized_keys'
    }
    if ((Test-IsAdministratorGroupMember) -and $adminBlock) {
        return 'C:\ProgramData\ssh\administrators_authorized_keys'
    }
    return Join-Path $env:USERPROFILE '.ssh\authorized_keys'
}

function Get-KeyFileAclProblems {
    param([string]$Path)
    $issues = New-Object System.Collections.Generic.List[string]
    try {
        $acl = Get-Acl -LiteralPath $Path
    } catch {
        return @("无法读取 ACL：$($_.Exception.Message)")
    }
    if (-not $acl.AreAccessRulesProtected) { $issues.Add('ACL 仍继承父目录权限') }
    $badSids = @('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545') # Everyone / Authenticated Users / Users
    foreach ($entry in $acl.Access) {
        try { $sid = $entry.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { continue }
        if ($badSids -contains $sid) {
            $issues.Add("存在宽松权限：$($entry.IdentityReference) ($sid)")
        }
    }
    return $issues
}

function Repair-AuthorizedKeysAcl {
    param([string]$Path)
    Write-Host "修复 ACL：$Path"
    # administrators_authorized_keys 要求 owner 为 Administrators/SYSTEM，且禁止其他用户写。
    & icacls.exe $Path /setowner '*S-1-5-32-544' | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner 失败（exit $LASTEXITCODE）。" }
    & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-32-544:F' /grant:r '*S-1-5-18:F' | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "icacls 修复失败（exit $LASTEXITCODE）。" }
}

# One authorized_keys line as Options (text before the key type, '' if none), Key (type,
# data and comment) and Id (type and data: the same key whatever its options or comment).
# $null when the line holds no public key. Option values may be quoted and contain spaces.
function Split-AuthorizedKeyLine {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)
    $text = $Line.Trim()
    if (-not $text -or $text.StartsWith('#')) { return $null }
    $options = ''
    if ($text -notmatch '^(ssh-|ecdsa-|sk-)') {
        $quoted = $false
        $end = -1
        for ($i = 0; $i -lt $text.Length; $i++) {
            $char = $text[$i]
            if ($char -eq '\' -and $quoted) { $i++; continue }
            if ($char -eq '"') { $quoted = -not $quoted; continue }
            if (-not $quoted -and [char]::IsWhiteSpace($char)) { $end = $i; break }
        }
        if ($end -lt 0) { return $null }
        $options = $text.Substring(0, $end)
        $text = $text.Substring($end).TrimStart()
    }
    $fields = $text -split '\s+', 3
    if ($fields.Count -lt 2 -or $fields[0] -notmatch '^(ssh-|ecdsa-|sk-)') { return $null }
    return [pscustomobject]@{ Options = $options; Key = $text; Id = "$($fields[0]) $($fields[1])" }
}

# The authorized_keys line for the reasoning side's key: `restrict` (no port, agent or X11
# forwarding, no pty) in front of the key and any options it already has. Commands, scp
# and sftp still work; every tunnel is opened by the working side, so none is lost.
function Format-AuthorizedKeyLine {
    param([Parameter(Mandatory)][string]$PublicKey)
    $parts = Split-AuthorizedKeyLine -Line $PublicKey
    if (-not $parts) { throw "不是 SSH 公钥：$PublicKey" }
    # Split on commas outside quotes; drop restrict (put back first) and the options that
    # would re-enable what restrict turns off.
    $permissive = @('restrict', 'port-forwarding', 'pty', 'agent-forwarding', 'x11-forwarding', 'user-rc')
    $kept = [System.Collections.Generic.List[string]]::new()
    foreach ($option in [regex]::Matches($parts.Options, '(?:[^,"]|"(?:\\.|[^"\\])*")+')) {
        if ($option.Value.Trim() -and $permissive -notcontains $option.Value.Trim().ToLowerInvariant()) { $kept.Add($option.Value) }
    }
    return "$((@('restrict') + $kept) -join ',') $($parts.Key)"
}

# authorized_keys content with $PublicKey authorized and restricted: a line for the same key
# (with or without options) is upgraded in place, else the key is appended.
# Returns Lines and Action (added, upgraded or unchanged).
function Update-AuthorizedKeyLines {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines,
        [Parameter(Mandatory)][string]$PublicKey
    )
    $wanted = Split-AuthorizedKeyLine -Line $PublicKey
    if (-not $wanted) { throw "不是 SSH 公钥：$PublicKey" }
    $result = [System.Collections.Generic.List[string]]::new()
    $action = 'added'
    foreach ($line in $Lines) {
        $parts = Split-AuthorizedKeyLine -Line $line
        if ($parts -and $parts.Id -eq $wanted.Id) {
            # Every line for the key: sshd may match any of them.
            $restricted = Format-AuthorizedKeyLine -PublicKey $line.Trim()
            if ($restricted -ne $line.Trim()) { $action = 'upgraded' }
            elseif ($action -eq 'added') { $action = 'unchanged' }
            $result.Add($restricted)
        } else {
            $result.Add($line)
        }
    }
    if ($action -eq 'added') { $result.Add((Format-AuthorizedKeyLine -PublicKey $PublicKey)) }
    return [pscustomobject]@{ Lines = [string[]]$result.ToArray(); Action = $action }
}

# The lines of $Lines that authorize a local-offload key (comment starting with
# local-offload) without restrict, or with an option that turns a restricted feature back
# on: sshd still lets that key forward ports.
function Get-UnrestrictedBridgeKeyLines {
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)
    $permissive = @('port-forwarding', 'pty', 'agent-forwarding', 'x11-forwarding', 'user-rc')
    foreach ($line in $Lines) {
        $parts = Split-AuthorizedKeyLine -Line $line
        if (-not $parts) { continue }
        if ($parts.Key -notmatch '^\S+\s+\S+\s+local-offload') { continue }
        $options = @([regex]::Matches($parts.Options, '(?:[^,"]|"(?:\\.|[^"\\])*")+') |
            ForEach-Object { $_.Value.Trim().ToLowerInvariant() })
        $restricted = ($options -contains 'restrict') -and -not ($options | Where-Object { $permissive -contains $_ })
        if (-not $restricted) { $line.Trim() }
    }
}

# Authorize and restrict each of $PublicKeys in the authorized_keys file $Path (which must
# exist). When it changes a non-empty file, the old one is kept as <file>.bak-<stamp>.
# Returns the backup's path, or $null when nothing was backed up.
function Update-AuthorizedKeysFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string[]]$PublicKeys)
    $content = @(Get-Content -LiteralPath $Path -Encoding utf8)
    $changed = $false
    foreach ($key in $PublicKeys) {
        $update = Update-AuthorizedKeyLines -Lines $content -PublicKey $key
        $label = (Split-AuthorizedKeyLine -Line $key).Key
        $label = "$($label.Substring(0, [Math]::Min(40, $label.Length)))..."
        switch ($update.Action) {
            'unchanged' { Write-Host "公钥已授权（restrict），跳过：$label" }
            'upgraded' { Write-Host "已为现有公钥加上 restrict：$label" }
            default { Write-Host "已追加公钥（restrict）：$label" }
        }
        if ($update.Action -ne 'unchanged') { $changed = $true }
        $content = $update.Lines
    }
    if (-not $changed) { return $null }
    $backup = $null
    if ((Get-Item -LiteralPath $Path).Length -gt 0) {
        $backup = "$Path.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item -LiteralPath $Path -Destination $backup
        Write-Host "原文件已备份：$backup"
    }
    # Rewrite the content of the existing file: its ACL stays as it is.
    $text = ($content -join [Environment]::NewLine) + [Environment]::NewLine
    [System.IO.File]::WriteAllText($Path, $text, [System.Text.UTF8Encoding]::new($false))
    return $backup
}

function Test-AuthorizedKeys {
    Write-Section 'authorized_keys（推理端免密回连工作端）'
    $keyPath = Get-EffectiveAuthorizedKeysPath
    Write-Host "当前用户：$(Get-UserIdentityName)"
    Write-Host "生效文件：$keyPath"

    if ($AuthorizedKeyPath) {
        if (-not (Test-Path -LiteralPath $AuthorizedKeyPath)) {
            throw "找不到公钥文件：$AuthorizedKeyPath"
        }
        $lines = @(Get-Content -LiteralPath $AuthorizedKeyPath -Encoding utf8 |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and -not $_.StartsWith('#') -and $_ -match '^(ssh-|ecdsa-|sk-)' })
        if ($lines.Count -eq 0) { throw "文件中没有可识别的 SSH 公钥：$AuthorizedKeyPath" }

        $directory = Split-Path -Parent $keyPath
        if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
        if (-not (Test-Path -LiteralPath $keyPath)) { New-Item -ItemType File -Path $keyPath -Force | Out-Null }

        [void](Update-AuthorizedKeysFile -Path $keyPath -PublicKeys $lines)
    }

    if (-not (Test-Path -LiteralPath $keyPath)) {
        Write-Check -Name 'authorized_keys' -Ok $false -Detail '文件不存在'
        Write-Host '  添加推理端公钥：'
        Write-Host '    ssh <reasoningHost> "cat ~/.ssh/id_ed25519.pub" > remote-key.pub'
        Write-Host '    pwsh -NoProfile -File .\working\setup-host.ps1 -AuthorizedKeyPath .\remote-key.pub -FixAuthorizedKeysAcl'
        $problems.Add('authorized_keys')
        return $false
    }

    $keyLines = @(Get-Content -LiteralPath $keyPath -Encoding utf8 | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') })
    Write-Check -Name 'authorized_keys' -Ok ($keyLines.Count -gt 0) -Detail "$($keyLines.Count) 个条目"

    # Without -AuthorizedKeyPath nothing is rewritten: report a bridge key that can still
    # forward ports, so an upgrade that never ran does not pass as all green.
    $unrestricted = @(Get-UnrestrictedBridgeKeyLines -Lines $keyLines)
    if ($unrestricted.Count -gt 0) {
        Write-Check -Name 'key restrict' -Ok $false -Detail "$($unrestricted.Count) 个 local-offload 公钥没有 restrict，仍可转发端口"
        Write-Host '  修复（会弹出 UAC）：'
        Write-Host '    ssh <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-ssh-alias.sh --print-pubkey" > "$env:TEMP\local-offload-reasoning.pub"'
        Write-Host '    pwsh -NoProfile -File .\working\setup-host.ps1 -AuthorizedKeyPath "$env:TEMP\local-offload-reasoning.pub" -FixAuthorizedKeysAcl -SkipScheduledTask -Elevate'
        $problems.Add('local-offload 公钥没有 restrict')
    } elseif (@($keyLines | Where-Object { $parts = Split-AuthorizedKeyLine -Line $_; $parts -and $parts.Key -match '^\S+\s+\S+\s+local-offload' }).Count -gt 0) {
        Write-Check -Name 'key restrict' -Ok $true -Detail 'local-offload 公钥不能转发端口'
    }

    if ($keyPath -like '*administrators_authorized_keys') {
        $aclIssues = @(Get-KeyFileAclProblems -Path $keyPath)
        if ($aclIssues.Count -gt 0) {
            if ($FixAuthorizedKeysAcl) {
                if (-not (Test-IsElevated)) { throw '修复 administrators_authorized_keys ACL 需要管理员权限。' }
                Repair-AuthorizedKeysAcl -Path $keyPath
                $aclIssues = @(Get-KeyFileAclProblems -Path $keyPath)
            }
            if ($aclIssues.Count -gt 0) {
                Write-Check -Name 'key ACL' -Ok $false -Detail ($aclIssues -join '; ')
                Write-Host '  修复：pwsh -NoProfile -File .\working\setup-host.ps1 -FixAuthorizedKeysAcl'
                $problems.Add('administrators_authorized_keys ACL')
            } else {
                Write-Check -Name 'key ACL' -Ok $true -Detail '仅 Administrators + SYSTEM'
            }
        } else {
            Write-Check -Name 'key ACL' -Ok $true -Detail '仅 Administrators + SYSTEM'
        }
    }
    return ($keyLines.Count -gt 0)
}

# ---------------------------------------------------------------- 计划任务
function Register-ChromeTask {
    Write-Section "计划任务 $(Get-ScheduledTaskName)"
    $argument = Register-ChromeCdpTask

    $task = Get-ScheduledTask -TaskName (Get-ScheduledTaskName)
    Write-Check -Name '计划任务' -Ok $true -Detail "State=$($task.State)"
    Write-Host "  Action   : conhost.exe $argument"
    Write-Host "  Principal: $($task.Principal.UserId) / LogonType=$($task.Principal.LogonType) / RunLevel=$($task.Principal.RunLevel)"
    Write-Host '  提示：该任务没有触发器，只能由推理端用 schtasks /run 或 run-task.ps1 -Task chrome-start 触发。'
    return $true
}

# ---------------------------------------------------------------- desktop shortcut
function New-BridgeShortcut {
    Write-Section '桌面快捷方式'
    Write-Check -Name 'shortcut' -Ok $true -Detail (New-BridgeShortcutFile)
}

# ---------------------------------------------------------------- main
Write-Host 'LocalOffload Windows 宿主初始化' -ForegroundColor Cyan
Write-Host "用户：$(Get-UserIdentityName)"
Write-Host "提权：$(Test-IsElevated)"
Write-Host "仓库：$(Get-LocalOffloadDir)"

[void](Test-Pwsh7)
[void](Test-OpenSshServer)
[void](Test-Mutagen)
[void](Test-Chrome)
[void](Test-AuthorizedKeys)

if (-not $SkipScheduledTask) {
    try {
        [void](Register-ChromeTask)
    } catch {
        Write-Host "计划任务注册失败：$($_.Exception.Message)" -ForegroundColor Red
        $problems.Add('计划任务 registration')
    }
}

if ($DesktopShortcut) {
    try {
        New-BridgeShortcut
    } catch {
        Write-Host "创建快捷方式失败：$($_.Exception.Message)" -ForegroundColor Red
        $problems.Add('桌面快捷方式')
    }
}

$config = Read-LocalOffloadConfig -Path $ConfigPath -AllowMissing
Write-Section '配置'
if ($config) {
    Write-Check -Name 'config.local.json' -Ok $true -Detail $config.configPath
} else {
    Write-Check -Name 'config.local.json' -Ok $false -Detail '尚未创建（start-bridge.ps1 会引导生成）'
    Write-Host '  复制模板：Copy-Item working\config.example.json working\config.local.json'
}

Write-Section '结果'
if ($problems.Count -eq 0) {
    Write-Host '全部必需组件已就绪。下一步：' -ForegroundColor Green
    Write-Host '  pwsh -NoProfile -File .\working\start-bridge.ps1'
    exit 0
}

Write-Host '以下项目需要处理：' -ForegroundColor Yellow
foreach ($problem in $problems) { Write-Host "  - $problem" }
Write-Host ''
Write-Host '可运行以下命令自动处理缺失组件（需要管理员权限）：'
Write-Host '  pwsh -NoProfile -File .\working\setup-host.ps1 -Install'
exit 1
