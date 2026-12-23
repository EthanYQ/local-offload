#Requires -Version 7.0
<#
.SYNOPSIS
    Keeps the bridge up: opens the tunnels again after a lost connection, and stops the bridge
    (stop-bridge.ps1) once it has been idle for tunnelIdleHours.

.DESCRIPTION
    start-bridge.ps1 starts this script in the background when tunnelReconnect (default true)
    is on or tunnelIdleHours is above 0 in config.local.json; stop-bridge.ps1 stops it, before
    it stops the tunnels.

    Reconnecting (tunnelReconnect): every 15 seconds it checks the main tunnel and the
    extension tunnel. When one ended without being stopped (its state file is still there),
    it is started again: at once, then after 5, 10, 20, 40 and every 60 seconds until it
    holds. It runs start-bridge.ps1 -Reconnect for the main tunnel. A missing state file
    means the bridge was stopped: the watchdog exits.

    Idle close (tunnelIdleHours above 0): every 5 minutes it counts
      - SSH sessions from the reasoning side: loopback TCP connections from the tunnel's
        ssh.exe (working/.state/ssh-tunnel.json) to the local sshd on port 22, one per session;
      - CDP clients: established loopback connections to 127.0.0.1:<cdpPort>;
      - extension clients: established loopback connections to the working-side port of an
        enabled extension's forward (such as a Blender MCP server's open connection).
    When all three have been 0 for tunnelIdleHours, it runs stop-bridge.ps1 (tunnels down,
    sync paused, Chrome left alone) and exits. Time this computer slept or the tunnel was
    down does not count as idle.

    Everything it does goes to working/.state/watchdog.log.

    -DryRun (or LOCAL_OFFLOAD_WATCHDOG_DRYRUN=1) logs "would stop the bridge: <reason>" or
    "would reconnect" and exits instead of doing it. LOCAL_OFFLOAD_IDLE_MINUTES, when set,
    replaces tunnelIdleHours with that many minutes and counts every 30 seconds (for tests);
    it applies only when tunnelIdleHours is above 0 or in a dry run.

.EXAMPLE
    pwsh -NoProfile -File .\working\bridge-watchdog.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

# True when the bridge has had no activity for the idle limit: IdleMinutes when above 0,
# else IdleHours; never when both are 0.
function Test-BridgeIdle {
    param(
        [Parameter(Mandatory)][datetime]$LastActivity,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][int]$IdleHours,
        [int]$IdleMinutes = 0
    )
    $limit = if ($IdleMinutes -gt 0) { [timespan]::FromMinutes($IdleMinutes) }
    elseif ($IdleHours -gt 0) { [timespan]::FromHours($IdleHours) }
    else { return $false }
    return (($Now - $LastActivity) -ge $limit)
}

# Counts SSH sessions from the reasoning side and CDP clients in a list of established TCP
# connections (Get-NetTCPConnection objects: LocalAddress, LocalPort, RemoteAddress,
# RemotePort, OwningProcess). Only loopback connections count: a forwarded session is the
# tunnel's ssh.exe connecting to the local sshd on 127.0.0.1:22, while the tunnel's own
# connection to the reasoning side goes to a non-loopback address, on port 22 when that is
# the reasoning side's sshd port. Extension clients are counted like CDP clients: loopback
# connections to one of ExtensionPorts (the working-side ports of the extensions' forwards).
function Measure-BridgeActivity {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Connections,
        [Parameter(Mandatory)][int]$TunnelPid,
        [Parameter(Mandatory)][int]$CdpPort,
        [int[]]$ExtensionPorts = @()
    )
    $loopback = '^(127\.|::1$|::ffff:127\.)'
    $ssh = @($Connections | Where-Object {
            $_.OwningProcess -eq $TunnelPid -and $_.RemotePort -eq 22 -and [string]$_.RemoteAddress -match $loopback
        })
    $cdp = @($Connections | Where-Object {
            $_.LocalPort -eq $CdpPort -and [string]$_.LocalAddress -match $loopback -and [string]$_.RemoteAddress -match $loopback
        })
    $ext = @($Connections | Where-Object {
            $ExtensionPorts -contains $_.LocalPort -and [string]$_.LocalAddress -match $loopback -and [string]$_.RemoteAddress -match $loopback
        })
    return [pscustomobject]@{ Ssh = $ssh.Count; Cdp = $cdp.Count; Ext = $ext.Count }
}

function Get-BridgeActivity {
    param([Parameter(Mandatory)][int]$TunnelPid, [Parameter(Mandatory)][int]$CdpPort, [int[]]$ExtensionPorts = @())
    $connections = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)
    return (Measure-BridgeActivity -Connections $connections -TunnelPid $TunnelPid -CdpPort $CdpPort -ExtensionPorts $ExtensionPorts)
}

# The working-side ports of the enabled extensions' forwards; read on every check, so an
# extension added or removed later (ext-reload) is followed. Never fails the watchdog.
function Get-ExtensionWorkingPorts {
    param([Parameter(Mandatory)]$Config)
    try {
        $ports = foreach ($ext in (Get-Extensions -Config $Config)) {
            if (-not $ext.enabled -or $ext.error) { continue }
            foreach ($forward in $ext.forwards) { [int]$forward.workingPort }
        }
        return @($ports | Sort-Object -Unique)
    } catch { return @() }
}

function Get-TunnelPid {
    $process = Get-TrackedProcess -State (Read-StateJson -Name 'ssh-tunnel.json')
    if ($process) { return [int]$process.Id }
    return 0
}

# The part of a sleep of $Expected that this computer spent suspended (0 for a normal one).
function Get-SuspendedTime {
    param([Parameter(Mandatory)][timespan]$Elapsed, [Parameter(Mandatory)][timespan]$Expected)
    $extra = $Elapsed - $Expected
    if ($extra.TotalSeconds -lt 60) { return [timespan]::Zero }
    return $extra
}

# What to do about a tunnel: 'up'; 'lost' (it ended by itself, or a reconnect is under way);
# 'stopped' (never ran, or stop-bridge removed its state file).
function Get-TunnelCondition {
    param([bool]$Running, [bool]$HasState, [bool]$Reconnecting)
    if ($Running) { return 'up' }
    if ($HasState -or $Reconnecting) { return 'lost' }
    return 'stopped'
}

# Runs start-bridge.ps1 for a lost main tunnel. $true when it started one (whether it holds
# shows at the next checks).
function Restart-MainTunnel {
    param([Parameter(Mandatory)]$Config)
    $arguments = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'start-bridge.ps1'), '-SkipMutagen', '-Headless', '-Reconnect', '-ConfigPath', $Config.configPath)
    & (Get-PwshExecutable) @arguments 2>&1 | Out-Host
    return ($LASTEXITCODE -in 0, 3)
}

function Restart-ExtensionTunnel {
    param([Parameter(Mandatory)]$Config)
    try {
        $output = @(Start-ExtensionTunnel -Config $Config 6>&1)
        $output | Where-Object { $_ -isnot [int] } | Out-Host
        return (@($output | Where-Object { $_ -is [int] })[-1] -eq 0)
    } catch {
        Write-WatchdogLog "extension tunnel: $($_.Exception.Message)" 'WARN'
        return $false
    }
}

# One tunnel's reconnect state. failures: attempts since it last held for a minute.
function New-ReconnectState {
    param([string]$Name)
    return [pscustomobject]@{ name = $Name; active = $false; failures = 0; nextAt = [datetime]::MinValue; startedAt = [datetime]::MinValue }
}

# Advances $State by one check. Running: a reconnected tunnel that held for a minute is
# reported and its count reset. Lost: $Restart runs when the wait is over.
function Update-Reconnect {
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Condition, [Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)][scriptblock]$Restart)
    if ($Condition -eq 'up') {
        if ($State.active -and ($Now - $State.startedAt).TotalSeconds -ge 60) {
            Write-WatchdogLog "$($State.name): reconnected."
            $State.active = $false
            $State.failures = 0
        }
        return
    }
    if (-not $State.active) {
        Write-WatchdogLog "$($State.name): the connection was lost; reconnecting." 'WARN'
        $State.active = $true
        $State.failures = 0
        $State.nextAt = $Now
    } elseif ($State.startedAt -ne [datetime]::MinValue) {
        # The last attempt started a tunnel that did not hold.
        $State.startedAt = [datetime]::MinValue
        $State.nextAt = $Now.AddSeconds((Get-ReconnectDelay -Failures $State.failures))
    }
    if ($Now -lt $State.nextAt) { return }
    $State.failures++
    $started = & $Restart
    $done = Get-Date
    if ($started) {
        $State.startedAt = $done
    } else {
        $delay = Get-ReconnectDelay -Failures $State.failures
        $State.startedAt = [datetime]::MinValue
        $State.nextAt = $done.AddSeconds($delay)
        Write-WatchdogLog "$($State.name): attempt $($State.failures) failed; next in $delay s." 'WARN'
    }
}

$logPath = Join-Path (Get-StateDirectory) 'watchdog.log'
function Write-WatchdogLog {
    param([string]$Message, [string]$Level = 'INFO')
    Write-LogLine -Message $Message -Level $Level -LogPath $logPath
}

try {
    $config = Read-LocalOffloadConfig -Path $ConfigPath
    if ($env:LOCAL_OFFLOAD_WATCHDOG_DRYRUN -eq '1') { $DryRun = $true }
    $idleHours = $config.tunnelIdleHours
    $idleMinutes = 0
    # The test override applies only when the idle close is on, or in a dry run: a stray
    # variable must not turn it on.
    if ($env:LOCAL_OFFLOAD_IDLE_MINUTES -and ($idleHours -gt 0 -or $DryRun)) {
        $idleMinutes = [int]$env:LOCAL_OFFLOAD_IDLE_MINUTES
        Write-WatchdogLog "LOCAL_OFFLOAD_IDLE_MINUTES=$idleMinutes overrides tunnelIdleHours ($idleHours) for this run." 'WARN'
    }
    $idleClose = $idleHours -gt 0 -or $idleMinutes -gt 0
    if (-not $idleClose -and -not $config.tunnelReconnect) {
        Write-WatchdogLog 'idle close is off and tunnelReconnect is false; watchdog exits.'
        exit 0
    }
    $limitText = if ($idleMinutes -gt 0) { "$idleMinutes min (LOCAL_OFFLOAD_IDLE_MINUTES)" } else { "$idleHours h" }
    $intervalSeconds = if ($idleMinutes -gt 0) { 30 } else { 300 }
    $tickSeconds = 15
    $duties = @(
        if ($config.tunnelReconnect) { 'reconnects lost tunnels' }
        if ($idleClose) { "stops the bridge after $limitText without an SSH session, CDP client or extension client" }
    ) -join '; '
    Write-WatchdogLog ("watchdog started (PID {0}): {1}{2}." -f $PID, $duties, $(if ($DryRun) { '; dry run' } else { '' }))

    $lastActivity = Get-Date
    $nextCount = $lastActivity
    $wasActive = $null
    $main = New-ReconnectState 'tunnel'
    $extension = New-ReconnectState 'extension tunnel'
    $first = $true
    while ($true) {
        if (-not $first) {
            $before = Get-Date
            Start-Sleep -Seconds $tickSeconds
            $suspended = Get-SuspendedTime -Elapsed ((Get-Date) - $before) -Expected ([timespan]::FromSeconds($tickSeconds))
            if ($suspended -gt [timespan]::Zero) {
                Write-WatchdogLog ("this computer slept for {0:N0} min." -f $suspended.TotalMinutes)
                $lastActivity += $suspended
            }
        }
        $first = $false

        $tunnelPid = Get-TunnelPid
        $condition = Get-TunnelCondition -Running ($tunnelPid -ne 0) -HasState ($null -ne (Read-StateJson -Name 'ssh-tunnel.json')) -Reconnecting $main.active
        if ($condition -eq 'stopped' -or ($condition -eq 'lost' -and -not $config.tunnelReconnect)) {
            Write-WatchdogLog 'the tunnel is not running; watchdog exits.'
            exit 0
        }
        if ($condition -eq 'lost' -and $DryRun) {
            Write-WatchdogLog 'would reconnect the tunnel'
            exit 0
        }
        Update-Reconnect -State $main -Condition $condition -Now (Get-Date) -Restart { Restart-MainTunnel -Config $config }
        if ($condition -eq 'lost') {
            # No activity is possible while the tunnel is down.
            $lastActivity = Get-Date
            continue
        }
        if ($config.tunnelReconnect -and -not $DryRun) {
            $tunnel = Get-ExtensionTunnel
            $extensionCondition = Get-TunnelCondition -Running ($null -ne $tunnel.Process) -HasState ($null -ne $tunnel.State) -Reconnecting $extension.active
            if ($extensionCondition -ne 'stopped') {
                Update-Reconnect -State $extension -Condition $extensionCondition -Now (Get-Date) -Restart { Restart-ExtensionTunnel -Config $config }
            }
        }
        if (-not $idleClose -or (Get-Date) -lt $nextCount) { continue }
        $nextCount = (Get-Date).AddSeconds($intervalSeconds)
        $activity = Get-BridgeActivity -TunnelPid $tunnelPid -CdpPort $config.cdpPort -ExtensionPorts (Get-ExtensionWorkingPorts -Config $config)
        $now = Get-Date
        $active = ($activity.Ssh + $activity.Cdp + $activity.Ext) -gt 0
        if ($active) { $lastActivity = $now }
        if ($active -ne $wasActive) {
            Write-WatchdogLog ("{0}: {1} SSH session(s), {2} CDP client(s), {3} extension client(s)." -f $(if ($active) { 'active' } else { 'idle' }), $activity.Ssh, $activity.Cdp, $activity.Ext)
            $wasActive = $active
        }
        if (Test-BridgeIdle -LastActivity $lastActivity -Now $now -IdleHours $idleHours -IdleMinutes $idleMinutes) {
            $reason = "no SSH session from the reasoning side, CDP client or extension client for $limitText (last activity $($lastActivity.ToString('yyyy-MM-dd HH:mm:ss')))"
            if ($DryRun) {
                Write-WatchdogLog "would stop the bridge: $reason"
                exit 0
            }
            Write-WatchdogLog "stopping the bridge: $reason"
            # stop-bridge.ps1 stops a running watchdog; this one is ending, so it must not be the target.
            Remove-StateJson -Name 'watchdog.json'
            $arguments = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'stop-bridge.ps1'), '-ConfigPath', $config.configPath)
            & (Get-PwshExecutable) @arguments 2>&1 | Out-Host
            Write-WatchdogLog "stop-bridge.ps1 exited $LASTEXITCODE. Double-click the start shortcut to reopen the bridge."
            exit 0
        }
    }
} catch {
    Write-WatchdogLog "error: $($_.Exception.Message)" 'ERROR'
    exit 1
}
