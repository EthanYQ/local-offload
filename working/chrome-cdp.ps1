#Requires -Version 7.0
<#
.SYNOPSIS
    以独立的 user-data-dir 启动/停止带 CDP 的调试版 Chrome。

.DESCRIPTION
    该脚本既可由 LocalOffload-ChromeCDP 计划任务在真实桌面会话中调用（推荐，
    这样 Chrome 能拿到完整 GPU / WebGL 硬件加速），也可以从普通终端手动调用。
    start/restart 只会操作使用配置中 chromeProfileDir 的 Chrome，绝不碰日常
    主力 Chrome 窗口。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('start', 'stop', 'restart', 'status', 'gpu')]
    [string]$Action,

    [string]$ConfigPath,

    [ValidateRange(1, 120)]
    [int]$TimeoutSec = 10
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

$logPath = Join-Path (Get-LocalOffloadDir) 'chrome-cdp.log'

function Get-ChromeContext {
    $config = Read-LocalOffloadConfig -Path $ConfigPath
    return [pscustomobject]@{
        Config  = $config
        Chrome  = Find-ChromeExecutable -ConfiguredPath $config.chromePath
        Profile = Resolve-ChromeProfileDir -Configured $config.chromeProfileDir
    }
}

function Start-DebugChrome {
    param([Parameter(Mandatory)]$Context)
    $port = $Context.Config.cdpPort

    $existing = Get-CdpVersion -Port $port
    if ($existing) {
        Write-LogLine "CDP 已在 127.0.0.1:$port 监听，无需重复启动。" -LogPath $logPath
        Write-CdpSummary -Version $existing -Port $port
        return 0
    }

    if (-not $Context.Chrome) {
        Write-LogLine "未找到 Chrome。请在 config.local.json 设置 chromePath，或安装：winget install --id Google.Chrome --source winget" 'ERROR' $logPath
        return 1
    }

    # 独立 profile 已有进程但没有 CDP，端口参数不会生效，先清理自己的实例。
    $stale = @(Get-ChromeProcessesForProfile -ProfileDir $Context.Profile)
    if ($stale.Count -gt 0) {
        Write-LogLine "发现使用调试数据目录但未监听 $port 的 Chrome（PID: $($stale.ProcessId -join ', ')），先清理再启动。" 'WARN' $logPath
        foreach ($process in $stale) { [void](Stop-ProcessTree -ProcessId ([int]$process.ProcessId)) }
    }

    if (-not (Test-Path -LiteralPath $Context.Profile)) {
        New-Item -ItemType Directory -Path $Context.Profile -Force | Out-Null
    }

    $arguments = @(
        "--remote-debugging-port=$port",
        "--user-data-dir=`"$($Context.Profile)`"",
        '--no-first-run',
        '--no-default-browser-check',
        # Restarts kill Chrome; without this it shows "Restore pages?" and raises its window.
        '--hide-crash-restore-bubble',
        # The window stays behind the user's windows (nothing brings it to the front), so keep
        # a covered window rendering at full rate: rAF / WebGL would otherwise pause.
        '--disable-backgrounding-occluded-windows',
        '--disable-renderer-backgrounding',
        '--disable-background-timer-throttling'
    )
    Write-LogLine "启动调试 Chrome：$($Context.Chrome)（profile: $($Context.Profile), port: $port）" -LogPath $logPath
    Start-Process -FilePath $Context.Chrome -ArgumentList $arguments | Out-Null

    $version = Wait-CdpReady -Port $port -TimeoutSec $TimeoutSec
    if (-not $version) {
        Write-LogLine "Chrome 已启动，但 $TimeoutSec 秒内 CDP（127.0.0.1:$port）未就绪。" 'ERROR' $logPath
        return 1
    }

    Write-LogLine 'CDP 就绪。' -LogPath $logPath
    Write-CdpSummary -Version $version -Port $port
    return 0
}

function Stop-DebugChrome {
    param([Parameter(Mandatory)]$Context)
    $processes = @(Get-ChromeProcessesForProfile -ProfileDir $Context.Profile)
    if ($processes.Count -eq 0) {
        Write-LogLine '没有使用调试数据目录的 Chrome 进程。' -LogPath $logPath
        return 0
    }

    Write-LogLine "停止调试 Chrome：PID $($processes.ProcessId -join ', ')" -LogPath $logPath
    foreach ($process in $processes) {
        [void](Stop-ProcessTree -ProcessId ([int]$process.ProcessId))
    }
    Start-Sleep -Milliseconds 500

    $remaining = @(Get-ChromeProcessesForProfile -ProfileDir $Context.Profile)
    if ($remaining.Count -gt 0) {
        foreach ($process in $remaining) {
            try { Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction Stop } catch { }
        }
        Start-Sleep -Milliseconds 500
        $remaining = @(Get-ChromeProcessesForProfile -ProfileDir $Context.Profile)
    }

    if ($remaining.Count -gt 0) {
        Write-LogLine "仍有 Chrome 进程未退出：PID $($remaining.ProcessId -join ', ')" 'ERROR' $logPath
        return 1
    }

    Write-LogLine '调试 Chrome 已停止（日常 Chrome 不受影响）。' -LogPath $logPath
    return 0
}

function Show-DebugChromeStatus {
    param([Parameter(Mandatory)]$Context)
    $port = $Context.Config.cdpPort
    $version = Get-CdpVersion -Port $port
    $processes = @(Get-ChromeProcessesForProfile -ProfileDir $Context.Profile)

    Write-Host "Profile      : $($Context.Profile)"
    Write-Host "Chrome       : $($Context.Chrome)"
    if ($processes.Count -gt 0) {
        Write-Host "Processes    : $($processes.Count) (PID $($processes.ProcessId -join ', '))"
    } else {
        Write-Host 'Processes    : 0'
    }

    if ($version) {
        Write-Host 'CDP          : healthy'
        Write-CdpSummary -Version $version -Port $port
    } else {
        Write-Host "CDP          : not available on 127.0.0.1:$port"
    }
    return 0
}

function Invoke-CdpMessage {
    param(
        [Parameter(Mandatory)][System.Net.WebSockets.ClientWebSocket]$Socket,
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Method,
        [hashtable]$Params = @{},
        [string]$SessionId,
        [int]$TimeoutSec = 15
    )
    $message = [ordered]@{ id = $Id; method = $Method; params = $Params }
    if ($SessionId) { $message.sessionId = $SessionId }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($message | ConvertTo-Json -Depth 10 -Compress))
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSec))
    try {
        # Task.GetResult() 在 PowerShell 里返回 VoidTaskResult，不丢弃会混进函数返回值。
        [void]$Socket.SendAsync([ArraySegment[byte]]::new($bytes), 'Text', $true, $cts.Token).GetAwaiter().GetResult()
        $buffer = [byte[]]::new(65536)
        while ($true) {
            $stream = [System.IO.MemoryStream]::new()
            do {
                $result = $Socket.ReceiveAsync([ArraySegment[byte]]::new($buffer), $cts.Token).GetAwaiter().GetResult()
                $stream.Write($buffer, 0, $result.Count)
            } while (-not $result.EndOfMessage)
            $reply = [System.Text.Encoding]::UTF8.GetString($stream.ToArray()) | ConvertFrom-Json
            # 事件（没有 id）和其他请求的回复都跳过。
            if ($reply.PSObject.Properties['id'] -and $reply.id -eq $Id) {
                if ($reply.PSObject.Properties['error']) { throw "CDP $Method 失败：$($reply.error.message)" }
                return $reply.result
            }
        }
    } finally {
        $cts.Dispose()
    }
}

function Test-DebugChromeGpu {
    param([Parameter(Mandatory)]$Context)
    $port = $Context.Config.cdpPort
    $version = Get-CdpVersion -Port $port
    if (-not $version) {
        Write-Host "GPU          : unknown (CDP not available on 127.0.0.1:$port)"
        return 1
    }

    # 与 references/webgl-verification.md 的探针一致：新建后台空白页，读 WEBGL_debug_renderer_info。
    $probe = @'
(() => {
  const c = document.createElement('canvas');
  const gl = c.getContext('webgl2') || c.getContext('webgl');
  if (!gl) return { webgl: 0, renderer: '', vendor: '', software: true };
  const ext = gl.getExtension('WEBGL_debug_renderer_info');
  const renderer = ext ? gl.getParameter(ext.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER);
  const vendor = ext ? gl.getParameter(ext.UNMASKED_VENDOR_WEBGL) : gl.getParameter(gl.VENDOR);
  return {
    webgl: (typeof WebGL2RenderingContext !== 'undefined' && gl instanceof WebGL2RenderingContext) ? 2 : 1,
    vendor, renderer,
    software: /swiftshader|llvmpipe|software|basic render|microsoft basic/i.test(renderer)
  };
})()
'@
    $socket = [System.Net.WebSockets.ClientWebSocket]::new()
    $targetId = $null
    try {
        $connect = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(5))
        [void]$socket.ConnectAsync([Uri]$version.webSocketDebuggerUrl, $connect.Token).GetAwaiter().GetResult()
        $connect.Dispose()

        $target = Invoke-CdpMessage -Socket $socket -Id 1 -Method 'Target.createTarget' `
            -Params @{ url = 'about:blank'; background = $true }
        $targetId = $target.targetId
        $attached = Invoke-CdpMessage -Socket $socket -Id 2 -Method 'Target.attachToTarget' `
            -Params @{ targetId = $targetId; flatten = $true }
        $evaluated = Invoke-CdpMessage -Socket $socket -Id 3 -Method 'Runtime.evaluate' -SessionId $attached.sessionId `
            -Params @{ expression = $probe; returnByValue = $true }
        $info = $evaluated.result.value
        try { [void](Invoke-CdpMessage -Socket $socket -Id 4 -Method 'Target.closeTarget' -Params @{ targetId = $targetId } -TimeoutSec 5) } catch { }
        $targetId = $null
    } catch {
        Write-Host "GPU          : unknown ($($_.Exception.Message))"
        return 1
    } finally {
        if ($targetId) {
            try { Invoke-RestMethod -Uri "http://127.0.0.1:$port/json/close/$targetId" -TimeoutSec 2 | Out-Null } catch { }
        }
        $socket.Dispose()
    }

    if (-not $info -or -not $info.webgl) {
        Write-Host 'GPU          : no WebGL context'
        return 2
    }
    Write-Host "WebGL        : $($info.webgl)"
    Write-Host "Vendor       : $($info.vendor)"
    Write-Host "Renderer     : $($info.renderer)"
    if ($info.software) {
        Write-Host 'GPU          : software (SwiftShader fallback; Chrome is not in the desktop session or the GPU process crashed)'
        return 2
    }
    Write-Host 'GPU          : hardware'
    return 0
}

try {
    $context = Get-ChromeContext
    switch ($Action) {
        'start' {
            $code = Start-DebugChrome -Context $context
        }
        'stop' {
            $code = Stop-DebugChrome -Context $context
        }
        'restart' {
            $code = Stop-DebugChrome -Context $context
            if ($code -eq 0) { $code = Start-DebugChrome -Context $context }
        }
        'status' {
            $code = Show-DebugChromeStatus -Context $context
        }
        'gpu' {
            $code = Test-DebugChromeGpu -Context $context
        }
    }
    exit $code
} catch {
    Write-LogLine "chrome-cdp 失败：$($_.Exception.Message)" 'ERROR' $logPath
    exit 1
}
