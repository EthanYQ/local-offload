# Services: long-running programs of a project (dev servers, APIs, watchers). Any number run at
# once, across projects and within one; config maxServices caps how many (0: no limit).
# Dot-sourced by run-task.ps1 after common.ps1. Kept out of common.ps1 on purpose: common.ps1 is
# bridge code (BridgeCodeFiles), and a change there needs a bridge restart.
#
# Definitions: config `services` (top level and per project, a project's entry overrides the
# top-level one of the same name), each a command string or { command, port, cwd, waitSec }.
# Without an explicit `dev`, every project has one: tasks.dev-start (or npm run dev) on the
# project's devServerPort.
# State: .state/services/<project>/<service>.json. Logs: logs/<project>/<service>.log.

$script:ServiceNamePattern = '^[A-Za-z0-9._-]+$'
$script:DefaultDevCommand = 'npm run dev -- --port {{port}} --host 127.0.0.1 --strictPort'

# LOCAL_OFFLOAD_SERVICES_ROOT (tests): state in <root>\state, logs in <root>\logs.
function Get-ServiceStateRoot {
    $root = if ($env:LOCAL_OFFLOAD_SERVICES_ROOT) { Join-Path $env:LOCAL_OFFLOAD_SERVICES_ROOT 'state' }
    else { Join-Path (Get-StateDirectory) 'services' }
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    return $root
}

function Get-ServiceLogRoot {
    if ($env:LOCAL_OFFLOAD_SERVICES_ROOT) { return (Join-Path $env:LOCAL_OFFLOAD_SERVICES_ROOT 'logs') }
    return (Join-Path (Get-LocalOffloadDir) 'logs')
}

function Get-ServiceStatePath {
    param([string]$Project, [string]$Service)
    return (Join-Path (Join-Path (Get-ServiceStateRoot) $Project) "$Service.json")
}

function Get-ServiceDefaultLog {
    param([string]$Project, [string]$Service)
    return (Join-Path (Join-Path (Get-ServiceLogRoot) $Project) "$Service.log")
}

function Read-ServiceState {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json) } catch { return $null }
}

function Write-ServiceState {
    param([string]$Project, [string]$Service, $Value)
    $path = Get-ServiceStatePath $Project $Service
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($path, ($Value | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
}

function Remove-ServiceState {
    param([string]$Project, [string]$Service)
    $path = Get-ServiceStatePath $Project $Service
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}

# The dev server's state from before services (.state/vite.json) becomes the `dev` service of
# its project. Safe to repeat.
function Move-LegacyDevState {
    param($Config)
    $legacy = Join-Path (Get-StateDirectory) 'vite.json'
    if ($env:LOCAL_OFFLOAD_SERVICES_ROOT) { $legacy = Join-Path $env:LOCAL_OFFLOAD_SERVICES_ROOT 'vite.json' }
    if (-not (Test-Path -LiteralPath $legacy)) { return }
    $state = Read-ServiceState $legacy
    $project = if ($state -and $state.PSObject.Properties['project'] -and $state.project) { [string]$state.project }
    elseif ($Config -and $Config.projects.Count) { $Config.projects[0].name }
    if ($state -and $project -and $project -match $script:ServiceNamePattern -and
        -not (Test-Path -LiteralPath (Get-ServiceStatePath $project 'dev'))) {
        $state | Add-Member -NotePropertyName project -NotePropertyValue $project -Force
        $state | Add-Member -NotePropertyName service -NotePropertyValue 'dev' -Force
        Write-ServiceState $project 'dev' $state
    }
    Remove-Item -LiteralPath $legacy -Force -ErrorAction SilentlyContinue
}

# Placeholders in a service or task command: {{port}} (the service's own port),
# {{port:<service>}} (another service of the same project), {{devServerPort}}, {{project}},
# {{workingProjectPath}}, {{reasoningProjectPath}}. Then every 127.0.0.1:<port> or
# localhost:<port> that names a port the project moved (Get-PortRewrites) gets the new port.
function Expand-ProjectCommand {
    param([string]$Command, $ProjectEntry, $Ports, [int]$Port = 0, $Rewrites = $null)
    $text = $Command.
        Replace('{{port}}', [string]$Port).
        Replace('{{devServerPort}}', [string]$Ports['dev']).
        Replace('{{project}}', [string]$ProjectEntry.name).
        Replace('{{workingProjectPath}}', $ProjectEntry.workingPath).
        Replace('{{reasoningProjectPath}}', $ProjectEntry.reasoningPath)
    $text = [regex]::Replace($text, '\{\{port:([A-Za-z0-9._-]+)\}\}', {
            param($m)
            $name = $m.Groups[1].Value
            if ($Ports.Contains($name) -and $Ports[$name]) { return [string]$Ports[$name] }
            return $m.Value
        })
    if ($Rewrites -and $Rewrites.Count) {
        $text = [regex]::Replace($text, '(?<=\b(?:127\.0\.0\.1|localhost):)(\d{1,5})(?!\d)', {
                param($m)
                $key = [int]$m.Value
                if ($Rewrites.ContainsKey($key)) { return [string]$Rewrites[$key] }
                return $m.Value
            })
    }
    return $text
}

# The project's dev server port: its own devServerPort, else the top-level one.
function Get-ProjectDevPort {
    param($Config, $ProjectEntry)
    if ($ProjectEntry.devServerPort) { return [int]$ProjectEntry.devServerPort }
    return [int]$Config.globalDevServerPort
}

# A port the project was given for one of its services (config `ports`), or 0.
function Get-AssignedPort {
    param($ProjectEntry, [string]$Name)
    if (-not ($ProjectEntry.PSObject.Properties['ports'] -and $ProjectEntry.ports)) { return 0 }
    $property = $ProjectEntry.ports.PSObject.Properties[$Name]
    if (-not $property) { return 0 }
    try { return [int]$property.Value } catch { return 0 }
}

# Every service of a project before placeholders are expanded, in definition order (`dev`
# first when it is implicit): objects with name, value (the definition), configured (its own
# port: the definition's, for dev the project's devServerPort) and port (the one it uses: an
# assigned port, else the configured one).
function Get-ServicePlan {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$ProjectEntry)
    $devPort = Get-ProjectDevPort $Config $ProjectEntry
    $table = Get-ProjectTable $Config $ProjectEntry services
    $items = New-Object System.Collections.Generic.List[object]
    if (-not $table.PSObject.Properties['dev']) {
        $tasks = Get-ProjectTable $Config $ProjectEntry tasks
        $devTask = $tasks.PSObject.Properties['dev-start']
        $items.Add([pscustomobject]@{ name = 'dev'; value = $(if ($devTask -and $devTask.Value) { $devTask.Value } else { $script:DefaultDevCommand }) })
    }
    foreach ($property in $table.PSObject.Properties) { $items.Add([pscustomobject]@{ name = $property.Name; value = $property.Value }) }
    foreach ($item in $items) {
        $configured = 0
        if ($item.value -is [System.Management.Automation.PSCustomObject]) {
            try { $configured = [int](Get-ConfigProperty $item.value 'port' 0) } catch { $configured = -1 }
        }
        if ($item.name -eq 'dev' -and -not $configured) { $configured = $devPort }
        $assigned = Get-AssignedPort $ProjectEntry $item.name
        $item | Add-Member -NotePropertyName configured -NotePropertyValue $configured
        $item | Add-Member -NotePropertyName port -NotePropertyValue $(if ($assigned -gt 0 -and $configured -gt 0) { $assigned } else { $configured })
    }
    return $items.ToArray()
}

# The ports a project's services use, by name (dev always present).
function Get-ProjectPortTable {
    param($Config, $ProjectEntry)
    $ports = [ordered]@{ dev = Get-ProjectDevPort $Config $ProjectEntry }
    foreach ($item in (Get-ServicePlan $Config $ProjectEntry)) { if ($item.port -gt 0) { $ports[$item.name] = [int]$item.port } }
    return $ports
}

# Literal ports in a project's commands that point at a port the project does not use:
# old port -> new port. A workspace made from another project maps each of the base's
# service ports to its own; any project maps a configured port it was moved off.
function Get-PortRewrites {
    param($Config, $ProjectEntry)
    $map = @{}
    $plan = Get-ServicePlan $Config $ProjectEntry
    $base = Get-BaseProject $Config $ProjectEntry
    if ($base) {
        $basePorts = Get-ProjectPortTable $Config $base
        foreach ($item in $plan) {
            if ($item.port -gt 0 -and $basePorts.Contains($item.name) -and $basePorts[$item.name] -ne $item.port) {
                $map[[int]$basePorts[$item.name]] = [int]$item.port
            }
        }
    }
    foreach ($item in $plan) {
        if ($item.configured -gt 0 -and $item.port -ne $item.configured -and -not $map.ContainsKey([int]$item.configured)) {
            $map[[int]$item.configured] = [int]$item.port
        }
    }
    return $map
}

# A task command of the active project with its placeholders and moved ports filled in.
function Expand-TaskCommand {
    param([string]$Command, $Config)
    $entry = if ($Config.PSObject.Properties['projects'] -and $Config.project) { Select-ConfigProject -Config $Config -Name $Config.project }
    if (-not $entry) {
        return $Command.
            Replace('{{devServerPort}}', [string]$Config.devServerPort).
            Replace('{{workingProjectPath}}', $Config.workingProjectPath).
            Replace('{{reasoningProjectPath}}', $Config.reasoningProjectPath)
    }
    $ports = Get-ProjectPortTable $Config $entry
    return (Expand-ProjectCommand -Command $Command -ProjectEntry $entry -Ports $ports -Port $ports['dev'] -Rewrites (Get-PortRewrites $Config $entry))
}

# Every service of a project, in definition order (`dev` first when it is implicit): objects
# with project, name, command (placeholders expanded), port (0: none), cwd, waitSec (0: the
# caller's default) and error (a definition that cannot be used).
function Get-ProjectServices {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$ProjectEntry)
    $plan = Get-ServicePlan $Config $ProjectEntry
    $ports = Get-ProjectPortTable $Config $ProjectEntry
    $rewrites = Get-PortRewrites $Config $ProjectEntry
    return @(foreach ($item in $plan) { ConvertTo-ServiceDefinition $item $ProjectEntry $ports $rewrites })
}

function ConvertTo-ServiceDefinition {
    param($Item, $ProjectEntry, $Ports, $Rewrites)
    $Name = $Item.name
    $Value = $Item.value
    $definition = [pscustomobject]@{
        project = $ProjectEntry.name
        name    = $Name
        command = ''
        port    = 0
        cwd     = $ProjectEntry.workingPath
        waitSec = 0
        error   = ''
    }
    if ($Name -notmatch $script:ServiceNamePattern) { $definition.error = "服务名只能用字母、数字和 . _ -：$Name"; return $definition }
    $command = ''
    if ($Value -is [string]) {
        $command = $Value
    } elseif ($Value -is [System.Management.Automation.PSCustomObject]) {
        $command = [string](Get-ConfigProperty $Value 'command' '')
        try {
            $definition.waitSec = [int](Get-ConfigProperty $Value 'waitSec' 0)
        } catch { $definition.error = "服务 $Name 的 port / waitSec 不是整数"; return $definition }
        if ($Item.configured -lt 0) { $definition.error = "服务 $Name 的 port / waitSec 不是整数"; return $definition }
        $cwd = [string](Get-ConfigProperty $Value 'cwd' '')
        if ($cwd) { $definition.cwd = if ([System.IO.Path]::IsPathRooted($cwd)) { $cwd } else { Join-Path $ProjectEntry.workingPath $cwd } }
    }
    $definition.port = [int]$Item.port
    if ($definition.port -lt 0 -or $definition.port -gt 65535) { $definition.error = "服务 $Name 的端口无效：$($definition.port)"; return $definition }
    if ([string]::IsNullOrWhiteSpace($command)) { $definition.error = "服务 $Name 没有 command"; return $definition }
    $definition.command = Expand-ProjectCommand -Command $command -ProjectEntry $ProjectEntry -Ports $Ports -Port $definition.port -Rewrites $Rewrites
    return $definition
}

function Get-ServiceDefinition {
    param($Config, $ProjectEntry, [string]$Name)
    return (Get-ProjectServices $Config $ProjectEntry | Where-Object { $_.name -eq $Name } | Select-Object -First 1)
}

# Every service with a state file: objects with project, name, port, state, process (the live
# tracked process, or $null). State files whose process is gone are removed unless -Keep.
function Get-ServiceInstances {
    param([switch]$Keep)
    $root = Get-ServiceStateRoot
    foreach ($file in @(Get-ChildItem -LiteralPath $root -Filter '*.json' -Recurse -File -ErrorAction SilentlyContinue | Sort-Object FullName)) {
        $state = Read-ServiceState $file.FullName
        $project = Split-Path -Leaf (Split-Path -Parent $file.FullName)
        $process = if ($state) { Get-TrackedProcess -State $state } else { $null }
        if (-not $process -and -not $Keep) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
            continue
        }
        [pscustomobject]@{
            project = $project
            name    = $file.BaseName
            port    = if ($state -and $state.PSObject.Properties['port']) { [int]$state.port } else { 0 }
            state   = $state
            process = $process
        }
    }
}

function Format-ServiceId { param($Item) return "$($Item.project)/$($Item.name)" }

# Stops one service's tracked process tree and drops its state. $false when it survived.
function Stop-ServiceInstance {
    param([string]$Project, [string]$Service)
    $state = Read-ServiceState (Get-ServiceStatePath $Project $Service)
    $process = Get-TrackedProcess -State $state
    if ($process) {
        Write-Host "停止服务 $Project/$Service（PID $($process.Id)）..."
        if (-not (Stop-ProcessTree -ProcessId $process.Id)) {
            Write-StopFailure -What "服务 $Project/$Service" -ProcessIds @($process.Id)
            return $false
        }
    } elseif ($state) {
        Write-Host "服务 $Project/$Service 记录的进程已不存在（PID $($state.pid)），清理状态。"
    }
    Remove-ServiceState $Project $Service
    return $true
}

function Wait-PortFree {
    param([int]$Port, [int]$Seconds = 10)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Test-TcpPort -Port $Port) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
}

function Invoke-ServiceStart {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Definition, [int]$WaitSec = 20, [int]$Lines = 50)
    Move-LegacyDevState $Config
    $id = "$($Definition.project)/$($Definition.name)"
    if ($Definition.error) { Write-Host "服务定义无效：$($Definition.error)"; return 1 }
    $port = [int]$Definition.port

    $instances = @(Get-ServiceInstances)
    $self = $instances | Where-Object { $_.project -eq $Definition.project -and $_.name -eq $Definition.name } | Select-Object -First 1
    if ($self) {
        if (-not $port -or (Test-TcpPort -Port $port)) {
            Write-Host "服务 $id 已在运行（PID $($self.process.Id)$(if ($port) { "，端口 $port" })）。"
            return 0
        }
        Write-Host "服务 $id 已启动（PID $($self.process.Id)），等待端口 $port ..."
        return (Wait-ServiceReady -Definition $Definition -ProcessId $self.process.Id -LogPath ([string]$self.state.log) -WaitSec $WaitSec -Lines $Lines)
    }

    # The port belongs to the new service: another service of the same project on it is
    # stopped first. Another workspace's service is never stopped (each project has ports of
    # its own: Update-ProjectPorts).
    if ($port) {
        $foreign = @($instances | Where-Object { $_.port -eq $port -and $_.project -ne $Definition.project })
        if ($foreign.Count) {
            Write-Host "PORT_BUSY=$port`t$(Format-ServiceId $foreign[0])"
            Write-Host "端口 $port 由另一个项目的服务 $(Format-ServiceId $foreign[0]) 使用，未启动 $id，也没有停止它。"
            return 1
        }
        foreach ($other in @($instances | Where-Object { $_.port -eq $port })) {
            Write-Host "端口 $port 由服务 $(Format-ServiceId $other) 使用，先停止它。"
            if (-not (Stop-ServiceInstance $other.project $other.name)) { return 1 }
            Wait-PortFree $port
        }
        $instances = @(Get-ServiceInstances)
        if (Test-TcpPort -Port $port) {
            Write-Host "端口 $port 已在监听（不是 local-offload 启动的服务），未启动 $id。"
            return 0
        }
    }

    if ($Config.maxServices -gt 0 -and $instances.Count -ge $Config.maxServices) {
        Write-Host "SERVICES_FULL=$($Config.maxServices)"
        Write-Host "RUNNING=$(($instances | ForEach-Object { Format-ServiceId $_ }) -join ',')"
        Write-Host "已有 $($instances.Count) 个服务在运行（maxServices=$($Config.maxServices)），未启动 $id：先用 svc-stop 停止一个。"
        return 3
    }

    if (-not (Test-Path -LiteralPath $Definition.cwd -PathType Container)) { Write-Host "服务 $id 的目录不存在：$($Definition.cwd)"; return 1 }
    $logPath = Get-ServiceDefaultLog $Definition.project $Definition.name
    $logDir = Split-Path -Parent $logPath
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    $processId = Start-DetachedCommand -Name "svc+$($Definition.project)+$($Definition.name)" -Command $Definition.command -WorkingDirectory $Definition.cwd -LogPath $logPath -LogPathUsed ([ref]$logPath)
    if (-not $processId) { return 1 }
    Write-ServiceState $Definition.project $Definition.name ([pscustomobject]@{
            project   = $Definition.project
            service   = $Definition.name
            pid       = $processId
            port      = $port
            command   = $Definition.command
            cwd       = $Definition.cwd
            startedAt = (Get-Date).ToString('o')
            log       = $logPath
        })
    Write-Host "已启动服务 $id（PID $processId），日志：$logPath"
    return (Wait-ServiceReady -Definition $Definition -ProcessId $processId -LogPath $logPath -WaitSec $WaitSec -Lines $Lines)
}

# Ready: the port listens, or (no port) the process still runs after a moment.
function Wait-ServiceReady {
    param($Definition, [int]$ProcessId, [string]$LogPath, [int]$WaitSec, [int]$Lines)
    $port = [int]$Definition.port
    if (-not $port) {
        Start-Sleep -Seconds 1
        if (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) { Write-Host "服务 $($Definition.project)/$($Definition.name) 在运行。"; return 0 }
        Write-Host '进程已退出。最近日志：'
        Show-LogTail -Path $LogPath -Lines $Lines
        return 1
    }
    $deadline = (Get-Date).AddSeconds($WaitSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-TcpPort -Port $port) { Write-Host "服务监听：http://127.0.0.1:$port"; return 0 }
        if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
    }
    if (Test-TcpPort -Port $port) { Write-Host "服务监听：http://127.0.0.1:$port"; return 0 }
    if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
        Write-Host '进程已退出。最近日志：'
        Show-LogTail -Path $LogPath -Lines $Lines
        return 1
    }
    Write-Host "进程已启动，但 ${WaitSec}s 内端口 $port 尚未监听（可能仍在编译）。最近日志："
    Show-LogTail -Path $LogPath -Lines $Lines
    return 0
}

function Invoke-ServiceStop {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Definition)
    Move-LegacyDevState $Config
    $id = "$($Definition.project)/$($Definition.name)"
    $statePath = Get-ServiceStatePath $Definition.project $Definition.name
    $state = Read-ServiceState $statePath
    $port = if ($state -and $state.PSObject.Properties['port'] -and $state.port) { [int]$state.port } else { [int]$Definition.port }
    $stopped = [bool](Get-TrackedProcess -State $state)
    if (-not (Stop-ServiceInstance $Definition.project $Definition.name)) { return 1 }
    if (-not $port) {
        Write-Host $(if ($stopped) { "服务 $id 已停止。" } else { "服务 $id 没有在运行。" })
        return 0
    }

    # Something still on the port: stop it when it looks like this project's (its command line
    # names the project folder, or vite), unless another service of ours owns the port.
    $owner = Get-ServiceInstances | Where-Object { $_.port -eq $port } | Select-Object -First 1
    if ($owner) {
        Write-Host "端口 $port 由服务 $(Format-ServiceId $owner) 使用，未处理。"
        Write-Host $(if ($stopped) { "服务 $id 已停止。" } else { "服务 $id 没有在运行。" })
        return 0
    }
    Start-Sleep -Milliseconds 800
    $projectPath = (Select-ConfigProject -Config $Config -Name $Definition.project).workingPath
    foreach ($listener in @(Get-PortListener -Port $port)) {
        $listenerPid = [int]$listener.OwningProcess
        $commandLine = Get-ProcessCommandLine -ProcessId $listenerPid
        $looksLikeOurs = $commandLine -and (
            ($projectPath -and $commandLine.IndexOf($projectPath, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
            $commandLine -match 'vite')
        if (-not $looksLikeOurs) {
            Write-Host "端口 $port 被 PID $listenerPid 占用，但无法确认属于本项目，未自动停止。"
            Write-Host "命令行：$commandLine"
            return 1
        }
        Write-Host "端口 $port 仍被 PID $listenerPid 占用，按项目/Vite 特征停止。"
        [void](Stop-ProcessTree -ProcessId $listenerPid)
        $stopped = $true
    }
    Start-Sleep -Milliseconds 500
    if (Test-TcpPort -Port $port) { Write-Host "端口 $port 仍在监听。"; return 1 }
    Write-Host $(if ($stopped) { "服务 $id 已停止。" } else { "服务 $id 没有在运行。" })
    return 0
}

# Stops every service of a project: the defined ones and any other with a state file.
function Stop-ProjectServices {
    param($Config, $ProjectEntry, [switch]$PortFallback)
    Move-LegacyDevState $Config
    $code = 0
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($item in @(Get-ServiceInstances -Keep | Where-Object { $_.project -eq $ProjectEntry.name })) { $names.Add($item.name) }
    if ($PortFallback) {
        foreach ($definition in (Get-ProjectServices $Config $ProjectEntry)) { if (-not $names.Contains($definition.name)) { $names.Add($definition.name) } }
    }
    foreach ($name in $names) {
        if ($PortFallback) {
            $definition = Get-ServiceDefinition $Config $ProjectEntry $name
            if (-not $definition) { $definition = [pscustomobject]@{ project = $ProjectEntry.name; name = $name; port = 0 } }
            if ((Invoke-ServiceStop -Config $Config -Definition $definition) -ne 0) { $code = 1 }
        } elseif (-not (Stop-ServiceInstance $ProjectEntry.name $name)) { $code = 1 }
    }
    if (-not $names.Count) { Write-Host "项目 $($ProjectEntry.name) 没有在运行的服务。" }
    return $code
}

# Stops every service whose folder is $Path or inside it.
function Stop-ServicesIn {
    param($Config, [string]$Path)
    Move-LegacyDevState $Config
    $prefix = [System.IO.Path]::GetFullPath($Path).TrimEnd('\') + '\'
    foreach ($item in @(Get-ServiceInstances)) {
        $cwd = if ($item.state.PSObject.Properties['cwd']) { [string]$item.state.cwd } else { '' }
        if (-not $cwd) { continue }
        if (([System.IO.Path]::GetFullPath($cwd).TrimEnd('\') + '\').StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            [void](Stop-ServiceInstance $item.project $item.name)
        }
    }
}

function Show-ServiceLogs {
    param($Config, $Definition, [int]$Lines = 50)
    Move-LegacyDevState $Config
    $state = Read-ServiceState (Get-ServiceStatePath $Definition.project $Definition.name)
    $logPath = Get-ServiceDefaultLog $Definition.project $Definition.name
    # A start writes to a log of its own when the usual one was held by another process.
    if ($state -and $state.PSObject.Properties['log'] -and $state.log -and (Test-Path -LiteralPath $state.log)) { $logPath = [string]$state.log }
    elseif (-not (Test-Path -LiteralPath $logPath) -and $Definition.name -eq 'dev') {
        $legacy = Join-Path (Get-LocalOffloadDir) 'vite.log'
        if (Test-Path -LiteralPath $legacy) { $logPath = $legacy }
    }
    if (-not (Test-Path -LiteralPath $logPath)) { Write-Host "暂无日志：$logPath"; return 0 }
    Write-Host "----- $logPath (last $Lines lines) -----"
    Get-Content -LiteralPath $logPath -Tail $Lines -Encoding utf8 | Out-Host
    return 0
}

# SERVICE=<project>/<name><TAB><port><TAB>running|stopped<TAB><pid> for every defined service
# and every other one still running; then MAX_SERVICES=, RUNNING= and one PORT_CONFLICT= per
# port that more than one defined service uses.
function Show-ServiceList {
    param($Config, $Only = $null)
    Move-LegacyDevState $Config
    $all = @(Get-ServiceInstances)
    $running = if ($Only) { @($all | Where-Object { $_.project -eq $Only.name }) } else { $all }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $byPort = [ordered]@{}
    foreach ($project in $(if ($Only) { @($Only) } else { $Config.projects })) {
        foreach ($definition in (Get-ProjectServices $Config $project)) {
            $id = "$($definition.project)/$($definition.name)"
            [void]$seen.Add($id)
            $item = $running | Where-Object { (Format-ServiceId $_) -eq $id } | Select-Object -First 1
            $port = if ($item -and $item.port) { $item.port } else { $definition.port }
            $status = if ($item) { 'running' } elseif ($definition.error) { "invalid: $($definition.error)" } else { 'stopped' }
            Write-Host "SERVICE=$id`t$(if ($port) { $port } else { '-' })`t$status`t$(if ($item) { $item.process.Id } else { '-' })"
            if ($definition.port) {
                # String keys: an int indexes an ordered dictionary by position.
                $key = [string]$definition.port
                if (-not $byPort.Contains($key)) { $byPort[$key] = New-Object System.Collections.Generic.List[string] }
                $byPort[$key].Add($id)
            }
        }
    }
    foreach ($item in $running) {
        $id = Format-ServiceId $item
        if ($seen.Contains($id)) { continue }
        Write-Host "SERVICE=$id`t$(if ($item.port) { $item.port } else { '-' })`trunning`t$($item.process.Id)"
    }
    Write-Host "MAX_SERVICES=$($Config.maxServices)"
    # maxServices counts every project's services.
    Write-Host "RUNNING=$($all.Count)"
    foreach ($port in $byPort.Keys) {
        if ($byPort[$port].Count -gt 1) { Write-Host "PORT_CONFLICT=$port`t$($byPort[$port] -join ',')" }
    }
    return 0
}

# The service listening on (or configured for) $Port: in $Current (the caller's project) first;
# else the only one in all projects; else the running one among several. $null when none or
# when it is ambiguous.
function Find-ServiceByPort {
    param($Config, [int]$Port, $Current)
    if ($Current) {
        $match = @(Get-ProjectServices $Config $Current | Where-Object { $_.port -eq $Port -and -not $_.error } | Sort-Object name)
        if ($match.Count -gt 1) {
            # Several of this project's services share the port: the running one, else dev, else the first by name.
            $running = @(Get-ServiceInstances | Where-Object { $_.project -eq $Current.name -and $_.port -eq $Port })
            $pick = if ($running.Count) { $match | Where-Object { $_.name -eq $running[0].name } | Select-Object -First 1 }
            if (-not $pick) { $pick = $match | Where-Object { $_.name -eq 'dev' } | Select-Object -First 1 }
            if ($pick) { return $pick }
        }
        if ($match.Count) { return $match[0] }
    }
    $all = @(foreach ($project in $Config.projects) { Get-ProjectServices $Config $project | Where-Object { $_.port -eq $Port -and -not $_.error } })
    if ($all.Count -eq 1) { return $all[0] }
    if ($all.Count -gt 1) {
        $running = @(Get-ServiceInstances | Where-Object { $_.port -eq $Port })
        if ($running.Count -eq 1) {
            return ($all | Where-Object { $_.project -eq $running[0].project -and $_.name -eq $running[0].name } | Select-Object -First 1)
        }
    }
    return $null
}

# A free port from $Start up: not in $Taken (a set of ports), not the CDP port, nothing
# listening. 0 when there is none.
function Get-FreePort {
    param($Config, [int]$Start, $Taken)
    for ($port = [Math]::Max(1024, $Start); $port -le 65535; $port++) {
        if ($port -eq [int]$Config.cdpPort -or ($Taken -and $Taken.Contains($port))) { continue }
        if (Test-TcpPort -Port $port -TimeoutMilliseconds 200) { continue }
        return $port
    }
    return 0
}

# A free dev server port for a new project: from the top-level devServerPort up, one that no
# project or service uses and nothing listens on.
function Get-FreeDevPort {
    param($Config)
    $used = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($project in $Config.projects) {
        foreach ($item in (Get-ServicePlan $Config $project)) { if ($item.port -gt 0) { [void]$used.Add([int]$item.port) } }
    }
    return (Get-FreePort $Config ([int]$Config.globalDevServerPort) $used)
}

# Every workspace gets ports of its own: a service port that an earlier project already uses
# moves to a free port, recorded in the project's `ports` and saved. Projects not made from
# another come first, in list order, so a base project keeps its ports and its worktrees move.
# Services of one project that share a port keep sharing the new one. $true when it saved.
function Update-ProjectPorts {
    param([Parameter(Mandatory)]$Config, [switch]$NoSave)
    $taken = @{}
    foreach ($port in @($Config.sshReversePort, $Config.rescueReversePort)) { if ($port) { $taken[[int]$port] = '' } }
    $ordered = @($Config.projects | Where-Object { -not (Get-BaseProject $Config $_) }) + @($Config.projects | Where-Object { Get-BaseProject $Config $_ })
    $changed = $false
    foreach ($project in $ordered) {
        $moved = @{}
        $own = New-Object 'System.Collections.Generic.HashSet[int]'
        foreach ($item in (Get-ServicePlan $Config $project)) {
            $port = [int]$item.port
            if ($port -le 0) { continue }
            $owner = if ($taken.ContainsKey($port)) { $taken[$port] } else { $null }
            if ($null -ne $owner -and $owner -ne $project.name -and -not $own.Contains($port)) {
                if (-not $moved.ContainsKey($port)) {
                    $keys = New-Object 'System.Collections.Generic.HashSet[int]'
                    foreach ($key in $taken.Keys) { [void]$keys.Add([int]$key) }
                    $free = Get-FreePort $Config ($port + 1) $keys
                    if (-not $free) { continue }
                    $moved[$port] = $free
                }
                $port = [int]$moved[$port]
                if (-not ($project.PSObject.Properties['ports'] -and $project.ports)) {
                    $project | Add-Member -NotePropertyName ports -NotePropertyValue ([pscustomobject]@{}) -Force
                }
                $project.ports | Add-Member -NotePropertyName $item.name -NotePropertyValue $port -Force
                $changed = $true
            }
            $taken[$port] = $project.name
            [void]$own.Add($port)
        }
    }
    if ($changed -and -not $NoSave) { Save-ConfigProjects -Config $Config }
    return $changed
}
