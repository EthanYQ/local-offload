#Requires -Version 7.0
# Shared helpers for the LocalOffload Windows host scripts.
# Dot-source from a sibling script:  . (Join-Path $PSScriptRoot 'common.ps1')

Set-StrictMode -Version Latest

$script:LocalOffloadDir = $PSScriptRoot
$script:ScheduledTaskName = 'LocalOffload-ChromeCDP'
$script:BridgeRestartTaskName = 'LocalOffload-BridgeRestart'
# The scripts whose code a running bridge holds: start-bridge.ps1 (the tunnel's arguments),
# bridge-watchdog.ps1 and common.ps1 (the watchdog's code). A change to any of them takes
# effect only after a bridge restart.
$script:BridgeCodeFiles = @('start-bridge.ps1', 'bridge-watchdog.ps1', 'common.ps1')

function Initialize-Utf8Console {
    try {
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        [Console]::OutputEncoding = $utf8
        [Console]::InputEncoding = $utf8
        $global:OutputEncoding = $utf8
        # No color codes in captured output ($WORK over ssh, logs); a console window keeps
        # Write-Host's colors (the bridge's OK bar).
        if ($PSVersionTable.PSVersion.Major -ge 7 -and [Console]::IsOutputRedirected) {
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

# schtasks.exe exits 1 on its own errors (no such task, nobody logged in). Any other failure code
# means it did not run properly, for example because security software ended it.
function Get-SchtasksFailureText {
    param(
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][string]$Reason
    )
    if ($ExitCode -eq 1) { return $Reason }
    return "schtasks.exe 没有正常运行（exit $ExitCode），可能被安全软件拦截。请查看安全软件的日志；计划任务本身不一定有问题。"
}

function Get-UserIdentityName {
    return [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
}

function Test-IsElevated {
    $principal = [System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

# The addresses this machine's sshd listens on at port 22, the port the tunnel forwards to.
# Works without administrator rights; empty when sshd does not run.
function Get-SshdListenAddress {
    $sshdIds = @(Get-Process -Name sshd -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    return @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -eq 22 -and $sshdIds -contains $_.OwningProcess } |
            ForEach-Object { [string]$_.LocalAddress } | Sort-Object -Unique)
}

# Whether every address in $Address is loopback (true for none: nothing is reachable).
function Test-LoopbackOnly {
    param([AllowEmptyCollection()][AllowNull()][string[]]$Address)
    return @($Address | Where-Object { $_ -and $_ -notin @('127.0.0.1', '::1') }).Count -eq 0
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
        $item = New-ProjectEntry $name $workingPath $reasoningPath ([int](Get-ConfigProperty $entry 'devServerPort' 0)) (Get-ConfigProperty $entry 'tasks' $null) (Get-ConfigProperty $entry 'services' $null)
        # A workspace made from another project (a git worktree): it inherits that project's
        # tasks and services and gets ports of its own. ports: service name -> port.
        $item.base = [string](Get-ConfigProperty $entry 'base' '')
        $item.ports = Get-ConfigProperty $entry 'ports' $null
        $item.syncIgnores = @(Get-ConfigProperty $entry 'syncIgnores' @() | ForEach-Object { [string]$_ } | Where-Object { $_ })
        # Dropped in v1.15.0 (an extension's syncProjects replaces it): kept only to warn about
        # it (Get-LegacySyncWarning) and to write it back unchanged.
        $item.legacySyncOnStart = Get-ConfigProperty $entry 'syncOnStart' $null
        $projects.Add($item)
    }
    if ($projects.Count -eq 0 -and $legacyWorking -and $legacyReasoning) {
        # Single-project config from before the project list: it becomes the first project.
        $projects.Add((New-ProjectEntry (Split-Path -Leaf $legacyWorking.TrimEnd('\')) $legacyWorking $legacyReasoning 0 $null))
    }
    $first = if ($projects.Count -gt 0) { $projects[0] } else { $null }
    $workingDevRoot = [string](Get-ConfigProperty $raw 'workingDevRoot' '')
    if (-not $workingDevRoot -and $first) { $workingDevRoot = Split-Path -Parent $first.workingPath.TrimEnd('\') }
    # Where local-offload keeps the working-side folders it creates and pairs, one per project
    # (<mirrorRoot>\<name>), apart from the user's own checkouts. Default: a folder in workingDevRoot.
    $mirrorRoot = [Environment]::ExpandEnvironmentVariables([string](Get-ConfigProperty $raw 'mirrorRoot' '')).TrimEnd('\', '/')
    if (-not $mirrorRoot -and $workingDevRoot) { $mirrorRoot = [System.IO.Path]::Combine($workingDevRoot.TrimEnd('\', '/'), 'local-offload-mirror') }
    $reasoningDevRoot = [string](Get-ConfigProperty $raw 'reasoningDevRoot' '')
    if (-not $reasoningDevRoot -and $first) { $reasoningDevRoot = ($first.reasoningPath.TrimEnd('/') -replace '/[^/]+$', '') }
    $globalTasks = Get-ConfigProperty $raw 'tasks' ([pscustomobject]@{})
    $devServerPort = [int](Get-ConfigProperty $raw 'devServerPort' 5173)
    $sshReversePort = [int](Get-ConfigProperty $raw 'sshReversePort' 2222)
    return [pscustomobject]@{
        configPath           = $fullPath
        configDir            = Split-Path -Parent $fullPath
        reasoningHost        = [string](Get-ConfigProperty $raw 'reasoningHost' (Get-ConfigProperty $raw 'remoteHost' ''))
        workingDevRoot       = $workingDevRoot
        reasoningDevRoot     = $reasoningDevRoot
        mirrorRoot           = $mirrorRoot
        projects             = $projects
        # The active project (Use-ConfigProject); the first project until one is chosen.
        project              = if ($first) { $first.name } else { '' }
        reasoningProjectPath = if ($first) { $first.reasoningPath } else { '' }
        workingProjectPath   = if ($first) { $first.workingPath } else { '' }
        sshReversePort       = $sshReversePort
        # The rescue tunnel (bridge-restart.ps1): SSH only, while the main tunnel restarts.
        # Without an explicit value, Get-RescueReversePort steps past extension ports.
        rescueReversePort    = [int](Get-ConfigProperty $raw 'rescueReversePort' ($sshReversePort + 100))
        rescuePortExplicit   = $null -ne (Get-ConfigProperty $raw 'rescueReversePort' $null)
        cdpPort              = [int](Get-ConfigProperty $raw 'cdpPort' 9222)
        globalDevServerPort  = $devServerPort
        devServerPort        = if ($first -and $first.devServerPort) { $first.devServerPort } else { $devServerPort }
        chromePath           = [string](Get-ConfigProperty $raw 'chromePath' '')
        chromeProfileDir     = [string](Get-ConfigProperty $raw 'chromeProfileDir' 'C:\Temp\chrome-remote-dev')
        # Hours without an SSH session or CDP client before the watchdog stops the bridge; 0 = never.
        tunnelIdleHours      = [int](Get-ConfigProperty $raw 'tunnelIdleHours' 0)
        # Whether the watchdog opens the tunnels again after a lost connection.
        tunnelReconnect      = [bool](Get-ConfigProperty $raw 'tunnelReconnect' $true)
        # User extensions live outside this checkout (docs/extending.md).
        extensionsPath       = [Environment]::ExpandEnvironmentVariables([string](Get-ConfigProperty $raw 'extensionsPath' (Join-Path $env:USERPROFILE '.local-offload\extensions')))
        globalTasks          = $globalTasks
        # Long-running programs (dev servers, APIs, watchers), top level and per project like
        # tasks; working/services.ps1. maxServices: how many may run at once; 0 = no limit.
        globalServices       = Get-ConfigProperty $raw 'services' $null
        maxServices          = [Math]::Max(0, [int](Get-ConfigProperty $raw 'maxServices' 0))
        tasks                = Merge-TaskTables $globalTasks $(if ($first) { $first.tasks } else { $null })
    }
}

function New-ProjectEntry {
    param([string]$Name, [string]$WorkingPath, [string]$ReasoningPath, [int]$DevServerPort = 0, $Tasks = $null, $Services = $null)
    return [pscustomobject]@{
        name              = $Name
        workingPath       = $WorkingPath.TrimEnd('\')
        reasoningPath     = $(if ($ReasoningPath -eq '/') { '/' } else { $ReasoningPath.TrimEnd('/') })
        devServerPort     = $DevServerPort
        tasks             = $Tasks
        services          = $Services
        base              = ''
        ports             = $null
        syncIgnores       = @()
        legacySyncOnStart = $null
    }
}

# What to tell the user while projects still carry the dropped field syncOnStart; '' when
# none does.
function Get-LegacySyncWarning {
    param([Parameter(Mandatory)]$Config)
    $names = @($Config.projects | Where-Object { $null -ne $_.legacySyncOnStart } | ForEach-Object { $_.name })
    if (-not $names.Count) { return '' }
    return "项目 $($names -join '、') 的 syncOnStart 已不再使用，不会恢复同步：在需要这些项目的扩展的 extension.json 中改用 `"syncProjects`"（见 docs/extending.md），再从 $($Config.configPath) 中删除该字段。"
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

# The project $Project was made from (its `base`), or $null.
function Get-BaseProject {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Project)
    if (-not ($Project.PSObject.Properties['base'] -and $Project.base) -or $Project.base -eq $Project.name) { return $null }
    return ($Config.projects | Where-Object { $_.name -eq $Project.base } | Select-Object -First 1)
}

# A project's tasks or services: the top-level table, then its base project's, then its own.
function Get-ProjectTable {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Project, [ValidateSet('tasks', 'services')][string]$Kind)
    $global = if ($Kind -eq 'tasks') { $Config.globalTasks } else { $Config.globalServices }
    $base = Get-BaseProject $Config $Project
    $fromBase = if ($base -and $base.PSObject.Properties[$Kind]) { $base.$Kind }
    $own = if ($Project.PSObject.Properties[$Kind]) { $Project.$Kind }
    return (Merge-TaskTables (Merge-TaskTables $global $fromBase) $own)
}

# Make $Project the active one: paths, dev server port and task table follow it.
function Use-ConfigProject {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Project)
    $Config.project = $Project.name
    $Config.workingProjectPath = $Project.workingPath
    $Config.reasoningProjectPath = $Project.reasoningPath
    $Config.devServerPort = if ($Project.devServerPort) { $Project.devServerPort } else { $Config.globalDevServerPort }
    $Config.tasks = Get-ProjectTable $Config $Project tasks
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
            if ($project.PSObject.Properties['services'] -and $null -ne $project.services) { $entry.services = $project.services }
            if ($project.PSObject.Properties['base'] -and $project.base) { $entry.base = $project.base }
            if ($project.PSObject.Properties['ports'] -and $project.ports -and @($project.ports.PSObject.Properties).Count) { $entry.ports = $project.ports }
            if ($project.PSObject.Properties['syncIgnores'] -and @($project.syncIgnores).Count) { $entry.syncIgnores = @($project.syncIgnores) }
            if ($project.PSObject.Properties['legacySyncOnStart'] -and $null -ne $project.legacySyncOnStart) { $entry.syncOnStart = $project.legacySyncOnStart }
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
    # Projects are not checked: the bridge is global, and a project's folders matter only to
    # its own init (reasoning/pair.sh --init) and tasks.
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

# Stops $ProcessId and every process started below it; $true when none is left. Windows keeps
# the parent PID of a process after the parent has ended and reuses PIDs: a process older than
# its recorded parent belongs to an earlier process with that PID and is left alone, with
# everything below it.
function Stop-ProcessTree {
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [int]$WaitMilliseconds = 5000
    )
    $allProcesses = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Select-Object ProcessId, ParentProcessId, CreationDate)
    $childrenByParent = @{}
    $createdById = @{}
    foreach ($process in $allProcesses) { $createdById[[int]$process.ProcessId] = $process.CreationDate }
    foreach ($process in $allProcesses) {
        $parentId = [int]$process.ParentProcessId
        $parentCreated = $createdById[$parentId]
        # One second for a clock that was set back in between, as in Stop-DescendantProcesses.
        if ($parentCreated -and $process.CreationDate -and $process.CreationDate -lt $parentCreated.AddSeconds(-1)) { continue }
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
    # 输出写到临时文件而不是管道：在 SSH 会话（session 0）里，Windows 的 ssh.exe 只把
    # 第一段输出写进管道，之后的输出不再到达，进程也不退出；写到文件则完整并正常退出。
    param(
        [Parameter(Mandatory)][string]$ReasoningHost,
        [Parameter(Mandatory)][string]$Command,
        [string]$Sentinel,
        [int]$TimeoutSec = 20,
        # Give up as soon as this process is gone (the tunnel the command asks about).
        [int]$WhileProcessId = 0,
        # Tests only: a stand-in for ssh.exe.
        [string]$SshPath
    )
    if (-not $SshPath) { $SshPath = (Get-Command ssh -ErrorAction Stop).Source }
    $stamp = "lo-ssh-$PID-$([guid]::NewGuid().ToString('N'))"
    $outPath = Join-Path ([IO.Path]::GetTempPath()) "$stamp.out"
    $errPath = Join-Path ([IO.Path]::GetTempPath()) "$stamp.err"
    $arguments = ConvertTo-WindowsCommandLine @('-n', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', $ReasoningHost, $Command)
    # Not inheriting this process's standard handles: ssh.exe must not hold a caller's pipe.
    $process = Invoke-WithoutInheritedStdHandles {
        Start-Process -FilePath $SshPath -ArgumentList $arguments -NoNewWindow -PassThru `
            -RedirectStandardOutput $outPath -RedirectStandardError $errPath
    }
    $output = ''
    $sawSentinel = $false
    $timedOut = $false
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    try {
        while ($true) {
            $exited = $process.HasExited
            $output = Read-SharedText $outPath
            if ($Sentinel -and (@($output -split "`r?`n" | ForEach-Object { $_.Trim() }) -contains $Sentinel)) {
                $sawSentinel = $true
                # Up to the sentinel line, as before.
                $lines = New-Object System.Collections.Generic.List[string]
                foreach ($line in ($output -split "`r?`n")) {
                    $lines.Add($line.TrimEnd("`r"))
                    if ($line.Trim() -eq $Sentinel) { break }
                }
                $output = ($lines -join "`n") + "`n"
                break
            }
            if ($exited) { break }
            if ((Get-Date) -ge $deadline) { $timedOut = $true; break }
            if ($WhileProcessId -and -not (Get-Process -Id $WhileProcessId -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 100
        }
        if (-not $process.WaitForExit(1500)) {
            try { $process.Kill($true) } catch { Write-Verbose "ssh.exe $($process.Id) already gone" }
            [void]$process.WaitForExit(2000)
        }
        $stderr = Read-SharedText $errPath
        $exitCode = if ($process.HasExited) { $process.ExitCode } else { -1 }
    } finally {
        $process.Dispose()
        # A child of the killed ssh.exe may hold the files open for a moment after Kill
        # (WaitForExit waits for ssh.exe only), so a single Remove-Item can fail.
        $removeDeadline = (Get-Date).AddSeconds(3)
        foreach ($path in $outPath, $errPath) {
            while ($true) {
                Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
                if (-not (Test-Path -LiteralPath $path) -or (Get-Date) -ge $removeDeadline) { break }
                Start-Sleep -Milliseconds 100
            }
        }
    }
    if (-not $Sentinel) { $output = (($output -split "`r?`n") -join "`n") }
    $ok = if ($Sentinel) { $sawSentinel } else { -not $timedOut -and $exitCode -eq 0 }
    return [pscustomobject]@{
        Ok       = $ok
        ExitCode = $exitCode
        TimedOut = $timedOut -and -not $sawSentinel
        Output   = $output
        Error    = [string]$stderr
    }
}

# The lines a script wrote under Start-Transcript, without PowerShell's header and footer
# and without the 'PS>TerminatingError(): "System error."' line that `exit` leaves in a
# transcript. Text that is not a transcript comes back unchanged.
function Get-TranscriptBody {
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)
    $lines = @($Lines)
    $rule = '**********************'
    if ($lines.Count -lt 2 -or $lines[0] -ne $rule -or $lines[1] -ne 'PowerShell transcript start') { return $lines }
    $start = [Array]::IndexOf($lines, $rule, 1) + 1
    $end = $lines.Count
    for ($i = $lines.Count - 1; $i -ge $start; $i--) {
        if ($lines[$i] -eq 'PowerShell transcript end' -and $i -gt $start -and $lines[$i - 1] -eq $rule) { $end = $i - 1; break }
    }
    return @($lines[$start..($end - 1)] | Where-Object { $_ -ne 'PS>TerminatingError(): "System error."' })
}

# The text of a file another process may still be writing; '' when it is missing.
function Read-SharedText {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        try { return [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false)).ReadToEnd() } finally { $stream.Dispose() }
    } catch { return '' }
}

# One Windows command line from separate arguments, quoted so that the C runtime's parser
# (CommandLineToArgvW rules, used by ssh.exe) gives back each argument unchanged.
function ConvertTo-WindowsCommandLine {
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Arguments)
    $parts = foreach ($argument in $Arguments) {
        if ($argument -and $argument -notmatch '[\s"]') { $argument; continue }
        $builder = New-Object System.Text.StringBuilder
        [void]$builder.Append('"')
        $backslashes = 0
        foreach ($char in $argument.ToCharArray()) {
            if ($char -eq '\') { $backslashes++; continue }
            if ($char -eq '"') { [void]$builder.Append('\', 2 * $backslashes + 1) }
            elseif ($backslashes) { [void]$builder.Append('\', $backslashes) }
            $backslashes = 0
            [void]$builder.Append($char)
        }
        [void]$builder.Append('\', 2 * $backslashes)
        [void]$builder.Append('"')
        $builder.ToString()
    }
    return ($parts -join ' ')
}

function Get-PwshWmiExecutable {
    # WMI Win32_Process.Create 无法启动 WindowsApps 的 pwsh 执行别名（返回 8），
    # 必须使用 $PSHOME 下的真实可执行文件。
    $candidate = Join-Path $PSHOME 'pwsh.exe'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    return (Get-PwshExecutable)
}

# Appends a line to a log, sharing it with other readers and writers. False when the file
# cannot be opened (another process holds it without sharing write access).
function Add-LogText {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        try {
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text + [Environment]::NewLine)
            $stream.Write($bytes, 0, $bytes.Length)
        } finally {
            $stream.Dispose()
        }
        return $true
    } catch {
        return $false
    }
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
        [Parameter(Mandatory)][string]$LogPath,
        # Receives the log the output goes to: $LogPath, or the per-start fallback.
        [ref]$LogPathUsed
    )
    # The header goes in first. When another process holds the log (an earlier launcher
    # that still runs, for example), the output goes to a log of its own for this start.
    $header = "`n===== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ${Name}: $Command ====="
    if (-not (Add-LogText -Path $LogPath -Text $header)) {
        $fallback = Join-Path (Split-Path -Parent $LogPath) ("{0}-{1:yyyyMMdd-HHmmss}{2}" -f [System.IO.Path]::GetFileNameWithoutExtension($LogPath), (Get-Date), [System.IO.Path]::GetExtension($LogPath))
        Write-Host "警告：$LogPath 被其他进程占用，本次输出写入 $fallback。" -ForegroundColor Yellow
        $LogPath = $fallback
        [void](Add-LogText -Path $LogPath -Text $header)
    }
    if ($LogPathUsed) { $LogPathUsed.Value = $LogPath }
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
$(Get-ProxyLauncherLines)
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

# When a process started. Win32_Process.CreationDate comes from the system's process list,
# so it is readable for every process; Process.StartTime needs a handle, which a
# non-elevated session does not get for a process started over SSH (an elevated session).
function Get-ProcessStartTime {
    param([Parameter(Mandatory)][int]$ProcessId)
    try {
        $created = (Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction Stop).CreationDate
        if ($created) { return [datetime]$created }
    } catch { }
    try { return (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime } catch { return $null }
}

# A process recorded in a state file, if it is still the same process (PID reuse after a
# reboot is caught by comparing start times). A process whose start time cannot be read
# counts as the recorded one: a state file must never be dropped while its process runs.
function Get-TrackedProcess {
    param($State)
    if (-not $State -or -not $State.pid) { return $null }
    $process = Get-Process -Id ([int]$State.pid) -ErrorAction SilentlyContinue
    if (-not $process) { return $null }
    try { $recorded = [datetime]::Parse([string]$State.startedAt) } catch { return $null }
    $started = Get-ProcessStartTime -ProcessId $process.Id
    if ($started -and [Math]::Abs(($started - $recorded).TotalSeconds) -gt 10) { return $null }
    return $process
}

# Stops each process tree. Returns the root PIDs that are still running afterwards.
function Stop-ProcessTrees {
    param([int[]]$ProcessIds)
    $alive = New-Object System.Collections.Generic.List[int]
    foreach ($processId in @($ProcessIds | Where-Object { $_ } | Select-Object -Unique)) {
        if (-not (Stop-ProcessTree -ProcessId $processId)) { $alive.Add($processId) }
    }
    return $alive.ToArray()
}

# Stops every process started below $ProcessId, but not $ProcessId itself. A process whose
# recorded parent PID only matches because the PID was reused (it is older than the parent)
# is left alone. Returns the PIDs still running afterwards.
function Stop-DescendantProcesses {
    param([Parameter(Mandatory)][int]$ProcessId)
    $parentStart = Get-ProcessStartTime -ProcessId $ProcessId
    $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $ProcessId" -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessId -ne $ProcessId -and (-not $parentStart -or -not $_.CreationDate -or $_.CreationDate -ge $parentStart.AddSeconds(-1)) } |
            ForEach-Object { [int]$_.ProcessId })
    return @(Stop-ProcessTrees -ProcessIds $children)
}

# ---------------------------------------------------------------- caller watchdog
# reasoning/work-task.sh keeps the standard input of run-task.ps1 open for as long as it
# waits for the result. When it goes away (killed, timed out, connection lost), the input
# reaches end of file. The Windows sshd does not end the session's processes itself, so
# run-task.ps1 -WatchCaller does: it stops everything it started and exits.

# Win32 calls .NET does not expose, defined through Reflection.Emit: Add-Type would start the
# C# compiler, about 0.8 s on every call.
function Get-NativeMethods {
    $cached = Get-Variable -Name NativeMethods -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($cached) { return $cached }
    $assembly = [System.Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly([System.Reflection.AssemblyName]::new('LocalOffloadNative'), 'Run')
    $type = $assembly.DefineDynamicModule('LocalOffloadNative').DefineType('LocalOffload.Native', 'Public, Abstract, Sealed')
    foreach ($signature in @(
            @('GetStdHandle', [IntPtr], @([int])),
            @('SetStdHandle', [bool], @([int], [IntPtr])),
            @('GetHandleInformation', [bool], @([IntPtr], [uint32].MakeByRefType())),
            @('SetHandleInformation', [bool], @([IntPtr], [uint32], [uint32])),
            @('GetFileType', [uint32], @([IntPtr])),
            @('PeekNamedPipe', [bool], @([IntPtr], [IntPtr], [uint32], [IntPtr], [uint32].MakeByRefType(), [IntPtr])))) {
        $method = $type.DefinePInvokeMethod($signature[0], 'kernel32.dll', 'Public, Static, PinvokeImpl', 'Standard', $signature[1], [type[]]$signature[2], 'Winapi', 'Auto')
        $method.SetImplementationFlags('PreserveSig')
        if ($signature[0] -eq 'GetHandleInformation') { [void]$method.DefineParameter(2, 'Out', 'flags') }
        if ($signature[0] -eq 'PeekNamedPipe') { [void]$method.DefineParameter(5, 'Out', 'available') }
    }
    $script:NativeMethods = $type.CreateType()
    return $script:NativeMethods
}

# Returns the handle of this process's standard input, for the watchdog alone, and gives
# every process started from now on NUL instead. A command that reads its input (a prompt)
# then gets end of file at once, as it did when the input was not kept open. Returns
# [IntPtr]::Zero, and changes nothing, when the input is not a pipe (nothing to watch).
function Disconnect-StandardInput {
    $native = Get-NativeMethods
    $original = $native::GetStdHandle(-10)
    if ($original -eq [IntPtr]::Zero -or $original -eq [IntPtr]::new(-1) -or $native::GetFileType($original) -ne 3) { return [IntPtr]::Zero }
    # The pipe stays with this process: children must not inherit it.
    [void]$native::SetHandleInformation($original, 1, 0)
    # Kept in a script variable: the handle must outlive this function.
    $script:NulInput = [System.IO.File]::Open('NUL', 'Open', 'Read', 'ReadWrite')
    $nul = $script:NulInput.SafeFileHandle.DangerousGetHandle()
    [void]$native::SetHandleInformation($nul, 1, 1)  # HANDLE_FLAG_INHERIT
    if (-not $native::SetStdHandle(-10, $nul)) { throw 'SetStdHandle(STD_INPUT_HANDLE) 失败。' }
    [Console]::SetIn([System.IO.TextReader]::Null)
    return $original
}

# Blocks until the pipe $Handle breaks, because its writer has gone ('gone'), or until
# $TimeoutSec has passed ('timeout'; 0 = no limit). Polls PeekNamedPipe and never reads:
# a read pending on the input would hold up this process's exit. Without a handle it only
# waits for the timeout.
function Wait-CallerGone {
    param([IntPtr]$Handle = [IntPtr]::Zero, [int]$TimeoutSec = 0, [int]$PollMilliseconds = 500)
    if ($Handle -eq [IntPtr]::Zero -and $TimeoutSec -le 0) { throw 'Wait-CallerGone 需要 -Handle 或 -TimeoutSec。' }
    $native = Get-NativeMethods
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $reader = $null
    $buffer = [byte[]]::new(4096)
    while ($true) {
        if ($Handle -ne [IntPtr]::Zero) {
            [uint32]$available = 0
            if (-not $native::PeekNamedPipe($Handle, [IntPtr]::Zero, 0, [IntPtr]::Zero, [ref]$available, [IntPtr]::Zero)) { return 'gone' }
            # A pipe with unread data does not report its closed writer: drop the data. Reading
            # no more than is there never blocks.
            if ($available -gt 0) {
                if (-not $reader) { $reader = [System.IO.FileStream]::new([Microsoft.Win32.SafeHandles.SafeFileHandle]::new($Handle, $false), 'Read', 1) }
                [void]$reader.Read($buffer, 0, [int][Math]::Min($available, $buffer.Length))
                continue
            }
        }
        if ($TimeoutSec -gt 0 -and (Get-Date) -ge $deadline) { return 'timeout' }
        Start-Sleep -Milliseconds $PollMilliseconds
    }
}

# The watchdog's work, run on its own thread by Start-CallerWatchdog: wait, then stop every
# process $OwnerProcessId started and log it. Returns the exit code for the run: 124 after
# the timeout, 125 when the caller has gone.
function Invoke-CallerWatchdog {
    param(
        [IntPtr]$Handle = [IntPtr]::Zero,
        [int]$TimeoutSec = 0,
        [Parameter(Mandatory)][int]$OwnerProcessId,
        [string]$What = 'run-task'
    )
    $reason = Wait-CallerGone -Handle $Handle -TimeoutSec $TimeoutSec
    $survivors = @(Stop-DescendantProcesses -ProcessId $OwnerProcessId)
    $cause = if ($reason -eq 'timeout') { "超过 $TimeoutSec 秒（--timeout）" } else { '调用方已断开' }
    $line = "$cause：已结束 $What（PID $OwnerProcessId）启动的进程。"
    if ($survivors.Count) { $line += " 未能结束：PID $($survivors -join ', ')。" }
    [void](Add-LogText -Path (Join-Path (Get-LocalOffloadDir) 'run-task.log') -Text ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $line))
    if ($reason -eq 'timeout') {
        try { [Console]::Out.WriteLine("[local-offload] $line"); [Console]::Out.Flush() } catch { }
        return 124
    }
    return 125
}

# Starts Invoke-CallerWatchdog on a thread of its own; when it returns, this process exits
# with its code. Returns the PowerShell instance (keep it referenced).
function Start-CallerWatchdog {
    param([IntPtr]$Handle = [IntPtr]::Zero, [int]$TimeoutSec = 0, [string]$What = 'run-task')
    $shell = [powershell]::Create()
    [void]$shell.AddScript({
            param($CommonPath, $LocalOffloadDir, $Handle, $TimeoutSec, $OwnerProcessId, $What)
            . $CommonPath
            $script:LocalOffloadDir = $LocalOffloadDir
            # No finally: when the run ends by itself, pwsh stops this pipeline on its way out,
            # and an Exit() there would replace the run's exit code.
            $code = Invoke-CallerWatchdog -Handle $Handle -TimeoutSec $TimeoutSec -OwnerProcessId $OwnerProcessId -What $What
            [Environment]::Exit($code)
        }).AddArgument((Join-Path $PSScriptRoot 'common.ps1')).AddArgument((Get-LocalOffloadDir)).AddArgument($Handle).AddArgument($TimeoutSec).AddArgument($PID).AddArgument($What)
    [void]$shell.BeginInvoke()
    return $shell
}

# Runs $Action while this process's standard handles cannot be inherited. Start-Process
# with redirection passes every inheritable handle to the child: a long-lived child (the
# tunnel's ssh.exe) would then hold the caller's output pipe, and a caller that waits for
# end of file on it (an SSH session, `$WORK --cmd`) would wait for ever.
function Invoke-WithoutInheritedStdHandles {
    param([Parameter(Mandatory)][scriptblock]$Action)
    $native = Get-NativeMethods
    $restore = @{}
    foreach ($id in -10, -11, -12) {
        $handle = $native::GetStdHandle($id)
        if ($handle -eq [IntPtr]::Zero -or $handle -eq [IntPtr]::new(-1) -or $restore.ContainsKey($handle)) { continue }
        [uint32]$flags = 0
        if ($native::GetHandleInformation($handle, [ref]$flags) -and ($flags -band 1)) {
            if ($native::SetHandleInformation($handle, 1, 0)) { $restore[$handle] = $true }
        }
    }
    try {
        & $Action
    } finally {
        foreach ($handle in $restore.Keys) { [void]$native::SetHandleInformation($handle, 1, 1) }
    }
}

# Says which processes survived a stop and, in a non-elevated session, why: a process
# started from an elevated session (every SSH session of an administrator) only stops from
# an elevated one. Stop-Process reports no error in that case.
function Write-StopFailure {
    param([Parameter(Mandatory)][string]$What, [Parameter(Mandatory)][int[]]$ProcessIds)
    Write-Host "警告：$What（PID $($ProcessIds -join ', ')）未能结束。" -ForegroundColor Yellow
    if (-not (Test-IsElevated)) {
        Write-Host '  它可能由提升权限的会话（例如推理端经 SSH）启动，当前会话无权结束它：请在"以管理员身份运行"的 PowerShell 中运行 stop-bridge.ps1。' -ForegroundColor Yellow
    }
}

# Win32_Process records of every process: ProcessId, ParentProcessId, Name, CreationDate,
# CommandLine. CommandLine is empty for a process this session may not open, such as one
# started over SSH (elevated) seen from a non-elevated desktop session.
function Get-ProcessTable {
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Select-Object ProcessId, ParentProcessId, Name, CreationDate, CommandLine)
}

# The -R specs and the destination (the last argument) of an ssh.exe command line.
function Get-SshForwardInfo {
    param([string]$CommandLine)
    if (-not $CommandLine) { return [pscustomobject]@{ Specs = @(); Host = '' } }
    $specs = @([regex]::Matches($CommandLine, '(?:^|\s)-R\s+"?([^\s"]+)"?') | ForEach-Object { $_.Groups[1].Value })
    $tokens = @([regex]::Matches($CommandLine.Trim(), '"[^"]*"|\S+') | ForEach-Object { $_.Value.Trim('"') })
    return [pscustomobject]@{ Specs = $specs; Host = $(if ($tokens.Count -gt 1) { $tokens[-1] } else { '' }) }
}

# The reasoning-side port of an ssh -R spec (127.0.0.1:<port>:<host>:<port>).
function Get-ForwardReasoningPort {
    param([string]$Spec)
    $parts = $Spec.Split(':')
    if ($parts.Count -eq 4) { return [int]$parts[1] }
    if ($parts.Count -eq 3) { return [int]$parts[0] }
    return 0
}

# Bridge processes of this checkout that no state file tracks, found by command line:
#   main      ssh.exe forwarding sshReversePort or cdpPort to reasoningHost;
#   ext       this checkout's .state\ext-tunnel.ps1 launcher, or ssh.exe forwarding an
#             extension's reasoning-side port to reasoningHost;
#   watchdog  this checkout's .state\watchdog.ps1 launcher.
# Returns one record per process tree: Id (its root: the launcher's conhost, else the
# ssh.exe), CreationDate, Specs and Host (of its ssh.exe; empty when none is visible).
# Skips the tree of -TrackedId and any tree that runs this process (the watchdog runs
# stop-bridge). Command lines a session may not read (see Get-ProcessTable) are not found.
function Find-UntrackedBridgeProcess {
    param(
        [Parameter(Mandatory)][ValidateSet('main', 'ext', 'watchdog')][string]$Kind,
        $Config,
        [int]$TrackedId = 0,
        [object[]]$Processes
    )
    if (-not $Processes) { $Processes = Get-ProcessTable }
    $byId = @{}
    foreach ($process in $Processes) { $byId[[int]$process.ProcessId] = $process }
    $ancestors = New-Object 'System.Collections.Generic.HashSet[int]'
    $current = $PID
    while ($current -and $byId.ContainsKey($current) -and $ancestors.Add($current)) { $current = [int]$byId[$current].ParentProcessId }

    $launcher = switch ($Kind) { 'ext' { 'ext-tunnel.ps1' } 'watchdog' { 'watchdog.ps1' } default { '' } }
    $launcherPath = if ($launcher) { Join-Path (Get-StateDirectory) $launcher } else { '' }
    $isLauncher = {
        param($Process)
        $launcherPath -and $Process -and $Process.CommandLine -and $Process.Name -in 'conhost.exe', 'pwsh.exe' -and
        $Process.CommandLine.IndexOf($launcherPath, [StringComparison]::OrdinalIgnoreCase) -ge 0
    }
    $rootOf = {
        param($Process)
        $root = $Process
        $seen = New-Object 'System.Collections.Generic.HashSet[int]'
        while ($seen.Add([int]$root.ProcessId)) {
            $parent = $byId[[int]$root.ParentProcessId]
            if (-not (& $isLauncher $parent)) { break }
            $root = $parent
        }
        return $root
    }

    $found = [ordered]@{}
    if ($Kind -ne 'watchdog' -and $Config -and $Config.reasoningHost) {
        $ports = if ($Kind -eq 'main') { @([int]$Config.sshReversePort, [int]$Config.cdpPort) }
        else { @(Get-ExtensionForwardSpecs -Config $Config | ForEach-Object { Get-ForwardReasoningPort $_ }) }
        foreach ($process in $Processes) {
            if ($process.Name -ne 'ssh.exe' -or -not $process.CommandLine) { continue }
            $info = Get-SshForwardInfo -CommandLine $process.CommandLine
            if ($info.Host -ne $Config.reasoningHost) { continue }
            if (-not @($info.Specs | Where-Object { (Get-ForwardReasoningPort $_) -in $ports }).Count) { continue }
            $root = & $rootOf $process
            $found[[string]$root.ProcessId] = [pscustomobject]@{
                Id = [int]$root.ProcessId; CreationDate = $root.CreationDate; Specs = $info.Specs; Host = $info.Host
            }
        }
    }
    foreach ($process in $Processes) {
        if (-not (& $isLauncher $process)) { continue }
        $root = & $rootOf $process
        if ($found.Contains([string]$root.ProcessId)) { continue }
        $found[[string]$root.ProcessId] = [pscustomobject]@{
            Id = [int]$root.ProcessId; CreationDate = $root.CreationDate; Specs = @(); Host = ''
        }
    }
    return @($found.Values | Where-Object { $_.Id -ne $TrackedId -and -not $ancestors.Contains($_.Id) })
}

# True when two lists of ssh -R specs hold the same specs, in any order.
function Test-SameForwards {
    param([string[]]$First, [string[]]$Second)
    $one = @($First | Where-Object { $_ } | Sort-Object -Unique)
    $two = @($Second | Where-Object { $_ } | Sort-Object -Unique)
    return ($one.Count -gt 0 -and ($one -join ' ') -eq ($two -join ' '))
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

# Runs mutagen with a time limit: a resume waits for the connection to the other side.
# Returns ExitCode ($null after a timeout) and Output.
function Invoke-MutagenBounded {
    param([Parameter(Mandatory)][string]$Mutagen, [Parameter(Mandatory)][string[]]$Arguments, [int]$TimeoutSec = 30)
    $psi = [System.Diagnostics.ProcessStartInfo]::new($Mutagen)
    foreach ($argument in $Arguments) { $psi.ArgumentList.Add($argument) }
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($psi)
    $process.StandardInput.Close()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSec * 1000)) {
        try { $process.Kill($true) } catch { Write-Verbose "mutagen already gone: $_" }
        return [pscustomobject]@{ ExitCode = $null; Output = '' }
    }
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = ($stdout.Result + $stderr.Result).Trim() }
}

# Resumes the paused sessions of the projects an extension needs (its syncProjects). Creates
# none: a first sync, with its check for conflicts, belongs to the project init (pair.sh
# --init). Returns Active (the names of the projects whose session runs) and Problems.
function Resume-ExtensionSync {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Extension,
        # Empty when Mutagen is missing or its daemon does not run.
        [string]$Mutagen,
        [int]$TimeoutSec = 30
    )
    $active = @()
    $problems = @()
    foreach ($name in @($Extension.syncProjects)) {
        $project = Select-ConfigProject -Config $Config -Name $name
        if (-not $project) {
            $problems += "syncProjects 中的项目 $name 没有配对：检查项目名，或在推理端的项目目录运行 pair.sh --init。"
            continue
        }
        if (-not $Mutagen) {
            $problems += "项目 $name 的同步未能恢复：Mutagen 没有运行。"
            continue
        }
        $session = Get-MutagenSessionName -WorkingProjectPath $project.workingPath
        try {
            $listing = Invoke-MutagenBounded -Mutagen $Mutagen -Arguments @('sync', 'list', $session) -TimeoutSec $TimeoutSec
            if ($null -eq $listing.ExitCode) {
                $problems += "项目 $name 的同步状态在 $TimeoutSec 秒内没有读到。"
                continue
            }
            if ($listing.ExitCode -ne 0) {
                $problems += "项目 $name 没有同步会话 ${session}：在推理端的项目目录运行 pair.sh --init 创建。"
                continue
            }
            if ($listing.Output -match '(?m)^\s*Status:.*Paused') {
                $resumed = Invoke-MutagenBounded -Mutagen $Mutagen -Arguments @('sync', 'resume', $session) -TimeoutSec $TimeoutSec
                if ($resumed.ExitCode -ne 0) {
                    $why = if ($null -eq $resumed.ExitCode) { "$TimeoutSec 秒内未完成" } else { $resumed.Output }
                    $problems += "项目 $name 的同步未能恢复：$why"
                    continue
                }
                Write-Host "已恢复同步：$name（扩展 $($Extension.name)）"
            }
            $active += $name
        } catch {
            $problems += "项目 $name 的同步未能恢复：$($_.Exception.Message)"
        }
    }
    return [pscustomobject]@{ Active = $active; Problems = $problems }
}

# Create or resume the Mutagen session of one project and wait until it watches. Called by the
# project init (sync-create over SSH), never by start-bridge (it only resumes sessions, see
# Resume-ExtensionSync): the daemon, which start-bridge starts in the desktop session, makes the connection.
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
            $capture = Invoke-SshCapture -ReasoningHost $Config.reasoningHost -Command "mkdir -p -- '$remotePath' && echo __LOCAL_OFFLOAD_END__" -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec 20
            if (-not $capture.Ok) {
                Write-Host '警告：无法预先创建推理端目录（Mutagen 可能仍会尝试创建）。' -ForegroundColor Yellow
                if ($capture.Error.Trim()) { Write-Host $capture.Error.Trim() }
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
            '--ignore=.claude'
        )
        # Workspaces nested in this one (git worktrees inside the folder) sync on their own.
        if ($Project.PSObject.Properties['syncIgnores']) {
            foreach ($ignore in @($Project.syncIgnores)) { if ($ignore) { $arguments += "--ignore=/$($ignore.Trim('/'))" } }
        }
        $arguments += @(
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
    # Only a configured rescue port is reserved; the default one moves out of the way.
    if ($Config.PSObject.Properties['rescuePortExplicit'] -and $Config.rescuePortExplicit) { $reserved[[int]$Config.rescueReversePort] = 'the rescue tunnel (rescueReversePort)' }
    $taken = @{}
    foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory | Sort-Object Name)) {
        $manifest = Join-Path $dir.FullName 'extension.json'
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { continue }
        $ext = [pscustomobject]@{
            name = $dir.Name; dir = $dir.FullName; description = ''; enabled = $true
            forwards = @(); healthPort = 0; start = $null; stop = $null; syncProjects = @(); error = ''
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
            # Paired projects whose sync the extension needs running (Resume-ExtensionSync).
            $ext.syncProjects = @(@(foreach ($name in @(Get-ConfigProperty $raw 'syncProjects' @())) {
                    if ($name -isnot [string] -or [string]::IsNullOrWhiteSpace($name)) { throw 'syncProjects: use an array of project names' }
                    $name.Trim()
                }) | Select-Object -Unique)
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

# Stops the extension tunnel: the one ext-tunnel.json tracks and any this checkout started
# that no state file tracks (Find-UntrackedBridgeProcess; needs -Config for the ssh.exe
# ones). Drops ext-tunnel.json only once its process is gone. Returns $true when nothing is
# left running.
function Stop-ExtensionTunnel {
    param($Config)
    $tunnel = Get-ExtensionTunnel
    $trackedId = if ($tunnel.Process) { $tunnel.Process.Id } else { 0 }
    $untracked = @(Find-UntrackedBridgeProcess -Kind ext -Config $Config -TrackedId $trackedId | ForEach-Object Id)
    if ($trackedId) { Write-Host "停止扩展隧道（PID $trackedId）。" }
    if ($untracked.Count) { Write-Host "停止未记录在状态文件中的扩展隧道（PID $($untracked -join ', ')）。" }
    $alive = @(Stop-ProcessTrees -ProcessIds @(@($trackedId | Where-Object { $_ }) + $untracked))
    if ($tunnel.State -and $trackedId -notin $alive) { Remove-StateJson -Name 'ext-tunnel.json' }
    if ($alive.Count) { Write-StopFailure -What '扩展隧道' -ProcessIds $alive; return $false }
    return $true
}

# The idle watchdog (bridge-watchdog.ps1) that start-bridge.ps1 started, if it still runs.
function Get-BridgeWatchdog {
    return (Get-TrackedProcess -State (Read-StateJson -Name 'watchdog.json'))
}

# Stops the watchdog watchdog.json tracks and any other watchdog of this checkout (never
# the one running this process). Drops watchdog.json only once its process is gone.
# Returns Stopped (it stopped at least one and none is left) and Failed (one survived).
function Stop-BridgeWatchdog {
    $process = Get-BridgeWatchdog
    $trackedId = if ($process) { $process.Id } else { 0 }
    $ids = @(@($trackedId | Where-Object { $_ }) + @(Find-UntrackedBridgeProcess -Kind watchdog -TrackedId $trackedId | ForEach-Object Id))
    $alive = @(Stop-ProcessTrees -ProcessIds $ids)
    if ($trackedId -notin $alive) { Remove-StateJson -Name 'watchdog.json' }
    if ($alive.Count) { Write-StopFailure -What '看门狗' -ProcessIds $alive }
    return [pscustomobject]@{ Stopped = ($ids.Count -gt 0 -and -not $alive.Count); Failed = [bool]$alive.Count }
}

# Asks the reasoning side to end its stale sshd sessions that still listen on the ports
# this side is about to forward (reasoning/clear-stale-listeners.sh, run over the same
# ssh login as the tunnels; the reasoning side's skill lives at
# ~/.claude/skills/local-offload). Never fails the caller: an older reasoning side without
# the script, or a failed ssh, is a warning. Returns Cleared (ports freed now), Busy (ports
# still held) and Kept (the reasons, one line per listener left alone).
function Clear-ReasoningListeners {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][int[]]$Ports)
    $result = [pscustomobject]@{ Ok = $false; Cleared = @(); Busy = @(); Kept = @() }
    $script = '$HOME/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh'
    $command = "s=`"$script`"; if [ -x `"`$s`" ]; then `"`$s`" $($Ports -join ' '); else echo MISSING=1; fi; echo __LOCAL_OFFLOAD_END__"
    $capture = Invoke-SshCapture -ReasoningHost $Config.reasoningHost -Command $command -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec 20
    if (-not $capture.Ok) {
        $reason = if ($capture.TimedOut) { 'timed out' } else { (($capture.Error + $capture.Output) -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) }
        Write-Host "警告：无法检查推理端端口 $($Ports -join ', ') 上残留的监听（ssh：$reason）。" -ForegroundColor Yellow
        return $result
    }
    foreach ($line in ($capture.Output -split "`r?`n")) {
        if ($line -match '^MISSING=') {
            Write-Host "警告：推理端没有 reasoning/clear-stale-listeners.sh（版本较旧），无法清理残留的端口监听。更新推理端：ssh $($Config.reasoningHost) ~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning" -ForegroundColor Yellow
            return $result
        }
        if ($line -match '^ERROR=(.*)$') {
            Write-Host "警告：推理端无法检查端口 $($Ports -join ', ') 上残留的监听：$($Matches[1])" -ForegroundColor Yellow
            return $result
        }
        if ($line -match '^CLEARED=(\d+) pid (\d+)') {
            $result.Cleared += [int]$Matches[1]
            Write-Host "已结束推理端残留的 sshd 会话（PID $($Matches[2])），释放 127.0.0.1:$($Matches[1])。"
        } elseif ($line -match '^BUSY=(\d+)') {
            $result.Busy += [int]$Matches[1]
        } elseif ($line -match '^KEPT=(.*)$') {
            $result.Kept += $Matches[1]
        }
    }
    foreach ($port in $result.Busy) {
        $why = @($result.Kept | Where-Object { $_ -like "$port *" })
        Write-Host "警告：推理端 127.0.0.1:$port 仍被占用，未自动清理：$($why -join '; ')" -ForegroundColor Yellow
    }
    $result.Ok = $true
    return $result
}

# The reasoning-side port an ssh -R refused ("remote port forwarding failed for listen
# port N"), from the last lines of a log; 0 when there is none. In a log that Start-DetachedCommand
# appends to, only the last start counts.
function Get-ForwardFailurePort {
    param([string]$LogPath, [int]$Lines = 20)
    if (-not $LogPath -or -not (Test-Path -LiteralPath $LogPath)) { return 0 }
    $text = (Get-Content -LiteralPath $LogPath -Tail $Lines -Encoding utf8 -ErrorAction SilentlyContinue) -join "`n"
    $text = [regex]::Split($text, '(?m)^===== .* =====\r?$')[-1]
    $match = [regex]::Matches($text, 'remote port forwarding failed for listen port (\d+)')
    if ($match.Count) { return [int]$match[$match.Count - 1].Groups[1].Value }
    return 0
}

# What to tell the user when the reasoning side refuses a forward.
function Write-ForwardFailureHint {
    param([Parameter(Mandatory)][int]$Port, [Parameter(Mandatory)]$Config)
    Write-Host "推理端 127.0.0.1:$Port 已被占用（多为上次连接断开后残留的 sshd 会话，推理端 sshd 要到 ClientAliveInterval × ClientAliveCountMax 之后才结束它）。" -ForegroundColor Yellow
    Write-Host "  查看与清理：ssh $($Config.reasoningHost) ~/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh $Port ；或等推理端超时后重新运行 start-bridge。" -ForegroundColor Yellow
}

# ---------------------------------------------------------------- tunnel verification
# A tunnel counts as up only once the reasoning side reached this computer through it: a
# running ssh.exe may still be connecting, or hold forwards that no longer work.
# Seconds to wait for a new main tunnel, for one that already ran, and for the extension tunnel.
$script:TunnelVerifySec = 45
$script:RunningTunnelVerifySec = 15
$script:ExtensionVerifySec = 25

# The remote command that connects to each port on the reasoning side's loopback: prints
# OPEN=<port> for each that accepts, and BANNER=1 when an SSH server answers on $SshPort. bash
# runs it (/dev/tcp), as the login shell may be another one. No double quotes: it passes
# through PowerShell and ssh.exe.
function Get-ForwardProbeCommand {
    param([Parameter(Mandatory)][int[]]$Ports, [int]$SshPort = 0)
    $checks = foreach ($port in $Ports) {
        $banner = if ($port -eq $SshPort) { ' && IFS= read -r -t 5 l <&3 && case $l in SSH-*) echo BANNER=1;; esac' } else { '' }
        "(exec 3<>/dev/tcp/127.0.0.1/$port && echo OPEN=$port$banner) 2>/dev/null; "
    }
    return "bash -c '$($checks -join '')echo __LOCAL_OFFLOAD_END__'"
}

# Whether the local sshd answers with its SSH banner.
function Test-LocalSshd {
    param([int]$Port = 22, [int]$TimeoutMs = 3000)
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        if (-not $client.ConnectAsync('127.0.0.1', $Port).Wait($TimeoutMs)) { return $false }
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutMs
        $buffer = [byte[]]::new(4)
        $read = 0
        while ($read -lt 4) {
            $count = $stream.Read($buffer, $read, 4 - $read)
            if ($count -le 0) { return $false }
            $read += $count
        }
        return ([System.Text.Encoding]::ASCII.GetString($buffer) -ceq 'SSH-')
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

# Checks forwarded ports once from the reasoning side. With -SshPort, that port must lead to
# the local sshd; the others only have to accept a connection (Chrome starts on demand).
# Returns State, Ports (the ones that failed), SshdOk (the local sshd; $null when not
# checked), Detail and Exited ($false). State:
#   ok             every port works
#   unreachable    no ssh connection to the reasoning side (Detail: why)
#   not-forwarded  connected, but Ports do not lead here: nothing listens, or a stale session does
#   no-sshd        the forwards work, but the local sshd does not answer
function Test-ReasoningForward {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int[]]$Ports,
        [int]$SshPort = 0,
        [int]$TimeoutSec = 20,
        [int]$WhileProcessId = 0
    )
    $result = [pscustomobject]@{ State = 'ok'; Ports = @(); SshdOk = $null; Detail = ''; Exited = $false }
    $capture = Invoke-SshCapture -ReasoningHost $Config.reasoningHost -Command (Get-ForwardProbeCommand -Ports $Ports -SshPort $SshPort) `
        -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec $TimeoutSec -WhileProcessId $WhileProcessId
    if (-not $capture.Ok) {
        $result.State = 'unreachable'
        $result.Ports = $Ports
        $last = ($capture.Error + "`n" + $capture.Output) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1
        $result.Detail = if ($last) { $last.Trim() } elseif ($capture.TimedOut) { 'ssh 超时' } else { "ssh 退出码 $($capture.ExitCode)" }
        return $result
    }
    $failed = @($Ports | Where-Object { $capture.Output -notmatch "(?m)^OPEN=$_\s*`$" })
    $silent = $SshPort -and $SshPort -notin $failed -and $capture.Output -notmatch '(?m)^BANNER=1\s*$'
    if (-not $failed.Count -and -not $silent) { return $result }
    if ($SshPort) {
        $result.SshdOk = Test-LocalSshd
        # It accepts connections but they do not reach the local sshd, which works.
        if ($silent -and $result.SshdOk) { $failed = @($SshPort) + $failed }
    }
    $result.Ports = $failed
    $result.State = if ($failed.Count) { 'not-forwarded' } else { 'no-sshd' }
    return $result
}

# Repeats Test-ReasoningForward until every port works, $TimeoutSec is over or the tunnel's
# process ends (Exited), and returns the last result.
function Wait-ReasoningForward {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int[]]$Ports,
        [int]$SshPort = 0,
        [Parameter(Mandatory)][int]$ProcessId,
        [Parameter(Mandatory)][int]$TimeoutSec
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $last = $null
    while ($true) {
        $left = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
        if ($last -and $left -lt 1) { return $last }
        $result = Test-ReasoningForward -Config $Config -Ports $Ports -SshPort $SshPort -TimeoutSec ([Math]::Clamp($left, 1, 20)) -WhileProcessId $ProcessId
        if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
            # An "ok" came from someone else's listener; a check cut short says nothing new.
            if ($last -and $result.State -in 'ok', 'unreachable') { $result = $last }
            elseif ($result.State -eq 'ok') { $result.State = 'not-forwarded'; $result.Ports = $Ports }
            $result.Exited = $true
            return $result
        }
        if ($result.State -eq 'ok') { return $result }
        $last = $result
        Start-Sleep -Seconds 1
    }
}

# Takes .state\start-bridge.lock, so that the watchdog, bridge-restart and the user's double
# click never start tunnels at the same time. Returns the open file: the lock ends when it is
# closed or this process exits. Throws when another start still holds it after $TimeoutSec.
function Enter-BridgeStartLock {
    param([int]$TimeoutSec = 120)
    $path = Join-Path (Get-StateDirectory) 'start-bridge.lock'
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $told = $false
    while ($true) {
        try {
            return [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) { throw "另一个 start-bridge.ps1 正在启动桥接，$TimeoutSec 秒内没有结束（锁文件 $path）。稍后再试。" }
            if (-not $told) { Write-Host '另一个 start-bridge.ps1 正在启动桥接，等待它结束 ...'; $told = $true }
            Start-Sleep -Milliseconds 500
        }
    }
}

# (Re)start the extensions' tunnel when its forwards changed or it is not running. An
# untracked tunnel of this checkout with exactly the wanted forwards is adopted; any other
# is stopped. Returns 0 once the reasoning side can connect to every port (or there is nothing
# to forward), 1 otherwise; -Failure then receives Ports (the ones that do not work) and
# Reason. A tunnel whose ports do not work keeps running and keeps its state file; so does the
# state file of one that lost its connection, for the watchdog to start it again.
function Start-ExtensionTunnel {
    param([Parameter(Mandatory)]$Config, [switch]$Force, [ref]$Failure)
    $specs = @(Get-ExtensionForwardSpecs -Config $Config)
    $ports = @($specs | ForEach-Object { Get-ForwardReasoningPort $_ })
    $tunnel = Get-ExtensionTunnel
    $wanted = ($specs -join ' ')
    $fail = {
        param([int[]]$FailedPorts, [string]$Reason)
        if ($Failure) { $Failure.Value = [pscustomobject]@{ Ports = $FailedPorts; Reason = $Reason } }
    }
    $describe = {
        param($Health)
        if ($Health.State -eq 'unreachable') { "无法确认端口转发，连不上推理端：$($Health.Detail)" }
        else { '扩展隧道在运行，但推理端连不上该端口；运行 ext-reload 重建扩展隧道' }
    }
    $runningId = 0
    if (-not $Force -and $specs.Count) {
        if ($tunnel.Process) {
            if ($tunnel.State.forwards -eq $wanted -and $tunnel.State.reasoningHost -eq $Config.reasoningHost) {
                $runningId = [int]$tunnel.Process.Id
                Write-Host "扩展隧道已在运行（PID $runningId）：$wanted"
            }
        } else {
            $orphans = @(Find-UntrackedBridgeProcess -Kind ext -Config $Config)
            if ($orphans.Count -eq 1 -and $orphans[0].Host -eq $Config.reasoningHost -and (Test-SameForwards $orphans[0].Specs $specs) -and $orphans[0].CreationDate) {
                $runningId = [int]$orphans[0].Id
                Write-StateJson -Name 'ext-tunnel.json' -Value ([pscustomobject]@{
                        pid           = $runningId
                        startedAt     = ([datetime]$orphans[0].CreationDate).ToString('o')
                        reasoningHost = $Config.reasoningHost
                        forwards      = $wanted
                    }) | Out-Null
                Write-Host "扩展隧道已在运行，但没有状态文件：已接管（PID $runningId）：$wanted"
            }
        }
    }
    if ($runningId) {
        $health = Wait-ReasoningForward -Config $Config -Ports $ports -ProcessId $runningId -TimeoutSec $script:RunningTunnelVerifySec
        if ($health.State -eq 'ok') { return 0 }
        if (-not $health.Exited) {
            $reason = & $describe $health
            Write-Host "警告：推理端端口 $($health.Ports -join '、')：$reason。" -ForegroundColor Yellow
            & $fail $health.Ports $reason
            return 1
        }
        Write-Host '扩展隧道的进程已结束，重新建立。'
    }
    if (-not (Stop-ExtensionTunnel -Config $Config)) {
        Write-Host '旧的扩展隧道仍在运行，未启动新的扩展隧道。' -ForegroundColor Yellow
        & $fail $ports '旧的扩展隧道未能停止，未启动新的扩展隧道'
        return 1
    }
    if (-not $specs.Count) { Write-Host '没有需要转发的扩展端口。'; return 0 }
    [void](Clear-ReasoningListeners -Config $Config -Ports $ports)
    $ssh = (Get-Command ssh -ErrorAction Stop).Source
    $arguments = @('-N', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30', '-o', 'ServerAliveCountMax=3', '-o', 'ConnectTimeout=15', '-o', 'BatchMode=yes')
    foreach ($spec in $specs) { $arguments += @('-R', $spec) }
    $arguments += $Config.reasoningHost
    $command = "& '$($ssh.Replace("'", "''"))' $(($arguments | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ' ')"
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $logPath = Join-Path (Get-LocalOffloadDir) 'ext-tunnel.log'
        $processId = Start-DetachedCommand -Name 'ext-tunnel' -Command $command -WorkingDirectory $env:USERPROFILE -LogPath $logPath -LogPathUsed ([ref]$logPath)
        if (-not $processId) {
            & $fail $ports '扩展隧道的进程未能创建'
            return 1
        }
        Write-StateJson -Name 'ext-tunnel.json' -Value ([pscustomobject]@{
                pid           = $processId
                startedAt     = (Get-Date).ToString('o')
                reasoningHost = $Config.reasoningHost
                forwards      = $wanted
            }) | Out-Null
        Start-Sleep -Seconds 3
        $health = Wait-ReasoningForward -Config $Config -Ports $ports -ProcessId $processId -TimeoutSec $script:ExtensionVerifySec
        if ($health.State -eq 'ok') {
            Write-Host "扩展隧道已启动（PID $processId）：$wanted"
            return 0
        }
        if (-not $health.Exited) {
            $reason = & $describe $health
            Write-Host "警告：推理端端口 $($health.Ports -join '、')：$reason。" -ForegroundColor Yellow
            & $fail $health.Ports $reason
            return 1
        }
        $failedPort = Get-ForwardFailurePort -LogPath $logPath
        if ($failedPort -and $attempt -eq 1 -and (Clear-ReasoningListeners -Config $Config -Ports @($failedPort)).Cleared -contains $failedPort) {
            Write-Host "推理端端口 $failedPort 已释放，重试一次扩展隧道。"
            continue
        }
        Write-Host "扩展隧道启动后退出。最近日志（$logPath）："
        Show-LogTail -Path $logPath -Lines 15
        if ($failedPort) {
            # Held by something else on the reasoning side: starting again would not help.
            Remove-StateJson -Name 'ext-tunnel.json'
            Write-ForwardFailureHint -Port $failedPort -Config $Config
            & $fail $ports "扩展隧道未能启动：推理端端口 $failedPort 已被占用"
        } else {
            & $fail $ports "扩展隧道的连接已结束，见 $logPath"
        }
        return 1
    }
    return 1
}

# The extensions' part of a bridge start: their tunnel, then the sync of the projects they
# need (-ResumeSync; -Mutagen is empty when it does not run). Never fails the caller. Returns
# Extensions (name, status and problems of each) and Warnings (not tied to one extension).
function Invoke-ExtensionStartup {
    param([Parameter(Mandatory)]$Config, [switch]$SkipTunnel, [switch]$ResumeSync, [string]$Mutagen)
    $failure = $null
    $warnings = @()
    if (-not $SkipTunnel) {
        try {
            if (@(Get-ExtensionForwardSpecs -Config $Config).Count -or (Get-ExtensionTunnel).State) {
                $output = @(Start-ExtensionTunnel -Config $Config -Failure ([ref]$failure) 6>&1)
                if (@($output | Where-Object { $_ -is [int] })[-1] -ne 0) {
                    $output | Where-Object { $_ -isnot [int] } | ForEach-Object { Write-Host $_ }
                    if (-not $failure -or -not @($failure.Ports).Count) { $warnings += '旧的扩展隧道未能停止（见上方输出）；主隧道不受影响。' }
                }
            }
        } catch {
            $failure = [pscustomobject]@{ Ports = @(Get-ExtensionForwardSpecs -Config $Config | ForEach-Object { Get-ForwardReasoningPort $_ }); Reason = "扩展隧道未能启动：$($_.Exception.Message)" }
        }
    }
    $extensions = foreach ($ext in (Get-Extensions -Config $Config)) {
        $problems = @()
        $parts = @()
        if ($ext.error) {
            $problems += "extension.json 无效：$($ext.error)"
        } elseif (-not $ext.enabled) {
            $parts += '已停用'
        } else {
            $ports = @($ext.forwards | ForEach-Object { $_.reasoningPort })
            $failed = @(if ($failure) { $ports | Where-Object { $_ -in $failure.Ports } })
            if ($failed.Count) { $problems += "推理端端口 $($failed -join '、') 不可用：$($failure.Reason)。" }
            elseif ($ports.Count) { $parts += $(if ($SkipTunnel) { '端口未转发（-SkipTunnel）' } else { "端口 $($ports -join '、') 已转发" }) }
            if ($ResumeSync -and $ext.syncProjects.Count) {
                $sync = Resume-ExtensionSync -Config $Config -Extension $ext -Mutagen $Mutagen
                if ($sync.Active.Count) { $parts += "同步 $($sync.Active -join '、')" }
                $problems += $sync.Problems
            }
            if (-not $parts.Count) { $parts += '已启用' }
        }
        [pscustomobject]@{ name = $ext.name; status = $(if ($problems.Count) { '有问题' } else { $parts -join '，' }); problems = $problems }
    }
    return [pscustomobject]@{ Extensions = @($extensions); Warnings = $warnings }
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

# Start ssh.exe (or another console program) with CREATE_NO_WINDOW: a console of its own that
# has no window, so nothing appears or takes the focus, and it is attached to no other
# process's console (sharing the console of conhost --headless kept that conhost, and the
# scheduled task it belongs to, running for as long as the tunnel ran). Its standard handles
# are pipes of its own whose other ends are closed at once: left unredirected, .NET hands it
# this process's handles, and a caller reading this process's output (bridge-restart.ps1)
# would wait for as long as the tunnel ran. An ssh.exe writes its errors to $ErrorLog
# through -E (emptied first); with -N and -n it uses neither standard stream. Returns the
# started process.
function Start-HeadlessProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [string]$ErrorLog
    )
    $info = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    if ($ErrorLog) {
        [System.IO.File]::WriteAllText($ErrorLog, '')
        $info.ArgumentList.Add('-E')
        $info.ArgumentList.Add($ErrorLog)
    }
    foreach ($argument in $ArgumentList) { $info.ArgumentList.Add($argument) }
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($info)
    $process.StandardInput.Close()
    $process.StandardOutput.Close()
    $process.StandardError.Close()
    return $process
}

# Register (or re-register) the scheduled task that runs bridge-restart.ps1 in the user's
# desktop session, where the bridge belongs (start-bridge.cmd runs there too). No trigger:
# run-task.ps1 -Task bridge-restart starts it. Returns the action's argument line.
function Register-BridgeRestartTask {
    $pwshPath = Get-PwshExecutable
    $restartScript = Join-Path (Get-LocalOffloadDir) 'bridge-restart.ps1'
    if (-not (Test-Path -LiteralPath $restartScript)) { throw "找不到 bridge-restart.ps1：$restartScript" }
    $argument = "--headless `"$pwshPath`" -NoProfile -NonInteractive -File `"$restartScript`""
    $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\conhost.exe') -Argument $argument -WorkingDirectory (Get-LocalOffloadDir)
    $principal = New-ScheduledTaskPrincipal -UserId (Get-UserIdentityName) -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    try {
        Register-ScheduledTask -TaskName $script:BridgeRestartTaskName -Action $action -Principal $principal `
            -Settings $settings -Description 'LocalOffload: 在交互式桌面会话中重启桥接（推理端 self-update 后由 run-task.ps1 -Task bridge-restart 触发）。' `
            -Force | Out-Null
    } catch {
        throw "注册计划任务 $($script:BridgeRestartTaskName) 失败：$($_.Exception.Message)"
    }
    return $argument
}

# A hash of the bridge's code files (BridgeCodeFiles) as they are on disk now.
function Get-BridgeCodeHash {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $buffer = New-Object System.IO.MemoryStream
        foreach ($name in $script:BridgeCodeFiles) {
            $path = Join-Path (Get-LocalOffloadDir) $name
            $bytes = if (Test-Path -LiteralPath $path) { [System.IO.File]::ReadAllBytes($path) } else { [byte[]]@() }
            $label = [System.Text.Encoding]::UTF8.GetBytes("$name`n$($bytes.Length)`n")
            $buffer.Write($label, 0, $label.Length)
            $buffer.Write($bytes, 0, $bytes.Length)
        }
        return ([System.BitConverter]::ToString($sha.ComputeHash($buffer.ToArray())) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

# The reasoning-side port of the rescue tunnel: rescueReversePort when configured, else the
# first port from sshReversePort + 100 up that no extension forwards (extensions written
# before v1.3.0 may already use the default).
function Get-RescueReversePort {
    param([Parameter(Mandatory)]$Config)
    $port = [int]$Config.rescueReversePort
    if ($Config.PSObject.Properties['rescuePortExplicit'] -and $Config.rescuePortExplicit) { return $port }
    $used = @{}
    try {
        foreach ($ext in @(Get-Extensions -Config $Config)) {
            foreach ($forward in @($ext.forwards)) { $used[[int]$forward.reasoningPort] = $true }
        }
    } catch { Write-Verbose $_.Exception.Message }
    foreach ($other in @($Config.sshReversePort, $Config.cdpPort)) { $used[[int]$other] = $true }
    while ($used.ContainsKey($port)) { $port++ }
    return $port
}

# Whether the running bridge runs older code than the checkout holds: bridge.json (written
# by start-bridge.ps1 when it starts the main tunnel) records the code hash it started with.
# Returns current (same code), stale (other code, a bridge started before bridge.json
# existed, or with -Config an untracked main tunnel) or down (no main tunnel runs).
function Get-BridgeCodeState {
    param($Config)
    $tunnel = Get-TrackedProcess -State (Read-StateJson -Name 'ssh-tunnel.json')
    if (-not $tunnel) {
        # A main tunnel this checkout does not track (left by an interrupted start, or
        # started from another checkout) runs unknown code.
        if ($Config -and @(Find-UntrackedBridgeProcess -Kind main -Config $Config).Count) { return 'stale' }
        return 'down'
    }
    $state = Read-StateJson -Name 'bridge.json'
    if (-not $state -or -not $state.PSObject.Properties['codeHash'] -or [int]$state.pid -ne $tunnel.Id) { return 'stale' }
    if ($state.codeHash -ne (Get-BridgeCodeHash)) { return 'stale' }
    return 'current'
}

# Seconds to wait before the next attempt after $Failures failed ones in a row: 5, 10, 20,
# 40, then 60.
function Get-ReconnectDelay {
    param([Parameter(Mandatory)][int]$Failures)
    if ($Failures -le 0) { return 0 }
    return [int][Math]::Min(60, 5 * [Math]::Pow(2, [Math]::Min($Failures, 10) - 1))
}

# Create (or overwrite) the desktop shortcuts "local-offload bridge" (start-bridge.cmd),
# "local-offload bridge (stop)" (stop-bridge.cmd) and "local-offload agent"
# (agent-terminal.cmd: a terminal on the reasoning side) for this checkout. Returns the
# .lnk paths, comma-separated.
function New-BridgeShortcutFile {
    $shell = New-Object -ComObject WScript.Shell
    $desktop = [Environment]::GetFolderPath('Desktop')
    $paths = foreach ($entry in @(
            @{ Name = 'local-offload bridge'; Script = 'start-bridge.cmd'; Icon = 'imageres.dll,170'
               Description = 'Start the local-offload bridge (sync, tunnel, GPU Chrome)' },
            @{ Name = 'local-offload bridge (stop)'; Script = 'stop-bridge.cmd'; Icon = 'shell32.dll,27'
               Description = 'Stop the local-offload bridge (tunnels, sync, debug Chrome)' },
            @{ Name = 'local-offload agent'; Script = 'agent-terminal.cmd'; Icon = 'imageres.dll,262'
               Description = 'Agent terminal on the reasoning side; reconnects after a lost connection' })) {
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

# ---------------------------------------------------------------- network proxy
# Optional proxy for every connection of this side: HTTP(S)_PROXY / ALL_PROXY for tasks,
# --cmd, self-update and downloads, and an ssh ProxyCommand (proxy-connect.cmd with Git for
# Windows' connect.exe) for the tunnel, Mutagen and every ssh call to the reasoning side.
# One URL, scheme://host:port (http, socks5, socks5h), in $env:LOCAL_OFFLOAD_PROXY_FILE,
# default %USERPROFILE%\.local-offload\proxy.url, written by working/proxy.ps1. No file or
# an empty one: direct connections (the default). The URL is private: nothing here prints
# it or copies it into another file (ssh config, launchers); readers open the file itself.
$script:SshProxyBegin = '# >>> local-offload proxy >>>'
$script:SshProxyEnd = '# <<< local-offload proxy <<<'
$script:ProxyVariables = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')

# %USERPROFILE%, else the profile folder .NET reports (sessions without the variable).
function Get-UserProfileDir {
    if ($env:USERPROFILE) { return $env:USERPROFILE }
    return [Environment]::GetFolderPath('UserProfile')
}

function Get-ProxyFilePath {
    if ($env:LOCAL_OFFLOAD_PROXY_FILE) { return $env:LOCAL_OFFLOAD_PROXY_FILE }
    return (Join-Path (Get-UserProfileDir) '.local-offload\proxy.url')
}

# scheme://host:port; host a name or IPv4 address; no credentials, no IPv6 literals.
function Test-ProxyUrl {
    param([AllowEmptyString()][string]$Url)
    if ($Url -notmatch '^(http|socks5|socks5h)://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?):([0-9]{1,5})/?$') { return $false }
    $port = [int]$Matches[4]
    return ($port -ge 1 -and $port -le 65535)
}

# The URL ('' for direct). Throws, without the contents, when the file is not a valid URL.
function Get-ProxyUrl {
    $path = Get-ProxyFilePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    $url = [string](Get-Content -LiteralPath $path -TotalCount 1 -ErrorAction Stop)
    $url = $url -replace '\s', ''
    if (-not $url) { return '' }
    if (-not (Test-ProxyUrl $url)) {
        throw "代理文件 $path 不是合法的代理 URL（scheme://host:port，http、socks5 或 socks5h）。请用户运行 working/proxy.ps1 set 修正，或 working/proxy.ps1 clear 改回直连。"
    }
    return $url
}

# direct, set or invalid. Safe to print.
function Get-ProxyState {
    try { if (Get-ProxyUrl) { return 'set' } else { return 'direct' } } catch { return 'invalid' }
}

# direct, reachable, unreachable or invalid. Safe to print: whether the proxy's port accepts
# a TCP connection within TimeoutMs, nothing about the proxy itself.
function Test-ProxyReachable {
    param([int]$TimeoutMs = 3000)
    try { $url = Get-ProxyUrl } catch { return 'invalid' }
    if (-not $url) { return 'direct' }
    $null = $url -match '^[a-z0-9]+://([^:/]+):([0-9]+)'
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync($Matches[1], [int]$Matches[2])
        if ($task.Wait($TimeoutMs) -and $client.Connected) { return 'reachable' }
        return 'unreachable'
    } catch {
        return 'unreachable'
    } finally {
        $client.Dispose()
    }
}

# The reasoning side's proxy state over ssh (reasoning/proxy.sh check): direct, reachable,
# unreachable, invalid, unsupported (it answered, but its version has no `check`) or unknown
# (no answer).
function Get-ReasoningProxyState {
    param([Parameter(Mandatory)][string]$ReasoningHost, [int]$TimeoutSec = 20)
    $command = 'bash ~/.claude/skills/local-offload/reasoning/proxy.sh check 2>/dev/null; echo __LOCAL_OFFLOAD_END__'
    $capture = Invoke-SshCapture -ReasoningHost $ReasoningHost -Command $command -Sentinel '__LOCAL_OFFLOAD_END__' -TimeoutSec $TimeoutSec
    if ($capture.Output -match '(?m)^PROXY=(direct|reachable|unreachable|invalid)\s*$') { return $Matches[1] }
    if ($capture.Ok) { return 'unsupported' }
    return 'unknown'
}

# One line for a proxy state, Chinese, without any proxy details.
function Format-ProxyState {
    param([Parameter(Mandatory)][string]$State)
    switch ($State) {
        'direct' { '直连' }
        'reachable' { '已配置，可连通' }
        'unreachable' { '已配置，无法连通' }
        'invalid' { '配置无效' }
        'unsupported' { '未知' }
        default { '未知（推理端未应答）' }
    }
}

# Sets the proxy variables in this process (children inherit them); clears them for direct
# so a stale value from the parent never applies. Throws on an invalid file: a silent direct
# connection would send the traffic another way than the user chose.
function Set-ProxyEnvironment {
    $url = Get-ProxyUrl
    foreach ($name in $script:ProxyVariables) {
        if ($url) { Set-Item -Path "env:$name" -Value $url } else { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
    }
    if ($url) {
        $env:NO_PROXY = 'localhost,127.0.0.1,::1'
        $env:no_proxy = $env:NO_PROXY
    }
}

# PowerShell lines for a detached launcher (Start-DetachedCommand) that set the proxy
# variables from the file when the launcher runs, so the URL is not written into it.
function Get-ProxyLauncherLines {
    if ((Get-ProxyState) -ne 'set') { return '' }
    $path = (Get-ProxyFilePath).Replace("'", "''")
    $names = ($script:ProxyVariables | ForEach-Object { "'$_'" }) -join ', '
    return @"
`$__proxy = ([string](Get-Content -LiteralPath '$path' -TotalCount 1 -ErrorAction SilentlyContinue)) -replace '\s', ''
if (`$__proxy) { foreach (`$__n in @($names)) { Set-Item -Path "env:`$__n" -Value `$__proxy }; `$env:NO_PROXY = 'localhost,127.0.0.1,::1'; `$env:no_proxy = `$env:NO_PROXY }
Remove-Variable __proxy -ErrorAction SilentlyContinue
"@
}

# connect.exe for the ssh ProxyCommand: $env:LOCAL_OFFLOAD_CONNECT, else the one Git for
# Windows ships, else one on PATH. $null when none is found.
function Get-ConnectExecutable {
    if ($env:LOCAL_OFFLOAD_CONNECT) {
        if (Test-Path -LiteralPath $env:LOCAL_OFFLOAD_CONNECT -PathType Leaf) { return $env:LOCAL_OFFLOAD_CONNECT }
        return $null
    }
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($git) {
        $root = Split-Path -Parent (Split-Path -Parent $git.Source)
        foreach ($relative in 'mingw64\bin\connect.exe', 'usr\bin\connect.exe') {
            $candidate = Join-Path $root $relative
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        }
    }
    $onPath = Get-Command connect.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($onPath) { return $onPath.Source }
    return $null
}

function Get-SshConfigPath {
    if ($env:LOCAL_OFFLOAD_SSH_CONFIG) { return $env:LOCAL_OFFLOAD_SSH_CONFIG }
    return (Join-Path (Get-UserProfileDir) '.ssh\config')
}

# The ssh config text without the local-offload proxy block.
function Remove-SshProxyBlockText {
    param([AllowEmptyString()][string]$Text)
    $pattern = '(?ms)^' + [regex]::Escape($script:SshProxyBegin) + '.*?^' + [regex]::Escape($script:SshProxyEnd) + '[^\n]*(\r?\n)?'
    return [regex]::Replace($Text, $pattern, '')
}

# Whether ~/.ssh/config holds the proxy block.
function Test-SshProxyBlock {
    $path = Get-SshConfigPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    return ((Get-Content -LiteralPath $path -Raw) -match ('(?m)^' + [regex]::Escape($script:SshProxyBegin)))
}

# Puts the proxy block at the top of ~/.ssh/config while a proxy is configured (set or
# invalid: the wrapper refuses an invalid one instead of connecting directly), and removes
# it for direct. The first value ssh reads wins, so the block goes first; its trailing
# `Host *` returns the lines after it to every host. The block names only the wrapper and
# connect.exe. A changed file is first copied aside (the path is printed); its ACL stays.
# Returns unchanged, added, updated, removed or no-connect.
function Sync-SshProxyBlock {
    param([Parameter(Mandatory)][string]$ReasoningHost, [switch]$Quiet)
    $path = Get-SshConfigPath
    $old = if (Test-Path -LiteralPath $path -PathType Leaf) { [System.IO.File]::ReadAllText($path) } else { '' }
    $base = Remove-SshProxyBlockText $old
    $hadBlock = ($base -ne $old)
    $new = $base
    if ((Get-ProxyState) -ne 'direct') {
        $connect = Get-ConnectExecutable
        if (-not $connect) {
            if (-not $Quiet) { Write-Host '错误：已配置代理，但找不到 connect.exe（Git for Windows 自带）。安装 Git for Windows，或设置 LOCAL_OFFLOAD_CONNECT。' -ForegroundColor Red }
            return 'no-connect'
        }
        $nl = if ($old -match "`r`n") { "`r`n" } else { "`n" }
        $sshHost = ($ReasoningHost -split '@')[-1]
        $wrapper = Join-Path (Get-LocalOffloadDir) 'proxy-connect.cmd'
        $block = @(
            $script:SshProxyBegin,
            '# Written by local-offload (working/proxy.ps1); the proxy itself is in proxy.url.',
            "Host $sshHost",
            "  ProxyCommand `"$wrapper`" `"$connect`" %h %p",
            'Host *',
            $script:SshProxyEnd
        ) -join $nl
        $new = $block + $nl + $base
    }
    if ($new -eq $old) { return 'unchanged' }
    if ($old) {
        $backup = '{0}.local-offload-bak-{1:yyyyMMdd-HHmmss}' -f $path, (Get-Date)
        Copy-Item -LiteralPath $path -Destination $backup -Force
        if (-not $Quiet) { Write-Host "已备份 ssh 配置：$backup" }
    } else {
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($path, $new, [System.Text.UTF8Encoding]::new($false))
    $result = if ($new -eq $base) { 'removed' } elseif ($hadBlock) { 'updated' } else { 'added' }
    if (-not $Quiet) { Write-Host "ssh 配置 $path：代理块 $result。" }
    return $result
}
