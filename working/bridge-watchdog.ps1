#Requires -Version 7.0
<#
.SYNOPSIS
    Stops the bridge (stop-bridge.ps1) once it has been idle for tunnelIdleHours.

.DESCRIPTION
    start-bridge.ps1 starts this script in the background when tunnelIdleHours in
    config.local.json is above 0; stop-bridge.ps1 stops it. Every 5 minutes it counts:
      - SSH sessions from the reasoning side: loopback TCP connections from the tunnel's
        ssh.exe (working/.state/ssh-tunnel.json) to the local sshd on port 22, one per session;
      - CDP clients: established loopback connections to 127.0.0.1:<cdpPort>;
      - extension clients: established loopback connections to the working-side port of an
        enabled extension's forward (such as a Blender MCP server's open connection).
    When all three have been 0 for tunnelIdleHours, it runs stop-bridge.ps1 (tunnels down,
    sync paused, Chrome left alone), writes the reason to working/.state/watchdog.log and
    exits. It also exits when the tunnel is no longer running.

    -DryRun (or LOCAL_OFFLOAD_WATCHDOG_DRYRUN=1) logs "would stop the bridge: <reason>"
    instead of stopping it. LOCAL_OFFLOAD_IDLE_MINUTES, when set, replaces tunnelIdleHours
    with that many minutes and checks every 30 seconds (for tests); it applies only when
    tunnelIdleHours is above 0 or in a dry run.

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
    if ($idleHours -le 0 -and $idleMinutes -le 0) {
        Write-WatchdogLog 'tunnelIdleHours is 0: idle close is off; watchdog exits.'
        exit 0
    }
    $limitText = if ($idleMinutes -gt 0) { "$idleMinutes min (LOCAL_OFFLOAD_IDLE_MINUTES)" } else { "$idleHours h" }
    $intervalSeconds = if ($idleMinutes -gt 0) { 30 } else { 300 }
    Write-WatchdogLog ("watchdog started (PID {0}): stops the bridge after {1} without an SSH session, CDP client or extension client; checks every {2} s{3}." -f $PID, $limitText, $intervalSeconds, $(if ($DryRun) { '; dry run' } else { '' }))

    $lastActivity = Get-Date
    $wasActive = $null
    while ($true) {
        $tunnelPid = Get-TunnelPid
        if (-not $tunnelPid -or -not (Get-Process -Id $tunnelPid -ErrorAction SilentlyContinue)) {
            Write-WatchdogLog 'the tunnel is not running; watchdog exits.'
            exit 0
        }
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
        Start-Sleep -Seconds $intervalSeconds
    }
} catch {
    Write-WatchdogLog "error: $($_.Exception.Message)" 'ERROR'
    exit 1
}
