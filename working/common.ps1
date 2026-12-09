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
            } else {
                continue  # the same name already exists here: left in place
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
    # Keys before the working/reasoning rename: remoteHost, remoteProjectPath, localProjectPath.
    $legacyReasoning = [string](Get-ConfigProperty $raw 'reasoningProjectPath' (Get-ConfigProperty $raw 'remoteProjectPath' ''))
    $legacyWorking = [string](Get-ConfigProperty $raw 'workingProjectPath' (Get-ConfigProperty $raw 'localProjectPath' ''))
    $projects = New-Object System.Collections.Generic.List[object]
    foreach ($entry in @(Get-ConfigProperty $raw 'projects' @())) {
        if ($null -eq $entry) { continue }
        $workingPath = [string](Get-ConfigProperty $entry 'workingPath' '')
        $reasoningPath = [string](Get-ConfigProperty $entry 'reasoningPath' '')
        if (-not $workingPath -or -not $reasoningPath) { continue }
        $name = [string](Get-ConfigProperty $entry 'name' (Split-Path -Leaf $workingPath.TrimEnd('\')))
        $projects.Add((New-ProjectEntry $name $workingPath $reasoningPath ([int](Get-ConfigProperty $entry 'devServerPort' 0)) (Get-ConfigProperty $entry 'tasks' $null)))
    }
    if ($projects.Count -eq 0 -and $legacyWorking -and $legacyReasoning) {
        # Single-project config from before the project list: it becomes the first project.
        $projects.Add((New-ProjectEntry (Split-Path -Leaf $legacyWorking.TrimEnd('\')) $legacyWorking $legacyReasoning 0 $null))
    }
    $first = if ($projects.Count -gt 0) { $projects[0] } else { $null }
    $workingDevRoot = [string](Get-ConfigProperty $raw 'workingDevRoot' '')
    if (-not $workingDevRoot -and $first) { $workingDevRoot = Split-Path -Parent $first.workingPath.TrimEnd('\') }
    $reasoningDevRoot = [string](Get-ConfigProperty $raw 'reasoningDevRoot' '')
    if (-not $reasoningDevRoot -and $first) { $reasoningDevRoot = ($first.reasoningPath.TrimEnd('/') -replace '/[^/]+$', '') }
    $globalTasks = Get-ConfigProperty $raw 'tasks' ([pscustomobject]@{})
    $devServerPort = [int](Get-ConfigProperty $raw 'devServerPort' 5173)
    return [pscustomobject]@{
        configPath           = $fullPath
        configDir            = Split-Path -Parent $fullPath
        reasoningHost        = [string](Get-ConfigProperty $raw 'reasoningHost' (Get-ConfigProperty $raw 'remoteHost' ''))
        workingDevRoot       = $workingDevRoot
        reasoningDevRoot     = $reasoningDevRoot
        projects             = $projects
        # The active project (Use-ConfigProject); the first project until one is chosen.
        project              = if ($first) { $first.name } else { '' }
        reasoningProjectPath = if ($first) { $first.reasoningPath } else { '' }
        workingProjectPath   = if ($first) { $first.workingPath } else { '' }
        sshReversePort       = [int](Get-ConfigProperty $raw 'sshReversePort' 2222)
        cdpPort              = [int](Get-ConfigProperty $raw 'cdpPort' 9222)
        globalDevServerPort  = $devServerPort
        devServerPort        = if ($first -and $first.devServerPort) { $first.devServerPort } else { $devServerPort }
        chromePath           = [string](Get-ConfigProperty $raw 'chromePath' '')
        chromeProfileDir     = [string](Get-ConfigProperty $raw 'chromeProfileDir' 'C:\Temp\chrome-remote-dev')
        # Hours without an SSH session or CDP client before the watchdog stops the bridge; 0 = never.
        tunnelIdleHours      = [int](Get-ConfigProperty $raw 'tunnelIdleHours' 0)
        # User extensions live outside this checkout (docs/extending.md).
        extensionsPath       = [Environment]::ExpandEnvironmentVariables([string](Get-ConfigProperty $raw 'extensionsPath' (Join-Path $env:USERPROFILE '.local-offload\extensions')))
        globalTasks          = $globalTasks
        tasks                = Merge-TaskTables $globalTasks $(if ($first) { $first.tasks } else { $null })
    }
}

function New-ProjectEntry {
    param([string]$Name, [string]$WorkingPath, [string]$ReasoningPath, [int]$DevServerPort = 0, $Tasks = $null)
    return [pscustomobject]@{
        name          = $Name
        workingPath   = $WorkingPath.TrimEnd('\')
        reasoningPath = $(if ($ReasoningPath -eq '/') { '/' } else { $ReasoningPath.TrimEnd('/') })
        devServerPort = $DevServerPort
        tasks         = $Tasks
    }
}

function Merge-TaskTables {
    param($Global, $Project)
    $merged = [ordered]@{}
    foreach ($table in @($Global, $Project)) {
        if ($null -eq $table) { continue }
        foreach ($property in $table.PSObject.Properties) { $merged[$property.Name] = $property.Value }
    }
    return [pscustomobject]$merged
}

# The project whose reasoningPath contains $ReasoningPath (longest match), or the one named
# $Name. $null when none matches.
function Select-ConfigProject {
    param([Parameter(Mandatory)]$Config, [string]$Name, [string]$ReasoningPath)
    if ($Name) {
        return ($Config.projects | Where-Object { $_.name -eq $Name } | Select-Object -First 1)
    }
    if ($ReasoningPath) {
        $path = $ReasoningPath.TrimEnd('/')
        $best = $null
        foreach ($project in $Config.projects) {
            $root = $project.reasoningPath
            if ($path -eq $root -or $path.StartsWith("$root/", [StringComparison]::Ordinal)) {
                if (-not $best -or $root.Length -gt $best.reasoningPath.Length) { $best = $project }
            }
        }
        return $best
    }
    return $null
}

# Make $Project the active one: paths, dev server port and task table follow it.
function Use-ConfigProject {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Project)
    $Config.project = $Project.name
    $Config.workingProjectPath = $Project.workingPath
    $Config.reasoningProjectPath = $Project.reasoningPath
    $Config.devServerPort = if ($Project.devServerPort) { $Project.devServerPort } else { $Config.globalDevServerPort }
    $Config.tasks = Merge-TaskTables $Config.globalTasks $Project.tasks
}

# Write the project list (and dev roots) back to config.local.json, keeping every other
# field. The single-project keys from before the list are dropped once it exists.
function Save-ConfigProjects {
    param([Parameter(Mandatory)]$Config)
    $raw = Get-Content -LiteralPath $Config.configPath -Raw -Encoding utf8 | ConvertFrom-Json
    $list = @(foreach ($project in $Config.projects) {
            $entry = [ordered]@{ name = $project.name; workingPath = $project.workingPath; reasoningPath = $project.reasoningPath }
            if ($project.devServerPort) { $entry.devServerPort = $project.devServerPort }
            if ($null -ne $project.tasks) { $entry.tasks = $project.tasks }
            [pscustomobject]$entry
        })
    foreach ($legacy in 'reasoningProjectPath', 'workingProjectPath', 'remoteProjectPath', 'localProjectPath') {
        $raw.PSObject.Properties.Remove($legacy)
    }
    foreach ($pair in @(@('workingDevRoot', $Config.workingDevRoot), @('reasoningDevRoot', $Config.reasoningDevRoot), @('projects', $list))) {
        if ($raw.PSObject.Properties[$pair[0]]) { $raw.($pair[0]) = $pair[1] }
        else { $raw | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1] }
    }
    $json = ConvertTo-Json -InputObject $raw -Depth 10
    [System.IO.File]::WriteAllText($Config.configPath, $json + "`n", [System.Text.UTF8Encoding]::new($false))
}

function Assert-BridgeConfig {
    param([Parameter(Mandatory)]$Config)
    if ([string]::IsNullOrWhiteSpace($Config.reasoningHost)) {
        throw "配置缺少字段：reasoningHost（$($Config.configPath)）"
    }
    if ($Config.projects.Count -eq 0) {
        Write-Host "配置里还没有项目（只建隧道，不同步）。在推理端的项目目录里运行 reasoning/pair.sh 配对。" -ForegroundColor Yellow
    }
    foreach ($project in $Config.projects) {
        if (-not (Test-Path -LiteralPath $project.workingPath)) {
            throw "工作端项目目录不存在：$($project.workingPath)（项目 $($project.name)）"
        }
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

# Start a PowerShell command detached from the caller: through WMI (Win32_Process.Create),
# so it survives the SSH session (or the start-bridge.cmd window) that started it, with the
# user's PATH and profile variables (a WMI process inherits WmiPrvSE's environment). Output
# is appended to $LogPath by the launcher itself.
# The process lands in the caller's session: from SSH that is session 0, where nothing is
# seen, but from start-bridge.cmd it is the user's desktop, where a bare pwsh opened a
# console window that stayed until the command ended (for ssh -N: never). So pwsh runs
# under `conhost --headless`, which hosts the console with no window in any session, as
# the Chrome scheduled task does. Returns that conhost's PID (the root of the tree, ends
# when pwsh ends: Stop-ProcessTree and Get-TrackedProcess work on it), 0 on failure.
function Start-DetachedCommand {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$LogPath
    )
    $launcherPath = Join-Path (Get-StateDirectory) "$Name.ps1"
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $envPairs = [ordered]@{
        Path         = (@($machinePath, $userPath) | Where-Object { $_ }) -join ';'
        USERPROFILE  = $env:USERPROFILE
        HOME         = $env:USERPROFILE
        APPDATA      = $env:APPDATA
        LOCALAPPDATA = $env:LOCALAPPDATA
        TEMP         = $env:TEMP
        TMP          = $env:TEMP
    }
    $envBlock = (@(foreach ($key in $envPairs.Keys) {
                "`$env:$key = '$(([string]$envPairs[$key]).Replace("'", "''"))'"
            }) -join "`r`n")
    $launcher = @"
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new(`$false)
`$OutputEncoding = [System.Text.UTF8Encoding]::new(`$false)
$envBlock
Set-Location -LiteralPath '$($WorkingDirectory.Replace("'", "''"))'
& {
$Command
} *>> '$($LogPath.Replace("'", "''"))'
`$ok = `$?
if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
if (-not `$ok) { exit 1 }
exit 0
"@
    [System.IO.File]::WriteAllText($launcherPath, $launcher, [System.Text.UTF8Encoding]::new($false))
    Add-Content -LiteralPath $LogPath -Encoding utf8 -Value "`n===== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ${Name}: $Command ====="
    $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine      = "`"$(Join-Path $env:SystemRoot 'System32\conhost.exe')`" --headless `"$(Get-PwshWmiExecutable)`" -NoProfile -NonInteractive -File `"$launcherPath`""
        CurrentDirectory = $WorkingDirectory
    }
    if ($result.ReturnValue -ne 0 -or -not $result.ProcessId) {
        Write-Host "Win32_Process.Create 失败（ReturnValue=$($result.ReturnValue)）。"
        return 0
    }
    return [int]$result.ProcessId
}

# A process recorded in a state file, if it is still the same process (PID reuse after a
# reboot is caught by comparing start times).
function Get-TrackedProcess {
    param($State)
    if (-not $State -or -not $State.pid) { return $null }
    $process = Get-Process -Id ([int]$State.pid) -ErrorAction SilentlyContinue
    if (-not $process) { return $null }
    try {
        $recorded = [datetime]::Parse([string]$State.startedAt)
        if ([Math]::Abs(($process.StartTime - $recorded).TotalSeconds) -gt 10) { return $null }
    } catch {
        return $null
    }
    return $process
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

# Create or resume the Mutagen session of one project and wait until it watches. Works from
# the SSH session too: the daemon (started in the desktop session) makes the connection.
# -SyncMode two-way-safe reports conflicts instead of resolving them (first pairing).
function Ensure-ProjectSync {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Project, [string]$SyncMode = 'two-way-resolved',
        # From the SSH session (pairing) the folder already exists, and ssh.exe can hang there.
        [switch]$SkipRemoteMkdir)

    $mutagen = Get-MutagenExecutable
    if (-not $mutagen) {
        throw 'Mutagen 未安装。请运行 working/setup-host.ps1 -Install，或参考 https://github.com/mutagen-io/mutagen/releases'
    }
    $session = Get-MutagenSessionName -WorkingProjectPath $Project.workingPath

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
        $remotePath = $Project.reasoningPath.Replace("'", "'\''")
        if (-not $SkipRemoteMkdir) {
            Write-Host "确保推理端目录存在：$($Config.reasoningHost):$($Project.reasoningPath)"
            & ssh -n -o BatchMode=yes -o ConnectTimeout=10 $Config.reasoningHost "mkdir -p -- '$remotePath'" 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) {
                Write-Host '警告：无法预先创建推理端目录（Mutagen 可能仍会尝试创建）。' -ForegroundColor Yellow
            }
        }

        Write-Host "创建 Mutagen 双向同步会话：$session（项目 $($Project.name)，$SyncMode）"
        $arguments = @(
            'sync', 'create',
            '--name', $session,
            "--sync-mode=$SyncMode",
            '--ignore=node_modules',
            '--ignore=.git',
            '--ignore=dist',
            '--ignore=.claude',
            $Project.workingPath,
            "$($Config.reasoningHost):$($Project.reasoningPath)"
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

# ---------------------------------------------------------------- extensions
# A tool that needs ports of its own (the backend of an MCP server, say) is described by an
# extension.json in a folder under extensionsPath, outside this checkout, so updating the
# skill never touches it. Its forwards ride a second SSH tunnel, so adding or reloading an
# extension never drops the main tunnel (which carries the reasoning side's own SSH calls).
# Contract: docs/extending.md.
$script:ExtensionSchema = 1

function Get-Extensions {
    param([Parameter(Mandatory)]$Config)
    $list = New-Object System.Collections.Generic.List[object]
    $root = $Config.extensionsPath
    if (-not $root -or -not (Test-Path -LiteralPath $root -PathType Container)) { return , $list }
    $reserved = @{}
    $reserved[[int]$Config.sshReversePort] = 'the main tunnel (sshReversePort)'
    $reserved[[int]$Config.cdpPort] = 'the main tunnel (cdpPort)'
    $taken = @{}
    foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory | Sort-Object Name)) {
        $manifest = Join-Path $dir.FullName 'extension.json'
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { continue }
        $ext = [pscustomobject]@{
            name = $dir.Name; dir = $dir.FullName; description = ''; enabled = $true
            forwards = @(); healthPort = 0; start = $null; stop = $null; error = ''
        }
        try {
            $raw = Get-Content -LiteralPath $manifest -Raw -Encoding utf8 | ConvertFrom-Json
            $schema = [int](Get-ConfigProperty $raw 'schema' 0)
            if ($schema -ne $script:ExtensionSchema) {
                throw "schema $schema is not supported (this version reads schema $($script:ExtensionSchema))"
            }
            $ext.name = [string](Get-ConfigProperty $raw 'name' $dir.Name)
            if ($ext.name -notmatch '^[A-Za-z0-9._-]+$') { throw "name '$($ext.name)': use letters, digits, '.', '_' and '-' only" }
            $ext.description = [string](Get-ConfigProperty $raw 'description' '')
            $ext.enabled = [bool](Get-ConfigProperty $raw 'enabled' $true)
            $forwards = foreach ($entry in @(Get-ConfigProperty $raw 'forwards' @())) {
                $port = [int](Get-ConfigProperty $entry 'port' 0)
                $forward = [pscustomobject]@{
                    reasoningPort = [int](Get-ConfigProperty $entry 'reasoningPort' $port)
                    workingHost   = [string](Get-ConfigProperty $entry 'workingHost' '127.0.0.1')
                    workingPort   = [int](Get-ConfigProperty $entry 'workingPort' $port)
                }
                if ($forward.reasoningPort -lt 1024 -or $forward.reasoningPort -gt 65535) { throw "reasoningPort $($forward.reasoningPort): use 1024-65535" }
                if ($forward.workingPort -lt 1 -or $forward.workingPort -gt 65535) { throw "workingPort $($forward.workingPort) is not a port" }
                if ($forward.workingHost -notmatch '^[A-Za-z0-9.-]+$') { throw "workingHost '$($forward.workingHost)' is not a host name" }
                if ($reserved.ContainsKey($forward.reasoningPort)) { throw "reasoningPort $($forward.reasoningPort) is used by $($reserved[$forward.reasoningPort])" }
                $forward
            }
            $ext.forwards = @($forwards)
            $health = Get-ConfigProperty $raw 'health' $null
            $ext.healthPort = [int](Get-ConfigProperty $health 'port' 0)
            if (-not $ext.healthPort -and $ext.forwards.Count -and $ext.forwards[0].workingHost -in '127.0.0.1', 'localhost') {
                $ext.healthPort = $ext.forwards[0].workingPort
            }
            foreach ($kind in 'start', 'stop') {
                $value = Get-ConfigProperty $raw $kind $null
                if ($null -eq $value) { continue }
                $spec = if ($value -is [string]) { [pscustomobject]@{ command = $value } } else { $value }
                $command = [string](Get-ConfigProperty $spec 'command' '')
                if (-not $command) { throw "$kind needs a command" }
                $cwd = [string](Get-ConfigProperty $spec 'cwd' '')
                if ($cwd -and -not [System.IO.Path]::IsPathRooted($cwd)) { $cwd = Join-Path $dir.FullName $cwd }
                $ext.$kind = [pscustomobject]@{
                    command = $command
                    cwd     = $(if ($cwd) { $cwd } else { $dir.FullName })
                    waitSec = [int](Get-ConfigProperty $spec 'waitSec' 30)
                }
            }
        } catch {
            $ext.error = $_.Exception.Message
        }
        if ($ext.enabled -and -not $ext.error) {
            foreach ($forward in $ext.forwards) {
                if ($taken.ContainsKey($forward.reasoningPort)) {
                    $ext.error = "reasoningPort $($forward.reasoningPort) is already used by extension $($taken[$forward.reasoningPort])"
                }
            }
            if (-not $ext.error) { foreach ($forward in $ext.forwards) { $taken[$forward.reasoningPort] = $ext.name } }
        }
        $list.Add($ext)
    }
    return , $list
}

function Format-Forward {
    param($Forward)
    return "$($Forward.reasoningPort)->$($Forward.workingHost):$($Forward.workingPort)"
}

# Forwards of every enabled, valid extension, as ssh -R specs.
function Get-ExtensionForwardSpecs {
    param([Parameter(Mandatory)]$Config)
    $specs = foreach ($ext in (Get-Extensions -Config $Config)) {
        if (-not $ext.enabled -or $ext.error) { continue }
        foreach ($forward in $ext.forwards) { "127.0.0.1:$($forward.reasoningPort):$($forward.workingHost):$($forward.workingPort)" }
    }
    return @($specs)
}

function Get-ExtensionTunnel {
    $state = Read-StateJson -Name 'ext-tunnel.json'
    $process = Get-TrackedProcess -State $state
    return [pscustomobject]@{ State = $state; Process = $process }
}

function Stop-ExtensionTunnel {
    $tunnel = Get-ExtensionTunnel
    if ($tunnel.Process) { [void](Stop-ProcessTree -ProcessId $tunnel.Process.Id) }
    if ($tunnel.State) { Remove-StateJson -Name 'ext-tunnel.json' }
}

# The idle watchdog (bridge-watchdog.ps1) that start-bridge.ps1 started, if it still runs.
function Get-BridgeWatchdog {
    return (Get-TrackedProcess -State (Read-StateJson -Name 'watchdog.json'))
}

function Stop-BridgeWatchdog {
    $process = Get-BridgeWatchdog
    if ($process) { [void](Stop-ProcessTree -ProcessId $process.Id) }
    Remove-StateJson -Name 'watchdog.json'
    return [bool]$process
}

# (Re)start the extensions' tunnel when its forwards changed or it is not running.
# Returns 0 running (or nothing to forward), 1 failed.
function Start-ExtensionTunnel {
    param([Parameter(Mandatory)]$Config, [switch]$Force)
    $specs = @(Get-ExtensionForwardSpecs -Config $Config)
    $tunnel = Get-ExtensionTunnel
    $wanted = ($specs -join ' ')
    if (-not $Force -and $tunnel.Process -and $tunnel.State.forwards -eq $wanted -and $tunnel.State.reasoningHost -eq $Config.reasoningHost) {
        Write-Host "扩展隧道已在运行（PID $($tunnel.Process.Id)）：$wanted"
        return 0
    }
    Stop-ExtensionTunnel
    if (-not $specs.Count) { Write-Host '没有需要转发的扩展端口。'; return 0 }
    $ssh = (Get-Command ssh -ErrorAction Stop).Source
    $arguments = @('-N', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30', '-o', 'ServerAliveCountMax=3', '-o', 'BatchMode=yes')
    foreach ($spec in $specs) { $arguments += @('-R', $spec) }
    $arguments += $Config.reasoningHost
    $command = "& '$($ssh.Replace("'", "''"))' $(($arguments | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ' ')"
    $logPath = Join-Path (Get-LocalOffloadDir) 'ext-tunnel.log'
    $processId = Start-DetachedCommand -Name 'ext-tunnel' -Command $command -WorkingDirectory $env:USERPROFILE -LogPath $logPath
    if (-not $processId) { return 1 }
    Write-StateJson -Name 'ext-tunnel.json' -Value ([pscustomobject]@{
            pid           = $processId
            startedAt     = (Get-Date).ToString('o')
            reasoningHost = $Config.reasoningHost
            forwards      = $wanted
        }) | Out-Null
    Start-Sleep -Seconds 3
    if (-not (Get-Process -Id $processId -ErrorAction SilentlyContinue)) {
        Remove-StateJson -Name 'ext-tunnel.json'
        Write-Host "扩展隧道启动后退出（端口被占用？）。最近日志（$logPath）："
        Show-LogTail -Path $logPath -Lines 15
        return 1
    }
    Write-Host "扩展隧道已启动（PID $processId）：$wanted"
    return 0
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

# Create (or overwrite) the desktop shortcuts "local-offload bridge" (start-bridge.cmd)
# and "local-offload bridge (stop)" (stop-bridge.cmd) for this checkout. Returns the
# .lnk paths, comma-separated.
function New-BridgeShortcutFile {
    $shell = New-Object -ComObject WScript.Shell
    $desktop = [Environment]::GetFolderPath('Desktop')
    $paths = foreach ($entry in @(
            @{ Name = 'local-offload bridge'; Script = 'start-bridge.cmd'; Icon = 'imageres.dll,170'
               Description = 'Start the local-offload bridge (sync, tunnel, GPU Chrome)' },
            @{ Name = 'local-offload bridge (stop)'; Script = 'stop-bridge.cmd'; Icon = 'shell32.dll,27'
               Description = 'Stop the local-offload bridge (tunnels, sync, debug Chrome)' })) {
        $target = Join-Path (Get-LocalOffloadDir) $entry.Script
        if (-not (Test-Path -LiteralPath $target)) { throw "找不到 $target" }
        $path = Join-Path $desktop "$($entry.Name).lnk"
        $link = $shell.CreateShortcut($path)
        $link.TargetPath = $target
        $link.WorkingDirectory = Get-LocalOffloadDir
        $link.Description = $entry.Description
        $link.IconLocation = "$env:SystemRoot\System32\$($entry.Icon)"
        $link.Save()
        $path
    }
    return ($paths -join ', ')
}
