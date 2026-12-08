#Requires -Version 7.0
<#
.SYNOPSIS
    推理端调用工作端的统一入口，规避跨系统引号转义问题。

.DESCRIPTION
    内置任务：
      chrome-start    通过 LocalOffload-ChromeCDP 计划任务在桌面会话拉起调试 Chrome
      chrome-restart  停止并用计划任务重新拉起（用于 WebGL context lost 恢复）
      chrome-status   查看 CDP / 调试 Chrome 进程状态
      chrome-gpu      在调试 Chrome 里新建后台空白页读取 WebGL 渲染器；硬件 GPU 退出 0，SwiftShader 退出 2
      dev-start       后台启动工作端的 Vite（WMI 脱离 SSH 会话，日志写入 working/vite.log）
      dev-stop        停止由 dev-start 拉起的进程树
      dev-logs        查看 vite.log 最近 N 行（-Lines）
      sync-status     查看本项目的 Mutagen 会话；Watching 退出 0，有冲突退出 2，其他退出 1
      sync-resume     恢复暂停的 Mutagen 会话并 flush 一次，然后同 sync-status
      sync-flush      立即同步一轮（推理端刚改完文件时用，比等 Mutagen 的 10 秒轮询快）
      host-repair     把计划任务（conhost --headless，不抢焦点）和桌面快捷方式重新指向本仓库；
                      改名前的配置键一并改写。chrome-task-repair 是它的旧名
      self-update     git pull --ff-only 本仓库；有未提交的改动时不动，退出 2
      git-state       项目仓库的 HEAD / 分支 / 暂存区 / HEAD 最后移动时间（key=value）；
                      与 -ReasoningHead/-Branch 不同时，先和推理端仓库互换这两个提交
      git-adopt       -Sha <sha> [-Branch <name>]：把项目仓库的分支、HEAD 和暂存区移到该提交，
                      不碰工作区文件（文件已由 Mutagen 同步）。有暂存的改动退出 3，非快进退出 2
      git-eol         项目仓库设 core.autocrlf=input：检出不转换换行，提交时 CRLF 转 LF，
                      两端检出的字节相同

    配置任务（typecheck、build 等）和 -CommandBase64 运行前会先 flush 一次 Mutagen，
    保证工作端看到推理端刚做的修改；-NoFlush 跳过。临时命令默认在本进程内运行，
    -Isolated 改为新开一个 pwsh 进程（命令会改动进程级状态时使用）。

    其余任务名从 config.local.json 的 tasks 表读取。临时命令用 -CommandBase64。

.EXAMPLE
    pwsh -NoProfile -File .\working\run-task.ps1 -Task chrome-start
    pwsh -NoProfile -File .\working\run-task.ps1 -Task build
    pwsh -NoProfile -File .\working\run-task.ps1 -CommandBase64 <base64-utf8-command>
#>
[CmdletBinding(DefaultParameterSetName = 'Task')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Task', Position = 0)]
    [string]$Task,

    [Parameter(Mandatory, ParameterSetName = 'Base64')]
    [string]$CommandBase64,

    [string]$ConfigPath,

    [ValidateRange(1, 5000)]
    [int]$Lines = 50,

    [ValidateRange(1, 120)]
    [int]$WaitSec = 20,

    # Skip the Mutagen flush that runs before config tasks and -CommandBase64.
    [switch]$NoFlush,

    # Run -CommandBase64 / config tasks in a separate pwsh process instead of in-process.
    [switch]$Isolated,

    # git-state / git-adopt, and the HEAD check before project tasks (see reasoning/git-align.sh).
    [ValidatePattern('^([0-9a-f]{40})?$')][string]$ReasoningHead = '',
    [ValidatePattern('^[0-9a-f]{40}$')][string]$Sha,
    [ValidatePattern('^[A-Za-z0-9._/-]*$')][string]$Branch = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

function Get-RequiredConfig {
    $config = Read-LocalOffloadConfig -Path $ConfigPath
    if ([string]::IsNullOrWhiteSpace($config.workingProjectPath)) {
        throw 'config.local.json 缺少 workingProjectPath。'
    }
    if (-not (Test-Path -LiteralPath $config.workingProjectPath)) {
        throw "workingProjectPath 不存在：$($config.workingProjectPath)"
    }
    return $config
}

function Expand-TaskCommand {
    param([string]$Command, $Config)
    return $Command.
        Replace('{{devServerPort}}', [string]$Config.devServerPort).
        Replace('{{workingProjectPath}}', $Config.workingProjectPath).
        Replace('{{reasoningProjectPath}}', $Config.reasoningProjectPath)
}

function Invoke-ChildCommand {
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$WorkingDirectory
    )
    if (-not (Test-Path -LiteralPath $WorkingDirectory)) {
        throw "工作目录不存在：$WorkingDirectory"
    }
    if (-not $Isolated) { return (Invoke-InProcessCommand -Command $Command -WorkingDirectory $WorkingDirectory) }
    $pwsh = Get-PwshExecutable
    $wrapper = @"
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new(`$false)
`$OutputEncoding = [System.Text.UTF8Encoding]::new(`$false)
& {
$Command
}
`$ok = `$?
if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
if (-not `$ok) { exit 1 }
exit 0
"@
    Push-Location -LiteralPath $WorkingDirectory
    try {
        & $pwsh -NoProfile -NonInteractive -Command $wrapper 2>&1 | Out-Host
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    return [int]$code
}

function Invoke-ChromeCdpScript {
    param([Parameter(Mandatory)][string]$Action)
    $scriptPath = Join-Path $PSScriptRoot 'chrome-cdp.ps1'
    # In-process (no second pwsh start, ~0.5 s saved per call). The script runs in its own
    # scope, catches its own errors and ends with `exit <code>`, which returns here.
    $arguments = @{ Action = $Action }
    if ($ConfigPath) { $arguments.ConfigPath = $ConfigPath }
    $global:LASTEXITCODE = 0
    try {
        & $scriptPath @arguments 2>&1 | Out-Host
    } catch {
        Write-Host "chrome-cdp.ps1 failed: $($_.Exception.Message)"
        return 1
    }
    return [int]$LASTEXITCODE
}

function Start-ChromeViaTask {
    $config = Get-RequiredConfig
    $port = $config.cdpPort
    $taskName = Get-ScheduledTaskName

    $version = Get-CdpVersion -Port $port
    if ($version) {
        Write-Host "CDP 已在 127.0.0.1:$port 监听，无需重复启动。"
        Write-CdpSummary -Version $version -Port $port
        return 0
    }

    & schtasks.exe /query /tn $taskName *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "计划任务 $taskName 不存在。请先在 Windows 本机运行："
        Write-Host "  pwsh -NoProfile -File `"$(Join-Path $PSScriptRoot 'setup-host.ps1')`""
        return 1
    }

    Write-Host "触发计划任务 $taskName ..."
    & schtasks.exe /run /tn $taskName | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'schtasks /run 失败。请确认当前 Windows 用户已交互式登录。'
        return 1
    }

    $timeout = [Math]::Max(30, $WaitSec)
    $version = Wait-CdpReady -Port $port -TimeoutSec $timeout
    if (-not $version) {
        Write-Host "等待 CDP 超时（$timeout 秒，127.0.0.1:$port）。"
        Write-Host '请确认本机用户已交互式登录，且计划任务 LocalOffload-ChromeCDP 能正常运行。'
        Show-LogTail -Path (Join-Path (Get-LocalOffloadDir) 'chrome-cdp.log') -Lines 30
        return 1
    }

    Write-Host '调试 Chrome 已就绪（桌面会话 + 独立 profile）。'
    Write-CdpSummary -Version $version -Port $port
    return 0
}

function Restart-Chrome {
    $stopCode = Invoke-ChromeCdpScript -Action stop
    if ($stopCode -ne 0) {
        Write-Host "停止调试 Chrome 失败（exit $stopCode）。"
        return $stopCode
    }
    return Start-ChromeViaTask
}

function Assert-TrackedProcess {
    param($State, $Config)
    if (-not $State -or -not $State.pid) { return $null }
    $processId = [int]$State.pid
    $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
    if (-not $process) { return $null }
    # 防止重启后 PID 被复用：启动时间需与记录接近。
    try {
        $recorded = [datetime]::Parse([string]$State.startedAt)
        if ([Math]::Abs(($process.StartTime - $recorded).TotalSeconds) -gt 10) { return $null }
    } catch {
        return $null
    }
    return $process
}

function Start-DevServer {
    $config = Get-RequiredConfig
    $port = $config.devServerPort

    if (Test-TcpPort -Port $port) {
        Write-Host "端口 $port 已在监听，dev server 可能已在运行（未重复启动）。"
        return 0
    }

    $state = Read-StateJson -Name 'vite.json'
    $tracked = Assert-TrackedProcess -State $state -Config $config
    if ($tracked) {
        Write-Host "跟踪的 dev 进程仍在运行（PID $($tracked.Id)），但端口 $port 尚未监听。最近日志："
        Show-LogTail -Path (Join-Path (Get-LocalOffloadDir) 'vite.log') -Lines $Lines
        return 0
    }
    if ($state) { Remove-StateJson -Name 'vite.json' }

    $definition = Get-TaskDefinition -Config $config -Name 'dev-start'
    $command = if ($definition -and $definition.command) {
        Expand-TaskCommand -Command $definition.command -Config $config
    } else {
        "npm run dev -- --port $port --host 127.0.0.1"
    }

    $workingDirectory = $config.workingProjectPath
    if ($definition -and $definition.cwd) {
        $workingDirectory = if ([System.IO.Path]::IsPathRooted($definition.cwd)) {
            $definition.cwd
        } else {
            Join-Path $config.workingProjectPath $definition.cwd
        }
    }

    $logPath = Join-Path (Get-LocalOffloadDir) 'vite.log'
    $launcherPath = Join-Path (Get-StateDirectory) 'dev-start.ps1'
    $escapedCwd = $workingDirectory.Replace("'", "''")
    $escapedLog = $logPath.Replace("'", "''")

    # WMI 进程继承的是 WmiPrvSE 的系统环境；把当前用户的 PATH / profile 变量补回去。
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $combinedPath = (@($machinePath, $userPath) | Where-Object { $_ }) -join ';'
    $envPairs = [ordered]@{
        Path         = $combinedPath
        USERPROFILE  = $env:USERPROFILE
        HOME         = $env:USERPROFILE
        APPDATA      = $env:APPDATA
        LOCALAPPDATA = $env:LOCALAPPDATA
        TEMP         = $env:TEMP
        TMP          = $env:TEMP
    }
    $envLines = foreach ($name in $envPairs.Keys) {
        "`$env:$name = '$(([string]$envPairs[$name]).Replace("'", "''"))'"
    }
    $envBlock = $envLines -join "`r`n"

    # 日志由 launcher 自身重定向：SSH 会话结束后子进程仍在写文件。
    $launcher = @"
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new(`$false)
`$OutputEncoding = [System.Text.UTF8Encoding]::new(`$false)
$envBlock
Set-Location -LiteralPath '$escapedCwd'
& {
$command
} *>> '$escapedLog'
`$ok = `$?
if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
if (-not `$ok) { exit 1 }
exit 0
"@
    [System.IO.File]::WriteAllText($launcherPath, $launcher, [System.Text.UTF8Encoding]::new($false))
    Add-Content -LiteralPath $logPath -Encoding utf8 `
        -Value "`n===== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') dev-start: $command ====="

    $pwsh = Get-PwshWmiExecutable
    $commandLine = "`"$pwsh`" -NoProfile -NonInteractive -File `"$launcherPath`""
    $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine      = $commandLine
        CurrentDirectory = $workingDirectory
    }
    if ($result.ReturnValue -ne 0 -or -not $result.ProcessId) {
        Write-Host "Win32_Process.Create 失败（ReturnValue=$($result.ReturnValue)）。"
        return 1
    }

    $processId = [int]$result.ProcessId
    Write-StateJson -Name 'vite.json' -Value ([pscustomobject]@{
            pid       = $processId
            port      = $port
            command   = $command
            cwd       = $workingDirectory
            startedAt = (Get-Date).ToString('o')
            log       = $logPath
        }) | Out-Null

    Write-Host "已启动 dev server（PID $processId），日志：$logPath"
    $deadline = (Get-Date).AddSeconds($WaitSec)
    $listening = $false
    while ((Get-Date) -lt $deadline) {
        if (Test-TcpPort -Port $port) { $listening = $true; break }
        if (-not (Get-Process -Id $processId -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
    }

    if ($listening) {
        Write-Host "Dev server 监听：http://127.0.0.1:$port"
        return 0
    }
    if (-not (Get-Process -Id $processId -ErrorAction SilentlyContinue)) {
        Write-Host 'dev 进程已退出。最近日志：'
        Show-LogTail -Path $logPath -Lines $Lines
        return 1
    }
    Write-Host "进程已启动，但 ${WaitSec}s 内端口 $port 尚未监听（可能仍在编译）。最近日志："
    Show-LogTail -Path $logPath -Lines $Lines
    return 0
}

function Stop-DevServer {
    $config = Get-RequiredConfig
    $port = $config.devServerPort
    $stopped = $false

    $state = Read-StateJson -Name 'vite.json'
    $tracked = Assert-TrackedProcess -State $state -Config $config
    if ($tracked) {
        Write-Host "停止 dev 进程树（PID $($tracked.Id)）..."
        [void](Stop-ProcessTree -ProcessId $tracked.Id)
        $stopped = $true
    } elseif ($state) {
        Write-Host "记录的 dev 进程已不存在（PID $($state.pid)），清理状态。"
    }
    if ($state) { Remove-StateJson -Name 'vite.json' }

    Start-Sleep -Milliseconds 800
    $listeners = @(Get-PortListener -Port $port)
    foreach ($listener in $listeners) {
        $listenerPid = [int]$listener.OwningProcess
        $commandLine = Get-ProcessCommandLine -ProcessId $listenerPid
        $looksLikeOurs = $commandLine -and (
            $commandLine.IndexOf($config.workingProjectPath, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            $commandLine -match 'vite'
        )
        if ($looksLikeOurs) {
            Write-Host "端口 $port 仍被 PID $listenerPid 占用，按项目/Vite 特征停止。"
            [void](Stop-ProcessTree -ProcessId $listenerPid)
            $stopped = $true
        } else {
            Write-Host "端口 $port 被 PID $listenerPid 占用，但无法确认属于本项目，未自动停止。"
            Write-Host "命令行：$commandLine"
            return 1
        }
    }

    Start-Sleep -Milliseconds 500
    if (Test-TcpPort -Port $port) {
        Write-Host "端口 $port 仍在监听。"
        return 1
    }
    if ($stopped) { Write-Host 'Dev server 已停止。' } else { Write-Host '没有发现需要停止的 dev server。' }
    return 0
}

function Show-DevLogs {
    $logPath = Join-Path (Get-LocalOffloadDir) 'vite.log'
    if (-not (Test-Path -LiteralPath $logPath)) {
        Write-Host "暂无日志：$logPath"
        return 0
    }
    Write-Host "----- $logPath (last $Lines lines) -----"
    Get-Content -LiteralPath $logPath -Tail $Lines -Encoding utf8 | Out-Host
    return 0
}

# Runs the command in this process (saves a second pwsh start, ~0.5 s). The command gets a
# clean child scope: no strict mode, errors do not stop the script. `exit N` inside it ends
# run-task with N, which is what the caller gets anyway.
function Invoke-InProcessCommand {
    param([string]$Command, [string]$WorkingDirectory)
    $block = [scriptblock]::Create($Command)
    Push-Location -LiteralPath $WorkingDirectory
    try {
        $global:LASTEXITCODE = 0
        $script:InProcessOk = $true
        try {
            # Same structure as the -Isolated wrapper: `& { <command> }; $ok = $?`.
            & {
                Set-StrictMode -Off
                $ErrorActionPreference = 'Continue'
                & $block
                $script:InProcessOk = $?
            } 2>&1 | Out-Host
        } catch {
            Write-Host $_
            return 1
        }
        if ($null -ne $global:LASTEXITCODE -and $global:LASTEXITCODE -ne 0) { return [int]$global:LASTEXITCODE }
        if (-not $script:InProcessOk) { return 1 }
        return 0
    } finally {
        Pop-Location
    }
}

# Push the reasoning side's latest edits to the working side before a check runs (Mutagen's Linux side only
# rescans every 10 s). Never fatal: a paused or missing session only prints a warning.
function Invoke-SyncFlush {
    param($Config, [int]$TimeoutSec = 20, [switch]$Verbose)
    $mutagen = Get-MutagenExecutable
    if (-not $mutagen) { if ($Verbose) { Write-Host 'Mutagen 未安装。' }; return 1 }
    $session = Get-MutagenSessionName -WorkingProjectPath $Config.workingProjectPath
    $psi = [System.Diagnostics.ProcessStartInfo]::new($mutagen)
    foreach ($a in @('sync', 'flush', $session)) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSec * 1000)) {
        try { $process.Kill($true) } catch { }
        Write-Host "警告：Mutagen flush 超过 $TimeoutSec 秒未完成，按当前文件继续（sync-status 查看）。"
        return 1
    }
    if ($process.ExitCode -ne 0) {
        $message = ($stderr.Result + $stdout.Result).Trim()
        Write-Host "警告：Mutagen flush 失败，按当前文件继续：$message"
        return 1
    }
    if ($Verbose) { Write-Host "已同步（会话 $session）。" }
    return 0
}

# ---------------------------------------------------------------- project git
# Both sides keep their own .git (Mutagen does not sync it). reasoning/git-align.sh keeps
# them on the same commit; these are its working-side halves. Every transfer is started
# here, over this side's existing SSH access to the reasoning side.

function Invoke-ProjectGit {
    # Invoke-ProjectGit <repo> <git args...>. No param block on purpose: git flags such as -q
    # must reach git, not be bound as PowerShell parameters.
    $repo = [string]$args[0]
    $gitArgs = @($args | Select-Object -Skip 1 | ForEach-Object { [string]$_ })
    $output = & git -C $repo @gitArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Code = $code; Text = (($output | ForEach-Object { "$_" }) -join "`n").Trim() }
}

function Get-ProjectGitState {
    param([Parameter(Mandatory)][string]$Repo)
    $head = Invoke-ProjectGit $Repo rev-parse -q --verify HEAD
    $branch = Invoke-ProjectGit $Repo symbolic-ref -q --short HEAD
    $staged = Invoke-ProjectGit $Repo diff --cached --quiet
    # When HEAD last moved: the reflog entry's time (HEAD@{<unix>}), not the commit's date.
    $moved = Invoke-ProjectGit $Repo log -g -1 --date=unix --format=%gd HEAD
    $eol = Invoke-ProjectGit $Repo config --get core.autocrlf
    return [ordered]@{
        HEAD     = if ($head.Code -eq 0) { $head.Text } else { '' }
        BRANCH   = if ($branch.Code -eq 0) { $branch.Text } else { '' }
        STAGED   = if ($staged.Code -eq 0) { '0' } else { '1' }
        MOVED    = if ($moved.Code -eq 0 -and $moved.Text -match '\{(\d+)\}') { $Matches[1] } else { '0' }
        AUTOCRLF = $eol.Text
    }
}

function Test-ProjectRepo {
    param($Config)
    $inside = Invoke-ProjectGit $Config.workingProjectPath rev-parse --is-inside-work-tree
    if ($inside.Code -ne 0 -or $inside.Text -ne 'true') {
        Write-Host "不是 git 仓库：$($Config.workingProjectPath)"
        return $false
    }
    return $true
}

function Invoke-GitState {
    param($Config)
    if (-not (Test-ProjectRepo $Config)) { return 1 }
    $repo = $Config.workingProjectPath
    $state = Get-ProjectGitState $repo
    if ($ReasoningHead -and ($ReasoningHead -ne $state.HEAD -or $Branch -ne $state.BRANCH)) {
        # Make each side's HEAD commit available on the other, under refs/local-offload/*.
        $remote = "$($Config.reasoningHost):$($Config.reasoningProjectPath)"
        if ($state.HEAD) {
            $push = Invoke-ProjectGit $repo push -q --no-verify $remote '+HEAD:refs/local-offload/working/HEAD'
            if ($push.Code -ne 0) { Write-Host "push 到推理端失败：$($push.Text)"; return 1 }
        }
        $fetch = Invoke-ProjectGit $repo fetch -q --no-tags $remote "+$($ReasoningHead):refs/local-offload/reasoning/HEAD"
        if ($fetch.Code -ne 0) {
            # Servers that refuse fetching a bare SHA: take their HEAD instead.
            $fetch = Invoke-ProjectGit $repo fetch -q --no-tags $remote '+HEAD:refs/local-offload/reasoning/HEAD'
        }
        if ($fetch.Code -ne 0) { Write-Host "从推理端 fetch 失败：$($fetch.Text)"; return 1 }
        $state.EXCHANGED = '1'
    }
    foreach ($key in $state.Keys) { Write-Host "$key=$($state[$key])" }
    return 0
}

function Invoke-GitAdopt {
    param($Config)
    if (-not $Sha) { Write-Host 'git-adopt 需要 -Sha <40 位提交号>'; return 1 }
    if (-not (Test-ProjectRepo $Config)) { return 1 }
    $repo = $Config.workingProjectPath
    if ((Invoke-ProjectGit $repo cat-file -e "$Sha^{commit}").Code -ne 0) {
        Write-Host "工作端仓库里没有提交 $Sha（先运行 git-state 交换提交）"; return 1
    }
    if ((Invoke-ProjectGit $repo diff --cached --quiet).Code -ne 0) {
        Write-Host '工作端仓库有已暂存（staged）的改动；对齐会清空暂存区，所以没有动。请先提交或取消暂存。'
        return 3
    }
    $message = 'local-offload: align with the reasoning side'
    if ($Branch) {
        $current = Invoke-ProjectGit $repo rev-parse -q --verify "refs/heads/$Branch"
        if ($current.Code -eq 0 -and $current.Text -ne $Sha -and
            (Invoke-ProjectGit $repo merge-base --is-ancestor $current.Text $Sha).Code -ne 0) {
            Write-Host "工作端分支 $Branch 在 $($current.Text)，不是 $Sha 的祖先：不是快进，没有动。"
            return 2
        }
        $steps = @(
            @('update-ref', '-m', $message, "refs/heads/$Branch", $Sha),
            @('symbolic-ref', '-m', $message, 'HEAD', "refs/heads/$Branch"))
    } else {
        $steps = @(, @('update-ref', '-m', $message, '--no-deref', 'HEAD', $Sha))
    }
    foreach ($step in $steps + @(, @('reset', '-q'))) {
        $result = Invoke-ProjectGit $repo @step
        if ($result.Code -ne 0) { Write-Host "git $($step -join ' ') 失败：$($result.Text)"; return 1 }
    }
    $label = if ($Branch) { $Branch } else { '(detached)' }
    Write-Host "工作端仓库已对齐：$label @ $($Sha.Substring(0, 12))（工作区文件未改动）"
    return 0
}

function Invoke-GitEol {
    param($Config)
    if (-not (Test-ProjectRepo $Config)) { return 1 }
    $repo = $Config.workingProjectPath
    $set = Invoke-ProjectGit $repo config core.autocrlf input
    if ($set.Code -ne 0) { Write-Host "设置失败：$($set.Text)"; return 1 }
    [void](Invoke-ProjectGit $repo update-index -q --refresh)
    # Listed as modified only because of line endings: re-adding records the current size
    # and time; the blob is unchanged, so nothing new is staged.
    $refreshed = 0
    foreach ($file in @((Invoke-ProjectGit $repo diff-files --name-only).Text -split "`n" | Where-Object { $_ })) {
        if (-not (Test-Path -LiteralPath (Join-Path $repo $file) -PathType Leaf)) { continue }
        $converted = Invoke-ProjectGit $repo hash-object -- $file
        $indexed = Invoke-ProjectGit $repo rev-parse -q --verify ":$file"
        if ($converted.Code -eq 0 -and $indexed.Code -eq 0 -and $converted.Text -eq $indexed.Text) {
            if ((Invoke-ProjectGit $repo add -- $file).Code -eq 0) { $refreshed++ }
        }
    }
    if ($refreshed) { Write-Host "refreshed $refreshed file(s) that differed only in line endings" }
    Write-Host "core.autocrlf=input：$repo"
    return 0
}

# Before a project task: warn when the reasoning side's HEAD (passed by work-task.sh) differs.
function Write-GitHeadWarning {
    param($Config)
    if (-not $ReasoningHead) { return }
    $head = Invoke-ProjectGit $Config.workingProjectPath rev-parse -q --verify HEAD
    if ($head.Code -eq 0 -and $head.Text -ne $ReasoningHead) {
        Write-Host "[local-offload] 两端 git HEAD 不同：工作端 $($head.Text.Substring(0, 12))，推理端 $($ReasoningHead.Substring(0, 12))。运行 reasoning/git-align.sh 对齐。"
    }
}

function Update-SelfCheckout {
    $repo = Split-Path -Parent $PSScriptRoot
    $dirty = @(& git -C $repo status --porcelain 2>&1)
    if ($LASTEXITCODE -ne 0) { Write-Host "git status 失败：$($dirty -join ' ')"; return 1 }
    if ($dirty.Count -gt 0) {
        Write-Host "$repo 有未提交的改动，未更新："
        $dirty | Out-Host
        return 2
    }
    & git -C $repo pull --ff-only 2>&1 | Out-Host
    if ($LASTEXITCODE -ne 0) { return 1 }
    & git -C $repo log --oneline -1 2>&1 | Out-Host
    return 0
}

function Invoke-SyncTask {
    param([ValidateSet('status', 'resume')][string]$Action)
    $config = Get-RequiredConfig
    $mutagen = Get-MutagenExecutable
    if (-not $mutagen) {
        Write-Host 'Mutagen 未安装（setup-host.ps1 -Install）。'
        return 1
    }
    $session = Get-MutagenSessionName -WorkingProjectPath $config.workingProjectPath
    if ($Action -eq 'resume') {
        # 会话不存在时只能由 Windows 端 start-bridge.ps1 创建（需要桌面会话里的 ssh）。
        & $mutagen sync resume $session 2>&1 | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Host "无法恢复会话 $session。若会话不存在，请在 Windows 上运行 start-bridge.cmd。"
            return 1
        }
        & $mutagen sync flush $session 2>&1 | Out-Host
    }
    $listing = (& $mutagen sync list $session 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Write-Host $listing.TrimEnd()
    if ($code -ne 0) { return 1 }
    if ($listing -match '(?m)^\s*Conflicts:') { return 2 }
    if ($listing -match 'Watching for changes') { return 0 }
    return 1
}

# Point everything that stores a path into this checkout back at it: the Chrome scheduled
# task (registered headless) and the desktop shortcut. Also rewrites config keys from before
# the working/reasoning rename. Safe to repeat; needs no admin rights.
function Invoke-HostRepair {
    $argument = Register-ChromeCdpTask
    Write-Host "scheduled task : $(Get-ScheduledTaskName) -> conhost.exe $argument"
    Write-Host "shortcut       : $(New-BridgeShortcutFile)"
    $configPath = if ($ConfigPath) { $ConfigPath } else { Join-Path (Get-LocalOffloadDir) 'config.local.json' }
    if (Test-Path -LiteralPath $configPath) {
        & (Join-Path (Get-LocalOffloadDir) 'init-config.ps1') -ConfigPath $configPath | Out-Null
        Write-Host "config         : $configPath"
    }
    return 0
}

function Invoke-NamedTask {
    param([string]$Name, $Config)
    $definition = Get-TaskDefinition -Config $Config -Name $Name
    if (-not $definition -or [string]::IsNullOrWhiteSpace($definition.command)) {
        Write-Host "未知任务：$Name"
        Write-Host '内置任务：chrome-start, chrome-restart, chrome-status, chrome-gpu, dev-start, dev-stop, dev-logs, sync-status, sync-resume, sync-flush, host-repair, self-update, git-state, git-adopt, git-eol'
        $names = @($Config.tasks.PSObject.Properties.Name)
        if ($names.Count -gt 0) { Write-Host "配置任务：$($names -join ', ')" }
        Write-Host '临时命令：-CommandBase64 <base64>'
        return 1
    }
    $workingDirectory = if ($definition.cwd) {
        if ([System.IO.Path]::IsPathRooted($definition.cwd)) { $definition.cwd }
        else { Join-Path $Config.workingProjectPath $definition.cwd }
    } else {
        $Config.workingProjectPath
    }
    $command = Expand-TaskCommand -Command $definition.command -Config $Config
    if (-not $NoFlush) { [void](Invoke-SyncFlush -Config $Config) }
    Write-Host "任务: $Name"
    Write-Host "目录: $workingDirectory"
    Write-Host "命令: $command"
    return (Invoke-ChildCommand -Command $command -WorkingDirectory $workingDirectory)
}

# ---------------------------------------------------------------- main
try {
    if ($ConfigPath) { $ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path }

    if ($PSCmdlet.ParameterSetName -eq 'Base64') {
        $config = Get-RequiredConfig
        try {
            $bytes = [System.Convert]::FromBase64String($CommandBase64)
        } catch {
            throw 'CommandBase64 不是合法 Base64。'
        }
        $command = [System.Text.Encoding]::UTF8.GetString($bytes)
        if ([string]::IsNullOrWhiteSpace($command)) { throw '解码后的命令为空。' }
        if (-not $NoFlush) { [void](Invoke-SyncFlush -Config $config) }
        Write-GitHeadWarning -Config $config
        exit (Invoke-ChildCommand -Command $command -WorkingDirectory $config.workingProjectPath)
    }

    $config = Get-RequiredConfig
    switch ($Task.ToLowerInvariant()) {
        'chrome-start' { exit (Start-ChromeViaTask) }
        'chrome-restart' { exit (Restart-Chrome) }
        'chrome-status' { exit (Invoke-ChromeCdpScript -Action status) }
        'chrome-gpu' { exit (Invoke-ChromeCdpScript -Action gpu) }
        'dev-start' { exit (Start-DevServer) }
        'dev-stop' { exit (Stop-DevServer) }
        'dev-logs' { exit (Show-DevLogs) }
        'sync-status' { exit (Invoke-SyncTask -Action status) }
        'sync-resume' { exit (Invoke-SyncTask -Action resume) }
        'sync-flush' { exit (Invoke-SyncFlush -Config $config -Verbose) }
        'self-update' { exit (Update-SelfCheckout) }
        { $_ -in 'host-repair', 'chrome-task-repair' } { exit (Invoke-HostRepair) }
        'git-state' { exit (Invoke-GitState -Config $config) }
        'git-adopt' { exit (Invoke-GitAdopt -Config $config) }
        'git-eol' { exit (Invoke-GitEol -Config $config) }
        default {
            Write-GitHeadWarning -Config $config
            exit (Invoke-NamedTask -Name $Task -Config $config)
        }
    }
} catch {
    Write-Host "错误：$($_.Exception.Message)"
    exit 1
}
