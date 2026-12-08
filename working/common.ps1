#Requires -Version 7.0
# Shared helpers for the LocalOffload Windows host scripts.
# Dot-source from a sibling script:  . (Join-Path $PSScriptRoot 'common.ps1')

Set-StrictMode -Version Latest

$script:LocalOffloadDir = $PSScriptRoot
$script:ScheduledTaskName = 'LocalOffload-ChromeCDP'

function Initialize-Utf8Console {
    try {
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        [Console]::OutputEncoding = $utf8
        [Console]::InputEncoding = $utf8
        $global:OutputEncoding = $utf8
        if ($PSVersionTable.PSVersion.Major -ge 7) {
            $PSStyle.OutputRendering = 'PlainText'
        }
    } catch {
        # Some non-interactive hosts reject console encoding changes; harmless.
    }
}

function Get-LocalOffloadDir { return $script:LocalOffloadDir }

# Before the working/reasoning rename this folder was called local\. git moves the tracked
# files on pull but leaves the ignored ones (config.local.json, .state\, *.log) behind, so
# move them here. Files a running process still holds open (ssh-tunnel.log, vite.log) stay
# and are retried on the next run; the old folder is removed once it is empty.
function Move-LegacyLocalFiles {
    $legacy = Join-Path (Split-Path -Parent $script:LocalOffloadDir) 'local'
    if (-not (Test-Path -LiteralPath $legacy -PathType Container)) { return }
    $moved = New-Object System.Collections.Generic.List[string]
    foreach ($item in @(Get-ChildItem -LiteralPath $legacy -Force -ErrorAction SilentlyContinue)) {
        $target = Join-Path $script:LocalOffloadDir $item.Name
        try {
            if ($item.PSIsContainer) {
                if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
                foreach ($child in @(Get-ChildItem -LiteralPath $item.FullName -Force)) {
                    $childTarget = Join-Path $target $child.Name
                    if (-not (Test-Path -LiteralPath $childTarget)) { Move-Item -LiteralPath $child.FullName -Destination $childTarget -ErrorAction Stop }
                }
                if (-not @(Get-ChildItem -LiteralPath $item.FullName -Force)) { Remove-Item -LiteralPath $item.FullName -Force }
            } elseif (-not (Test-Path -LiteralPath $target)) {
                Move-Item -LiteralPath $item.FullName -Destination $target -ErrorAction Stop
            } elseif ($item.Extension -eq '.log') {
                Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop   # a newer log already exists here
            }
            $moved.Add($item.Name)
        } catch { }
    }
    if (-not @(Get-ChildItem -LiteralPath $legacy -Force -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $legacy -Force -ErrorAction SilentlyContinue
    }
    if ($moved.Count -gt 0) { Write-Host "local-offload: moved $($moved -join ', ') from local\ to working\ (folder renamed)" }
}
Move-LegacyLocalFiles
function Get-ScheduledTaskName { return $script:ScheduledTaskName }

function Get-UserIdentityName {
    return [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
}

function Test-IsElevated {
    $principal = [System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-IsAdministratorGroupMember {
    # Unlike Test-IsElevated, this also works with a UAC-filtered token.
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $adminSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    foreach ($group in $identity.Groups) {
        if ($group.Value -eq $adminSid.Value) { return $true }
    }
    return $false
}

function Write-LogLine {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [string]$LogPath
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    switch ($Level) {
        'WARN' { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
    if ($LogPath) {
        try { Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8 } catch { }
    }
}

function Get-ConfigProperty {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    if ($property.Value -is [string] -and [string]::IsNullOrWhiteSpace($property.Value)) { return $Default }
    return $property.Value
}

function Read-LocalOffloadConfig {
    [CmdletBinding()]
    param(
        [string]$Path,
        [switch]$AllowMissing
    )
    if (-not $Path) { $Path = Join-Path (Get-LocalOffloadDir) 'config.local.json' }
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($AllowMissing) { return $null }
        throw "找不到配置文件：$Path`n请复制 working/config.example.json 为 working/config.local.json 并填写，或运行 working/start-bridge.ps1 按提示生成。"
    }
    $fullPath = (Resolve-Path -LiteralPath $Path).Path
    try {
        $raw = Get-Content -LiteralPath $fullPath -Raw -Encoding utf8 | ConvertFrom-Json
    } catch {
        throw "配置文件不是合法 JSON：$fullPath`n$($_.Exception.Message)"
    }
    return [pscustomobject]@{
        configPath        = $fullPath
        configDir         = Split-Path -Parent $fullPath
        # Keys before the working/reasoning rename: remoteHost, remoteProjectPath, localProjectPath.
        reasoningHost        = [string](Get-ConfigProperty $raw 'reasoningHost' (Get-ConfigProperty $raw 'remoteHost' ''))
        reasoningProjectPath = [string](Get-ConfigProperty $raw 'reasoningProjectPath' (Get-ConfigProperty $raw 'remoteProjectPath' ''))
        workingProjectPath   = [string](Get-ConfigProperty $raw 'workingProjectPath' (Get-ConfigProperty $raw 'localProjectPath' ''))
        sshReversePort    = [int](Get-ConfigProperty $raw 'sshReversePort' 2222)
        cdpPort           = [int](Get-ConfigProperty $raw 'cdpPort' 9222)
        devServerPort     = [int](Get-ConfigProperty $raw 'devServerPort' 5173)
        chromePath        = [string](Get-ConfigProperty $raw 'chromePath' '')
        chromeProfileDir  = [string](Get-ConfigProperty $raw 'chromeProfileDir' 'C:\Temp\chrome-remote-dev')
        tasks             = Get-ConfigProperty $raw 'tasks' ([pscustomobject]@{})
    }
}

function Assert-BridgeConfig {
    param([Parameter(Mandatory)]$Config)
    $missing = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($Config.reasoningHost)) { $missing.Add('reasoningHost') }
    if ([string]::IsNullOrWhiteSpace($Config.reasoningProjectPath)) { $missing.Add('reasoningProjectPath') }
    if ([string]::IsNullOrWhiteSpace($Config.workingProjectPath)) { $missing.Add('workingProjectPath') }
    if ($missing.Count -gt 0) {
        throw "配置缺少字段：$($missing -join ', ')（$($Config.configPath)）"
    }
    if (-not (Test-Path -LiteralPath $Config.workingProjectPath)) {
        throw "工作端项目目录不存在：$($Config.workingProjectPath)"
    }
}

function Get-TaskDefinition {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Name
    )
    $property = $Config.tasks.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $value = $property.Value
    if ($value -is [string]) {
        return [pscustomobject]@{ command = $value; cwd = $null }
    }
    if ($value -is [System.Management.Automation.PSCustomObject]) {
        return [pscustomobject]@{
            command = [string](Get-ConfigProperty $value 'command' '')
            cwd     = [string](Get-ConfigProperty $value 'cwd' '')
        }
    }
    return $null
}

function Find-ChromeExecutable {
    param([string]$ConfiguredPath)
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredPath)) {
        $expanded = [Environment]::ExpandEnvironmentVariables($ConfiguredPath)
        if (Test-Path -LiteralPath $expanded) { return (Resolve-Path -LiteralPath $expanded).Path }
        return $null
    }
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:ProgramFiles) { $candidates.Add((Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe')) }
    if (${env:ProgramFiles(x86)}) { $candidates.Add((Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe')) }
    if ($env:LOCALAPPDATA) { $candidates.Add((Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')) }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return (Resolve-Path -LiteralPath $candidate).Path }
    }
    foreach ($registryPath in @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe')) {
        try {
            $value = (Get-ItemProperty -LiteralPath $registryPath -ErrorAction Stop).'(default)'
            if ($value -and (Test-Path -LiteralPath $value)) { return $value }
        } catch { }
    }
    return $null
}

function Resolve-ChromeProfileDir {
    param([string]$Configured)
    $value = if ([string]::IsNullOrWhiteSpace($Configured)) { 'C:\Temp\chrome-remote-dev' } else { $Configured }
    $value = [Environment]::ExpandEnvironmentVariables($value)
    if (-not [System.IO.Path]::IsPathRooted($value)) {
        $value = Join-Path (Get-LocalOffloadDir) $value
    }
    return [System.IO.Path]::GetFullPath($value)
}

function Get-CdpVersion {
    param([int]$Port = 9222)
    try {
        $response = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 2 -ErrorAction Stop
        if ($response -and $response.webSocketDebuggerUrl) { return $response }
    } catch { }
    return $null
}

function Wait-CdpReady {
    param([int]$Port = 9222, [int]$TimeoutSec = 10)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $version = Get-CdpVersion -Port $Port
        if ($version) { return $version }
        Start-Sleep -Milliseconds 300
    }
    return $null
}

function Write-CdpSummary {
    param($Version, [int]$Port)
    Write-Host "CDP endpoint : http://127.0.0.1:$Port/json/version"
    Write-Host "Browser      : $($Version.Browser)"
    Write-Host "WebSocket    : $($Version.webSocketDebuggerUrl)"
}

function Get-ChromeProcessesForProfile {
    param([Parameter(Mandatory)][string]$ProfileDir)
    $needle = [System.IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $result = New-Object System.Collections.Generic.List[object]
    $processes = Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue
    foreach ($process in $processes) {
        $commandLine = $process.CommandLine
        if ([string]::IsNullOrWhiteSpace($commandLine)) { continue }
        if ($commandLine -match '--user-data-dir=(?:"(?<quoted>[^"]+)"|(?<plain>[^\s]+))') {
            $value = if ($Matches['quoted']) { $Matches['quoted'] } else { $Matches['plain'] }
            try { $value = [System.IO.Path]::GetFullPath($value).TrimEnd('\') } catch { continue }
            if ($value.Equals($needle, [StringComparison]::OrdinalIgnoreCase)) { $result.Add($process) }
        }
    }
    return $result
}

function Get-ProcessCommandLine {
    param([Parameter(Mandatory)][int]$ProcessId)
    try {
        return (Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction Stop).CommandLine
    } catch {
        return $null
    }
}

function Stop-ProcessTree {
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [int]$WaitMilliseconds = 5000
    )
    $allProcesses = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Select-Object ProcessId, ParentProcessId)
    $childrenByParent = @{}
    foreach ($process in $allProcesses) {
        $parentId = [int]$process.ParentProcessId
        if (-not $childrenByParent.ContainsKey($parentId)) {
            $childrenByParent[$parentId] = New-Object System.Collections.Generic.List[int]
        }
        $childrenByParent[$parentId].Add([int]$process.ProcessId)
    }
    $targets = New-Object System.Collections.Generic.List[int]
    $queue = New-Object System.Collections.Generic.Queue[int]
    $seen = New-Object 'System.Collections.Generic.HashSet[int]'
    $queue.Enqueue($ProcessId)
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        if (-not $seen.Add($current)) { continue }
        $targets.Add($current)
        if ($childrenByParent.ContainsKey($current)) {
            foreach ($childId in $childrenByParent[$current]) { $queue.Enqueue($childId) }
        }
    }
    # Children first, then the root process.
    for ($index = $targets.Count - 1; $index -ge 0; $index--) {
        try { Stop-Process -Id $targets[$index] -Force -ErrorAction Stop } catch { }
    }
    $deadline = (Get-Date).AddMilliseconds($WaitMilliseconds)
    while ((Get-Date) -lt $deadline) {
        $alive = @($targets | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        if ($alive.Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return (@($targets | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue }).Count -eq 0)
}

function Test-TcpPort {
    param(
        [Parameter(Mandatory)][int]$Port,
        [string]$Address = '127.0.0.1',
        [int]$TimeoutMilliseconds = 500
    )
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $async = $client.BeginConnect($Address, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMilliseconds)) { return $false }
        $client.EndConnect($async)
        return $true
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-PortListener {
    param([Parameter(Mandatory)][int]$Port)
    return @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
}

function Get-StateDirectory {
    $directory = Join-Path (Get-LocalOffloadDir) '.state'
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    return $directory
}

function Read-StateJson {
    param([Parameter(Mandatory)][string]$Name)
    $path = Join-Path (Get-StateDirectory) $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { $value = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json } catch { return $null }
    # State written before the working/reasoning rename (a tunnel still running from then)
    # uses the old field names; expose them under the new ones too.
    if ($value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($pair in @(@('remoteHost', 'reasoningHost'), @('remoteProjectPath', 'reasoningProjectPath'), @('localProjectPath', 'workingProjectPath'))) {
            $legacy = $value.PSObject.Properties[$pair[0]]
            if ($legacy -and -not $value.PSObject.Properties[$pair[1]]) {
                $value | Add-Member -NotePropertyName $pair[1] -NotePropertyValue $legacy.Value
            }
        }
    }
    return $value
}

function Write-StateJson {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value
    )
    $path = Join-Path (Get-StateDirectory) $Name
    $json = $Value | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
    return $path
}

function Remove-StateJson {
    param([Parameter(Mandatory)][string]$Name)
    $path = Join-Path (Get-StateDirectory) $Name
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}

function Get-PwshExecutable {
    # 优先使用当前解释器自身（便携版/MSI 版），避免 Store 版 App Execution Alias
    # 在 sshd / Session 0 环境下报 Access denied。
    if ($PSHOME -and $PSHOME -notmatch '\\WindowsApps\\') {
        $self = Join-Path $PSHOME 'pwsh.exe'
        if (Test-Path -LiteralPath $self) { return $self }
    }
    $command = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $candidate = Join-Path $PSHOME 'pwsh.exe'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    throw 'pwsh (PowerShell 7+) 未找到，请先安装 PowerShell 7。'
}

function Sync-SessionPath {
    # setup-host.ps1 -Install 改的是注册表里的 PATH；已经打开的终端（包括 agent 的
    # shell）看不到。把注册表里有、当前进程没有的目录补到当前进程。
    $current = @($env:Path -split ';' | Where-Object { $_ })
    $added = $false
    foreach ($scope in 'Machine', 'User') {
        foreach ($entry in @([Environment]::GetEnvironmentVariable('Path', $scope) -split ';' | Where-Object { $_ })) {
            $expanded = [Environment]::ExpandEnvironmentVariables($entry)
            if ($current -notcontains $expanded) {
                $current += $expanded
                $added = $true
            }
        }
    }
    if ($added) { $env:Path = $current -join ';' }
}

function Get-MutagenExecutable {
    Sync-SessionPath
    $command = Get-Command mutagen -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    # setup-host.ps1 的默认安装位置，PATH 还没生效时也能找到。
    $root = Join-Path $env:LOCALAPPDATA 'Mutagen\bin'
    if (Test-Path -LiteralPath $root) {
        $exe = Get-ChildItem -LiteralPath $root -Recurse -Filter 'mutagen.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($exe) { return $exe.FullName }
    }
    return $null
}

function Invoke-SshCapture {
    # 有界的一次性 ssh：BatchMode、-n、超时后结束进程。给了 Sentinel 时，读到该行
    # 就算成功并返回，不再等 ssh.exe 自己退出（某些会话里它在远端命令结束后不退出）。
    param(
        [Parameter(Mandatory)][string]$ReasoningHost,
        [Parameter(Mandatory)][string]$Command,
        [string]$Sentinel,
        [int]$TimeoutSec = 20
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-Command ssh -ErrorAction Stop).Source)
    foreach ($argument in @('-n', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', $ReasoningHost, $Command)) {
        $psi.ArgumentList.Add($argument)
    }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $process = [System.Diagnostics.Process]::Start($psi)
    $errorTask = $process.StandardError.ReadToEndAsync()
    $output = New-Object System.Text.StringBuilder
    $sawSentinel = $false
    $timedOut = $false
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    try {
        while ($true) {
            $remaining = [int]($deadline - (Get-Date)).TotalMilliseconds
            if ($remaining -le 0) { $timedOut = $true; break }
            $lineTask = $process.StandardOutput.ReadLineAsync()
            if (-not $lineTask.Wait($remaining)) { $timedOut = $true; break }
            $line = $lineTask.Result
            if ($null -eq $line) { break }
            [void]$output.AppendLine($line.TrimEnd("`r"))
            if ($Sentinel -and $line.Trim() -eq $Sentinel) { $sawSentinel = $true; break }
        }
        if (-not $process.WaitForExit(1500)) {
            try { $process.Kill($true) } catch { }
            [void]$process.WaitForExit(2000)
        }
        $stderr = if ($errorTask.Wait(1000)) { $errorTask.Result } else { '' }
        $exitCode = if ($process.HasExited) { $process.ExitCode } else { -1 }
    } finally {
        $process.Dispose()
    }
    $ok = if ($Sentinel) { $sawSentinel } else { -not $timedOut -and $exitCode -eq 0 }
    return [pscustomobject]@{
        Ok       = $ok
        ExitCode = $exitCode
        TimedOut = $timedOut -and -not $sawSentinel
        Output   = $output.ToString()
        Error    = [string]$stderr
    }
}

function Get-PwshWmiExecutable {
    # WMI Win32_Process.Create 无法启动 WindowsApps 的 pwsh 执行别名（返回 8），
    # 必须使用 $PSHOME 下的真实可执行文件。
    $candidate = Join-Path $PSHOME 'pwsh.exe'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    return (Get-PwshExecutable)
}

function Show-LogTail {
    param([string]$Path, [int]$Lines = 30)
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Host "（日志不存在：$Path）"
        return
    }
    Write-Host "----- $Path (last $Lines lines) -----"
    Get-Content -LiteralPath $Path -Tail $Lines -Encoding utf8 | Out-Host
    Write-Host '-----'
}

function Get-MutagenSessionName {
    param([Parameter(Mandatory)][string]$WorkingProjectPath)
    $normalized = [System.IO.Path]::GetFullPath($WorkingProjectPath).TrimEnd('\').ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = [System.BitConverter]::ToString(
            $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($normalized))
        ).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
    return 'local-offload-' + $hash.Substring(0, 8)
}

# Register (or re-register) the scheduled task that starts the debug Chrome in the user's
# desktop session. Used by setup-host.ps1 and by run-task.ps1 -Task host-repair.
# Returns the action's argument line.
function Register-ChromeCdpTask {
    $pwshPath = Get-PwshExecutable
    $cdpScript = Join-Path (Get-LocalOffloadDir) 'chrome-cdp.ps1'
    if (-not (Test-Path -LiteralPath $cdpScript)) { throw "找不到 chrome-cdp.ps1：$cdpScript" }

    # conhost --headless: no console window at all. `pwsh -WindowStyle Hidden` still opens one
    # (a Windows Terminal window when that is the default terminal) and hides it ~0.3 s later,
    # which takes keyboard focus away from whatever the user is typing in.
    $argument = "--headless `"$pwshPath`" -NoProfile -NonInteractive -File `"$cdpScript`" -Action start"
    $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\conhost.exe') -Argument $argument -WorkingDirectory (Get-LocalOffloadDir)
    # Interactive 登录类型：只在当前用户真实桌面会话中运行，避免 Session 0 失去 GPU。
    $principal = New-ScheduledTaskPrincipal -UserId (Get-UserIdentityName) -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew

    try {
        Register-ScheduledTask -TaskName (Get-ScheduledTaskName) -Action $action -Principal $principal `
            -Settings $settings -Description 'LocalOffload: 在交互式桌面会话中启动带 CDP 的独立调试 Chrome（保留 GPU/WebGL 加速）。' `
            -Force | Out-Null
    } catch {
        throw "注册计划任务失败：$($_.Exception.Message)`n请尝试以管理员身份运行，或手动创建任务（仅当用户登录时运行）。"
    }
    return $argument
}

# Create (or overwrite) the desktop shortcut "local-offload bridge" that runs
# start-bridge.cmd from this checkout. Returns the .lnk path.
function New-BridgeShortcutFile {
    $target = Join-Path (Get-LocalOffloadDir) 'start-bridge.cmd'
    if (-not (Test-Path -LiteralPath $target)) { throw "找不到 $target" }
    $path = Join-Path ([Environment]::GetFolderPath('Desktop')) 'local-offload bridge.lnk'
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($path)
    $link.TargetPath = $target
    $link.WorkingDirectory = Get-LocalOffloadDir
    $link.Description = 'Start the local-offload bridge (sync, tunnel, GPU Chrome)'
    $link.IconLocation = "$env:SystemRoot\System32\imageres.dll,170"
    $link.Save()
    return $path
}
