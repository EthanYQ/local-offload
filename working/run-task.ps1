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
      sync-create     （重新）创建本项目的 Mutagen 会话，-SyncMode two-way-resolved|two-way-safe
      sync-pause      暂停本项目的 Mutagen 会话
      host-repair     把计划任务（conhost --headless，不抢焦点）和桌面快捷方式（启动、停止）重新指向本仓库；
                      改名前的配置键一并改写。chrome-task-repair 是它的旧名
      self-update     git pull --ff-only 本仓库；有未提交的改动时不动，退出 2
      git-state       项目仓库的 HEAD / 分支 / 暂存区 / HEAD 最后移动时间（key=value）；
                      与 -ReasoningHead/-Branch 不同时，先和推理端仓库互换这两个提交
      git-adopt       -Sha <sha> [-Branch <name>]：把项目仓库的分支、HEAD 和暂存区移到该提交，
                      不碰工作区文件（文件已由 Mutagen 同步）。有暂存的改动退出 3，非快进退出 2
      git-eol         项目仓库设 core.autocrlf=input：检出不转换换行，提交时 CRLF 转 LF，
                      两端检出的字节相同

    项目（多项目与配对，见 references/projects.md；参数里的路径和 URL 用 base64url 传递）：
      projects        列出已配对的项目和两端的开发目录
      project-lookup  -ReasoningPathB64 [-WorkingPathB64]：该推理端目录是否已配对、配对的工作端目录
                      里有没有 .git（PAIRED_HAS_GIT）；工作端候选目录（默认 workingDevRoot\<同名>）
                      是否存在、是否 git 仓库、origin、HEAD、分支、有无未提交改动（key=value）
      project-prepare -WorkingPathB64 -ReasoningPathB64：为配对准备一个空的工作端目录。不存在则创建；
                      不为空则整个移到同级的 <目录>.local-offload-bak-<时间>（MOVED_TO=）再建空目录。
                      先停止在该目录运行的 dev-start 进程。是文件或已属于某个项目时 REFUSED=，退出 2；
                      移动失败（文件被占用）时 ERROR=，退出 1，什么也没有移动
      project-detach-git -Project <name>：把项目工作端目录里的 .git（目录，或 worktree 的 .git 文件）
                      移到 %USERPROFILE%\.local-offload\git-backups\<name>-<时间>\.git（MOVED_TO=）
      project-clone   -WorkingPathB64 -ReasoningPathB64 [-CloneUrlB64]：克隆到工作端候选目录
                      （先试 origin，失败再从推理端仓库克隆），core.autocrlf=input
      project-snapshot -WorkingPathB64 [-ReasoningPathB64 -Push]：把工作区（含未跟踪、未忽略的
                      文件）记成一个提交，不动工作区和暂存区；-Push 推到推理端仓库
      project-apply   -WorkingPathB64 -ReasoningPathB64 -Sha <推理端快照提交> [-Branch]：工作端
                      改成推理端的状态。先 stash 未提交的改动，被覆盖的分支留备份分支
      project-add     -Project <name> -WorkingPathB64 -ReasoningPathB64：登记到 config.local.json
      project-remove  -Project <name>：结束该项目的 Mutagen 会话并从配置删除（两端目录保留）

    扩展（自定义工具的端口转发，见 docs/extending.md；extension.json 放在 extensionsPath 下）：
      ext-list        列出扩展、各自的转发、工作端端口是否在监听、扩展隧道是否在运行
      ext-reload      按当前的 extension.json 重启扩展隧道（第二条 SSH 隧道，不影响主隧道）
      ext-start       -Extension <name>：确保扩展隧道在运行；有 start 命令时在后台启动该工具（无窗口）
                      并等它的端口；没有 start 命令且未运行时退出 2（请用户启动）
      ext-stop        -Extension <name>：运行 stop 命令，或停止 ext-start 启动的进程树

    项目任务（配置任务、临时命令、dev-*、sync-*、git-*）在哪个项目里运行：-Project <name>，
    否则是 -ReasoningPathB64（推理端调用方所在目录）所在的项目，都没给时是第一个项目。
    给了目录却没有配对的项目时打印 UNPAIRED=<目录> 并退出 4；临时命令则改在用户主目录运行。

    配置任务（typecheck、build 等）和 -CommandBase64 运行前会先 flush 一次 Mutagen，
    保证工作端看到推理端刚做的修改；-NoFlush 跳过。临时命令默认在本进程内运行，
    -Isolated 改为新开一个 pwsh 进程（命令会改动进程级状态时使用）。

    其余任务名从 config.local.json 的 tasks 表（全局，加上项目自己的 tasks）读取。
    临时命令用 -CommandBase64。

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
    [ValidatePattern('^[A-Za-z0-9._/-]*$')][string]$Branch = '',

    # The project a project task runs in, by name or by the reasoning-side directory the caller
    # is in (reasoning/work-task.sh passes it). Paths and URLs travel as base64url: cmd.exe
    # passes them through untouched.
    [ValidatePattern('^[A-Za-z0-9._-]*$')][string]$Project = '',
    [ValidatePattern('^[A-Za-z0-9_-]*$')][string]$ReasoningPathB64 = '',
    [ValidatePattern('^[A-Za-z0-9_-]*$')][string]$WorkingPathB64 = '',
    [ValidatePattern('^[A-Za-z0-9_-]*$')][string]$CloneUrlB64 = '',
    [ValidateSet('two-way-resolved', 'two-way-safe')][string]$SyncMode = 'two-way-resolved',
    # ext-start / ext-stop
    [ValidatePattern('^[A-Za-z0-9._-]*$')][string]$Extension = '',
    [switch]$Push
)

$ErrorActionPreference = 'Stop'
$script:Config = $null
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

# The config, read once; for project tasks main() has already made the task's project active.
function Get-RequiredConfig {
    if (-not $script:Config) { $script:Config = Read-LocalOffloadConfig -Path $ConfigPath }
    return $script:Config
}

function ConvertFrom-Base64Url {
    param([string]$Value)
    if (-not $Value) { return '' }
    $text = $Value.Replace('-', '+').Replace('_', '/')
    switch ($text.Length % 4) { 2 { $text += '==' } 3 { $text += '=' } }
    return [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($text))
}

# Make the task's project active: -Project, else the project containing the caller's
# reasoning-side directory, else (no directory given: an older caller) the first project.
# Returns $false after printing UNPAIRED=<dir> when the directory is in no paired project.
function Select-TaskProject {
    param($Config, [switch]$Quiet)
    $callerPath = ConvertFrom-Base64Url $ReasoningPathB64
    $selected = if ($Project) { Select-ConfigProject -Config $Config -Name $Project }
    elseif ($callerPath) { Select-ConfigProject -Config $Config -ReasoningPath $callerPath }
    elseif ($Config.projects.Count -gt 0) { $Config.projects[0] }
    if (-not $selected) {
        if ($Quiet) { return $false }
        $what = if ($Project) { "项目 $Project" } elseif ($callerPath) { $callerPath } else { '（配置里没有项目）' }
        Write-Host "UNPAIRED=$(if ($Project) { $Project } else { $callerPath })"
        if ($Project) { Write-Host "[local-offload] 没有名为 $Project 的已配对项目。" }
        else { Write-Host "[local-offload] $what 没有配对的工作端目录。在推理端该目录运行 reasoning/pair.sh 配对，或用 --project <name> 指定。" }
        $names = @($Config.projects | ForEach-Object { $_.name })
        if ($names.Count) { Write-Host "已配对：$($names -join ', ')" }
        return $false
    }
    Use-ConfigProject -Config $Config -Project $selected
    if (-not (Test-Path -LiteralPath $Config.workingProjectPath)) {
        throw "项目 $($Config.project) 的工作端目录不存在：$($Config.workingProjectPath)"
    }
    return $true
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
    return (Get-TrackedProcess -State $State)
}

function Start-DevServer {
    $config = Get-RequiredConfig
    $port = $config.devServerPort

    # One dev server at a time: another project's is stopped first (they share vite.log and,
    # usually, the port).
    $previous = Read-StateJson -Name 'vite.json'
    if ($previous -and $previous.project -and $previous.project -ne $config.project) {
        $other = Assert-TrackedProcess -State $previous -Config $config
        if ($other) {
            Write-Host "停止项目 $($previous.project) 的 dev server（PID $($other.Id)；一次只运行一个项目的）..."
            [void](Stop-ProcessTree -ProcessId $other.Id)
            $deadline = (Get-Date).AddSeconds(10)
            while ((Test-TcpPort -Port ([int]$previous.port)) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
        }
        Remove-StateJson -Name 'vite.json'
    }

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
    $processId = Start-DetachedCommand -Name 'dev-start' -Command $command -WorkingDirectory $workingDirectory -LogPath $logPath
    if (-not $processId) { return 1 }

    Write-StateJson -Name 'vite.json' -Value ([pscustomobject]@{
            project   = $config.project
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
        $label = if ($state.project) { "，项目 $($state.project)" } else { '' }
        Write-Host "停止 dev 进程树（PID $($tracked.Id)$label）..."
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

# Push the reasoning side's latest edits to the working side before a check runs (Mutagen on the reasoning side only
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
    param([ValidateSet('status', 'resume', 'pause', 'create')][string]$Action)
    $config = Get-RequiredConfig
    $mutagen = Get-MutagenExecutable
    if (-not $mutagen) {
        Write-Host 'Mutagen 未安装（setup-host.ps1 -Install）。'
        return 1
    }
    $session = Get-MutagenSessionName -WorkingProjectPath $config.workingProjectPath
    $project = Select-ConfigProject -Config $config -Name $config.project
    switch ($Action) {
        'create' {
            # Replaces an existing session (to change its mode). The Mutagen daemon runs in the
            # desktop session and makes the connection, so this works over SSH too.
            & $mutagen sync list $session *> $null
            if ($LASTEXITCODE -eq 0) {
                & $mutagen sync terminate $session 2>&1 | Out-Host
                if ($LASTEXITCODE -ne 0) { Write-Host "无法结束旧会话 $session。"; return 1 }
            }
            try {
                [void](Ensure-ProjectSync -Config $config -Project $project -SyncMode $SyncMode -SkipRemoteMkdir)
            } catch {
                Write-Host $_.Exception.Message
                return 1
            }
            & $mutagen sync flush $session 2>&1 | Out-Host
        }
        'pause' {
            & $mutagen sync pause $session 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) { return 1 }
        }
        'resume' {
            & $mutagen sync resume $session 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) {
                Write-Host "无法恢复会话 $session。会话不存在时运行 sync-create 创建。"
                return 1
            }
            & $mutagen sync flush $session 2>&1 | Out-Host
        }
    }
    $listing = (& $mutagen sync list $session 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Write-Host $listing.TrimEnd()
    if ($code -ne 0) { return 1 }
    if ($Action -eq 'pause') { return 0 }
    if ($listing -match '(?m)^\s*Conflicts:') {
        # The short listing only counts them; the long one names the files.
        $long = (& $mutagen sync list -l $session 2>&1 | Out-String)
        $at = $long.IndexOf('Conflicts:')
        if ($at -ge 0) { Write-Host $long.Substring($at).TrimEnd() }
        return 2
    }
    if ($listing -match 'Watching for changes') { return 0 }
    return 1
}

# Point everything that stores a path into this checkout back at it: the Chrome scheduled
# task (registered headless) and the desktop shortcuts. Also rewrites config keys from before
# the working/reasoning rename. Safe to repeat; needs no admin rights.
function Invoke-HostRepair {
    $argument = Register-ChromeCdpTask
    Write-Host "scheduled task : $(Get-ScheduledTaskName) -> conhost.exe $argument"
    Write-Host "shortcuts      : $(New-BridgeShortcutFile)"
    $configPath = if ($ConfigPath) { $ConfigPath } else { Join-Path (Get-LocalOffloadDir) 'config.local.json' }
    if (Test-Path -LiteralPath $configPath) {
        & (Join-Path (Get-LocalOffloadDir) 'init-config.ps1') -ConfigPath $configPath | Out-Null
        Write-Host "config         : $configPath"
    }
    return 0
}

# ---------------------------------------------------------------- projects
# Several projects, each a folder pair with its own Mutagen session. Pairing is driven by
# reasoning/pair.sh; these are its working-side steps (see references/projects.md).

function Get-ArgumentPath {
    param([string]$Value, [string]$What)
    $path = ConvertFrom-Base64Url $Value
    if (-not $path) { throw "缺少参数 $What" }
    return $path
}

function Get-FullWorkingPath {
    param([string]$Path)
    return [System.IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path)).TrimEnd('\')
}

function Set-NonInteractiveGit {
    # Never wait for a password prompt or a credential dialog in the SSH session.
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'never'
}

# commit-tree and stash need a committer; a repository without user.email gets a neutral one.
function Set-FallbackGitIdentity {
    param([string]$Repo)
    if ((Invoke-ProjectGit $Repo config --get user.email).Code -eq 0) { return }
    foreach ($kind in 'AUTHOR', 'COMMITTER') {
        Set-Item "env:GIT_$($kind)_NAME" 'local-offload'
        Set-Item "env:GIT_$($kind)_EMAIL" 'local-offload@localhost'
    }
}

function Test-GitTopLevel {
    param([string]$Path)
    $top = Invoke-ProjectGit $Path rev-parse --show-toplevel
    return ($top.Code -eq 0 -and (Get-FullWorkingPath $top.Text.Replace('/', '\')) -ieq (Get-FullWorkingPath $Path))
}

function Show-Projects {
    $config = Get-RequiredConfig
    Write-Host "WORKING_DEV_ROOT=$($config.workingDevRoot)"
    Write-Host "REASONING_DEV_ROOT=$($config.reasoningDevRoot)"
    foreach ($project in $config.projects) {
        $port = if ($project.devServerPort) { $project.devServerPort } else { $config.globalDevServerPort }
        Write-Host "PROJECT=$($project.name)`t$($project.reasoningPath)`t$($project.workingPath)`t$port"
    }
    return 0
}

function Invoke-ProjectLookup {
    $config = Get-RequiredConfig
    $reasoningPath = (Get-ArgumentPath $ReasoningPathB64 '-ReasoningPathB64').TrimEnd('/')
    $leaf = $reasoningPath -replace '^.*/', ''
    $paired = Select-ConfigProject -Config $config -ReasoningPath $reasoningPath
    $candidate = ConvertFrom-Base64Url $WorkingPathB64
    if ($candidate) { $candidate = Get-FullWorkingPath $candidate }
    elseif ($config.workingDevRoot) { $candidate = Join-Path $config.workingDevRoot $leaf }
    $values = [ordered]@{
        PAIRED            = if ($paired) { $paired.name } else { '' }
        PAIRED_REASONING  = if ($paired) { $paired.reasoningPath } else { '' }
        PAIRED_WORKING    = if ($paired) { $paired.workingPath } else { '' }
        PAIRED_HAS_GIT    = if ($paired -and (Test-Path -LiteralPath (Join-Path $paired.workingPath '.git'))) { '1' } else { '0' }
        WORKING_DEV_ROOT  = $config.workingDevRoot
        NAME_TAKEN        = if (Select-ConfigProject -Config $config -Name $leaf) { '1' } else { '0' }
        CANDIDATE         = $candidate
        USED_BY           = ''
        EXISTS            = '0'
        EMPTY             = '0'
        IS_GIT            = '0'
        ORIGIN            = ''
        HEAD              = ''
        BRANCH            = ''
        DIRTY             = '0'
    }
    if ($candidate) {
        $user = $config.projects | Where-Object { $_.workingPath -ieq $candidate.TrimEnd('\') } | Select-Object -First 1
        if ($user) { $values.USED_BY = $user.name }
        if (Test-Path -LiteralPath $candidate -PathType Container) {
            $values.EXISTS = '1'
            if (-not (Get-ChildItem -LiteralPath $candidate -Force | Select-Object -First 1)) { $values.EMPTY = '1' }
            elseif (Test-GitTopLevel $candidate) {
                $values.IS_GIT = '1'
                $origin = Invoke-ProjectGit $candidate remote get-url origin
                if ($origin.Code -eq 0) { $values.ORIGIN = $origin.Text }
                $head = Invoke-ProjectGit $candidate rev-parse -q --verify HEAD
                if ($head.Code -eq 0) { $values.HEAD = $head.Text }
                $branch = Invoke-ProjectGit $candidate symbolic-ref -q --short HEAD
                if ($branch.Code -eq 0) { $values.BRANCH = $branch.Text }
                if ((Invoke-ProjectGit $candidate status --porcelain).Text) { $values.DIRTY = '1' }
            }
        } elseif (Test-Path -LiteralPath $candidate) {
            $values.EXISTS = '1'  # a file of that name
        }
    }
    foreach ($key in $values.Keys) { Write-Host "$key=$($values[$key])" }
    return 0
}

function Invoke-ProjectClone {
    $config = Get-RequiredConfig
    $target = Get-FullWorkingPath (Get-ArgumentPath $WorkingPathB64 '-WorkingPathB64')
    $reasoningPath = (Get-ArgumentPath $ReasoningPathB64 '-ReasoningPathB64').TrimEnd('/')
    $url = ConvertFrom-Base64Url $CloneUrlB64
    if ((Test-Path -LiteralPath $target) -and (Get-ChildItem -LiteralPath $target -Force | Select-Object -First 1)) {
        Write-Host "目录已存在且不为空，没有克隆：$target"
        return 1
    }
    $parent = Split-Path -Parent $target
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    Set-NonInteractiveGit
    $from = ''
    if ($url) {
        Write-Host "从 origin 克隆：$url -> $target"
        $clone = Invoke-ProjectGit $parent clone -q -c core.autocrlf=input $url $target
        if ($clone.Code -eq 0) { $from = 'origin' }
        else { Write-Host "从 origin 克隆失败（改从推理端仓库克隆）：$($clone.Text)" }
    }
    if (-not $from) {
        $source = "$($config.reasoningHost):$reasoningPath"
        Write-Host "从推理端仓库克隆：$source -> $target"
        $clone = Invoke-ProjectGit $parent clone -q -c core.autocrlf=input --origin reasoning $source $target
        if ($clone.Code -ne 0) { Write-Host "克隆失败：$($clone.Text)"; return 1 }
        $from = 'reasoning'
        if ($url) {
            # origin is the project's real remote, as on the reasoning side.
            [void](Invoke-ProjectGit $target remote add origin $url)
            $fetch = Invoke-ProjectGit $target fetch -q origin
            if ($fetch.Code -ne 0) { Write-Host "警告：fetch origin 失败（之后在工作端手动 fetch）：$($fetch.Text)" }
        }
    }
    Write-Host "CLONED_FROM=$from"
    Write-Host "HEAD=$((Invoke-ProjectGit $target rev-parse -q --verify HEAD).Text)"
    return 0
}

# The working tree (tracked files plus untracked, not ignored ones, byte for byte) as a commit
# whose parent is HEAD. A temporary index is used, so the real index and the files stay as
# they are.
function New-WorktreeSnapshot {
    param([string]$Repo)
    $head = Invoke-ProjectGit $Repo rev-parse -q --verify HEAD
    if ($head.Code -ne 0) { throw "仓库还没有提交：$Repo" }
    $index = Join-Path (Get-StateDirectory) "snapshot-$PID.index"
    $env:GIT_INDEX_FILE = $index
    try {
        $steps = @(@('read-tree', 'HEAD'), @('-c', 'core.autocrlf=false', '-c', 'core.safecrlf=false', 'add', '-A'))
        foreach ($step in $steps) {
            $result = Invoke-ProjectGit $Repo @step
            if ($result.Code -ne 0) { throw "git $($step -join ' ') 失败：$($result.Text)" }
        }
        $tree = Invoke-ProjectGit $Repo write-tree
        if ($tree.Code -ne 0) { throw "git write-tree 失败：$($tree.Text)" }
    } finally {
        Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $index -Force -ErrorAction SilentlyContinue
    }
    Set-FallbackGitIdentity $Repo
    $commit = Invoke-ProjectGit $Repo commit-tree $tree.Text -p $head.Text -m 'local-offload: working-tree snapshot'
    if ($commit.Code -ne 0) { throw "git commit-tree 失败：$($commit.Text)" }
    return [pscustomobject]@{ Tree = $tree.Text; Commit = $commit.Text; Head = $head.Text }
}

function Invoke-ProjectSnapshot {
    $config = Get-RequiredConfig
    $repo = Get-FullWorkingPath (Get-ArgumentPath $WorkingPathB64 '-WorkingPathB64')
    if (-not (Test-GitTopLevel $repo)) { Write-Host "不是 git 仓库：$repo"; return 1 }
    $snapshot = New-WorktreeSnapshot $repo
    [void](Invoke-ProjectGit $repo update-ref refs/local-offload/working/snapshot $snapshot.Commit)
    if ($Push) {
        $reasoningPath = (Get-ArgumentPath $ReasoningPathB64 '-ReasoningPathB64').TrimEnd('/')
        $push = Invoke-ProjectGit $repo push -q --no-verify "$($config.reasoningHost):$reasoningPath" "+$($snapshot.Commit):refs/local-offload/working/snapshot"
        if ($push.Code -ne 0) { Write-Host "推送快照到推理端失败：$($push.Text)"; return 1 }
    }
    $branch = Invoke-ProjectGit $repo symbolic-ref -q --short HEAD
    Write-Host "TREE=$($snapshot.Tree)"
    Write-Host "SNAPSHOT=$($snapshot.Commit)"
    Write-Host "HEAD=$($snapshot.Head)"
    Write-Host "BRANCH=$(if ($branch.Code -eq 0) { $branch.Text })"
    return 0
}

# Make the working-side repository match the reasoning side's snapshot: HEAD and branch move
# to the snapshot's parent, the files become the snapshot. Nothing is lost: uncommitted work
# is stashed first, and a branch tip that is not an ancestor of the new HEAD keeps a backup
# branch.
function Invoke-ProjectApply {
    $config = Get-RequiredConfig
    $repo = Get-FullWorkingPath (Get-ArgumentPath $WorkingPathB64 '-WorkingPathB64')
    $reasoningPath = (Get-ArgumentPath $ReasoningPathB64 '-ReasoningPathB64').TrimEnd('/')
    if (-not $Sha) { Write-Host 'project-apply 需要 -Sha <推理端快照提交>'; return 1 }
    if (-not (Test-GitTopLevel $repo)) { Write-Host "不是 git 仓库：$repo"; return 1 }
    Set-NonInteractiveGit
    $fetch = Invoke-ProjectGit $repo fetch -q --no-tags "$($config.reasoningHost):$reasoningPath" '+refs/local-offload/reasoning/snapshot:refs/local-offload/reasoning/snapshot'
    if ($fetch.Code -ne 0) { Write-Host "从推理端 fetch 快照失败：$($fetch.Text)"; return 1 }
    if ((Invoke-ProjectGit $repo rev-parse refs/local-offload/reasoning/snapshot).Text -ne $Sha) {
        Write-Host "推理端的快照已经变了（不是 $Sha），重新运行 pair.sh。"
        return 1
    }
    $target = Invoke-ProjectGit $repo rev-parse -q --verify "$Sha^1"
    if ($target.Code -ne 0) { Write-Host "快照 $Sha 没有父提交。"; return 1 }
    $target = $target.Text
    Set-FallbackGitIdentity $repo
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $message = 'local-offload: pair with the reasoning side'

    $stashed = '0'
    if ((Invoke-ProjectGit $repo status --porcelain).Text) {
        $stash = Invoke-ProjectGit $repo stash push -q -u -m 'local-offload: before pairing'
        if ($stash.Code -ne 0) { Write-Host "git stash 失败，没有改动：$($stash.Text)"; return 1 }
        $stashed = '1'
    }
    $backup = ''
    $oldHead = (Invoke-ProjectGit $repo rev-parse -q --verify HEAD).Text
    $oldBranch = Invoke-ProjectGit $repo symbolic-ref -q --short HEAD
    $keep = if ($Branch) { (Invoke-ProjectGit $repo rev-parse -q --verify "refs/heads/$Branch").Text }
    elseif ($oldBranch.Code -ne 0) { $oldHead }  # detached: the old HEAD is on no branch
    if ($keep -and $keep -ne $target -and (Invoke-ProjectGit $repo merge-base --is-ancestor $keep $target).Code -ne 0) {
        $backup = "local-offload-backup/$(if ($Branch) { $Branch } else { 'detached' })-$stamp"
        $made = Invoke-ProjectGit $repo branch $backup $keep
        if ($made.Code -ne 0) { Write-Host "建备份分支失败，没有改动 HEAD：$($made.Text)"; return 1 }
    }
    $steps = @(if ($Branch) {
            @(@('update-ref', '-m', $message, "refs/heads/$Branch", $target), @('symbolic-ref', '-m', $message, 'HEAD', "refs/heads/$Branch"))
        } else {
            @(, @('update-ref', '-m', $message, '--no-deref', 'HEAD', $target))
        })
    $steps += @(@('-c', 'core.autocrlf=false', 'read-tree', '-u', '--reset', $Sha), @('reset', '-q'))
    foreach ($step in $steps) {
        $result = Invoke-ProjectGit $repo @step
        if ($result.Code -ne 0) { Write-Host "git $($step -join ' ') 失败：$($result.Text)"; return 1 }
    }
    Write-Host "STASHED=$stashed"
    Write-Host "BACKUP=$backup"
    Write-Host "HEAD=$target"
    Write-Host "BRANCH=$Branch"
    return 0
}

function Invoke-ProjectAdd {
    $config = Get-RequiredConfig
    if (-not $Project) { Write-Host 'project-add 需要 -Project <name>'; return 1 }
    $workingPath = Get-FullWorkingPath (Get-ArgumentPath $WorkingPathB64 '-WorkingPathB64')
    $reasoningPath = (Get-ArgumentPath $ReasoningPathB64 '-ReasoningPathB64').TrimEnd('/')
    if (-not (Test-Path -LiteralPath $workingPath -PathType Container)) { Write-Host "工作端目录不存在：$workingPath"; return 1 }
    foreach ($other in $config.projects) {
        $same = ($other.name -eq $Project), ($other.reasoningPath -eq $reasoningPath), ($other.workingPath -ieq $workingPath)
        if ($same -notcontains $false) { Write-Host "项目已登记：$Project"; return 0 }
        if ($same -contains $true) {
            Write-Host "与已登记的项目 $($other.name)（$($other.reasoningPath) <-> $($other.workingPath)）冲突，没有改动。"
            return 1
        }
    }
    $config.projects.Add((New-ProjectEntry $Project $workingPath $reasoningPath 0 $null))
    if (-not $config.workingDevRoot) { $config.workingDevRoot = Split-Path -Parent $workingPath }
    if (-not $config.reasoningDevRoot) { $config.reasoningDevRoot = $reasoningPath -replace '/[^/]+$', '' }
    Save-ConfigProjects -Config $config
    Write-Host "项目已登记：$Project  $reasoningPath <-> $workingPath"
    return 0
}

function Invoke-ProjectRemove {
    $config = Get-RequiredConfig
    $entry = if ($Project) { Select-ConfigProject -Config $config -Name $Project }
    if (-not $entry) { Write-Host "没有这个项目：$Project"; return 1 }
    $mutagen = Get-MutagenExecutable
    if ($mutagen) {
        $session = Get-MutagenSessionName -WorkingProjectPath $entry.workingPath
        & $mutagen sync list $session *> $null
        if ($LASTEXITCODE -eq 0) {
            & $mutagen sync terminate $session 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) { Write-Host "无法结束会话 $session，配置没有改动。"; return 1 }
        }
    }
    [void]$config.projects.Remove($entry)
    Save-ConfigProjects -Config $config
    Write-Host "项目已删除：$($entry.name)（两端目录都保留）"
    return 0
}

# ---------------------------------------------------------------- single-git pairing
# git lives on the reasoning side only; the working-side folder is a build mirror that the
# first sync fills. Nothing the user owns is deleted: it is moved aside and the new place is
# printed.

function Get-BackupStamp { return (Get-Date -Format 'yyyyMMdd-HHmmss') }

# One rename on the same volume: it happens completely or not at all. (Move-Item is not
# enough: when a file inside is held open it moves what it can and leaves the rest.)
function Move-PathAtomic {
    param([string]$Path, [string]$Destination)
    try {
        if (Test-Path -LiteralPath $Path -PathType Container) { [System.IO.Directory]::Move($Path, $Destination) }
        else { [System.IO.File]::Move($Path, $Destination) }
    } catch {
        $inner = $_.Exception.InnerException
        throw $(if ($inner) { $inner.Message } else { $_.Exception.Message })
    }
}

# True when one path is the other or lies inside it (Windows paths, case-insensitive).
function Test-PathOverlap {
    param([string]$First, [string]$Second)
    $one = (Get-FullWorkingPath $First) + '\'
    $two = (Get-FullWorkingPath $Second) + '\'
    return ($one.StartsWith($two, [StringComparison]::OrdinalIgnoreCase) -or $two.StartsWith($one, [StringComparison]::OrdinalIgnoreCase))
}

# Stops dev-start's process tree when it runs in $Path or below.
function Stop-DevServerIn {
    param([string]$Path)
    $state = Read-StateJson -Name 'vite.json'
    if (-not $state -or -not $state.cwd) { return }
    $inside = ((Get-FullWorkingPath $state.cwd) + '\').StartsWith((Get-FullWorkingPath $Path) + '\', [StringComparison]::OrdinalIgnoreCase)
    if (-not $inside) { return }
    $process = Get-TrackedProcess -State $state
    if ($process) {
        Write-Host "停止在该目录运行的 dev server（PID $($process.Id)）..."
        [void](Stop-ProcessTree -ProcessId $process.Id)
    }
    Remove-StateJson -Name 'vite.json'
}

function Invoke-ProjectPrepare {
    $config = Get-RequiredConfig
    $path = Get-FullWorkingPath (Get-ArgumentPath $WorkingPathB64 '-WorkingPathB64')
    $reasoningPath = (Get-ArgumentPath $ReasoningPathB64 '-ReasoningPathB64').TrimEnd('/')
    $refused = ''
    if (Test-Path -LiteralPath $path -PathType Leaf) { $refused = "$path 是一个文件，不是目录" }
    foreach ($other in $config.projects) {
        if ($refused) { break }
        if (Test-PathOverlap $path $other.workingPath) {
            $refused = "$path 与已配对项目 $($other.name) 的工作端目录 $($other.workingPath) 重叠"
        }
    }
    $pairedHere = Select-ConfigProject -Config $config -ReasoningPath $reasoningPath
    if (-not $refused -and $pairedHere) {
        $refused = "推理端目录 $reasoningPath 已属于项目 $($pairedHere.name)（工作端目录 $($pairedHere.workingPath)）"
    }
    if ($refused) { Write-Host "REFUSED=$refused"; return 2 }

    $movedTo = ''
    if (Test-Path -LiteralPath $path -PathType Container) {
        if (Get-ChildItem -LiteralPath $path -Force | Select-Object -First 1) {
            Stop-DevServerIn $path
            $movedTo = "$path.local-offload-bak-$(Get-BackupStamp)"
            if (Test-Path -LiteralPath $movedTo) { Write-Host "ERROR=备份位置已存在：$movedTo; retry in a second"; return 1 }
            try {
                Move-PathAtomic $path $movedTo
            } catch {
                Write-Host "ERROR=$($_.Exception.Message); close programs using $path (an editor, a dev server) and retry"
                return 1
            }
        }
    }
    if ($movedTo) { Write-Host "[local-offload] 原有文件已移到 $movedTo" }
    try {
        New-Item -ItemType Directory -Path $path -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-Host "MOVED_TO=$movedTo"
        $where = if ($movedTo) { "; the original files are in $movedTo" } else { '' }
        Write-Host "ERROR=cannot create ${path}: $($_.Exception.Message)$where"
        return 1
    }
    Write-Host "PREPARED=$path"
    Write-Host "MOVED_TO=$movedTo"
    return 0
}

# Number of files and their total size under a folder (or of one file).
function Get-TreeStats {
    param([string]$Path)
    $files = @(if (Test-Path -LiteralPath $Path -PathType Leaf) { Get-Item -LiteralPath $Path -Force }
        else { Get-ChildItem -LiteralPath $Path -Recurse -Force -File })
    $bytes = [long]0
    foreach ($file in $files) { $bytes += $file.Length }
    return [pscustomobject]@{ Files = $files.Count; Bytes = $bytes }
}

function Remove-EmptyFolder {
    param([string]$Path)
    if ((Test-Path -LiteralPath $Path -PathType Container) -and -not (Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-ProjectDetachGit {
    $config = Get-RequiredConfig
    if (-not $Project) { Write-Host 'project-detach-git 需要 -Project <name>'; return 1 }
    $entry = Select-ConfigProject -Config $config -Name $Project
    if (-not $entry) { [void](Select-TaskProject -Config $config); return 4 }
    $git = Join-Path $entry.workingPath '.git'
    if (-not (Test-Path -LiteralPath $git)) { Write-Host 'MOVED_TO='; return 0 }
    $backup = Join-Path $env:USERPROFILE ".local-offload\git-backups\$($entry.name)-$(Get-BackupStamp)"
    if (Test-Path -LiteralPath $backup) { Write-Host "ERROR=备份位置已存在：$backup; retry in a second"; return 1 }
    $target = Join-Path $backup '.git'
    $rootOf = { param($p) [System.IO.Path]::GetPathRoot((Get-FullWorkingPath $p)) }
    # Test hook (LOCAL_OFFLOAD_TEST_DETACH): 'cross-volume' takes the other-volume path on one
    # volume; 'short-copy' also drops a file from the copy, as a copy that stopped half-way.
    $testHook = [string]$env:LOCAL_OFFLOAD_TEST_DETACH
    if (-not $testHook -and (& $rootOf $git) -ieq (& $rootOf $backup)) {
        try {
            New-Item -ItemType Directory -Path $backup -Force -ErrorAction Stop | Out-Null
            Move-PathAtomic $git $target
        } catch {
            Remove-EmptyFolder $backup
            Write-Host "ERROR=$($_.Exception.Message); close programs using $git (an editor, a git client) and retry"
            return 1
        }
    } else {
        # Another volume: a move would copy, then delete, and could stop half-way. Rename .git out
        # of the synced folder first (atomic, same volume), copy it, check the copy, and only
        # then delete the renamed one. A failure leaves the renamed .git whole.
        $staged = "$($entry.workingPath.TrimEnd('\')).local-offload-git-$(Get-BackupStamp)"
        try {
            Move-PathAtomic $git $staged
        } catch {
            Write-Host "ERROR=$($_.Exception.Message); close programs using $git (an editor, a git client) and retry"
            return 1
        }
        try {
            New-Item -ItemType Directory -Path $backup -Force -ErrorAction Stop | Out-Null
            Copy-Item -LiteralPath $staged -Destination $target -Recurse -Force -ErrorAction Stop
            if ($testHook -eq 'short-copy') {
                Get-ChildItem -LiteralPath $target -Recurse -Force -File | Select-Object -First 1 | Remove-Item -Force
            }
            $from = Get-TreeStats $staged
            $to = Get-TreeStats $target
            if ($from.Files -ne $to.Files -or $from.Bytes -ne $to.Bytes) {
                throw "the copy is incomplete ($($to.Files) of $($from.Files) files, $($to.Bytes) of $($from.Bytes) bytes)"
            }
        } catch {
            $message = $_.Exception.Message
            # $staged is only read above, so it is still whole: drop the partial copy.
            Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
            Remove-EmptyFolder $backup
            $where = "; .git is whole in $staged"
            if (Test-Path -LiteralPath $target) { $where += " and a partial copy is in $target" }
            Write-Host "ERROR=${message}${where}"
            return 1
        }
        try {
            Remove-Item -LiteralPath $staged -Recurse -Force -ErrorAction Stop
        } catch {
            # The backup is complete and checked; only the leftover could not be deleted.
            Write-Host "[local-offload] 警告：.git 已完整复制到 $target，但没能删除 $staged（$($_.Exception.Message)）；确认后可手动删除。"
        }
    }
    Write-Host "[local-offload] 工作端的 .git 已移到 $target"
    Write-Host "MOVED_TO=$target"
    return 0
}

# ---------------------------------------------------------------- extensions
function Get-NamedExtension {
    param($Config)
    if (-not $Extension) { Write-Host '需要 -Extension <name>'; return $null }
    $ext = (Get-Extensions -Config $Config) | Where-Object { $_.name -eq $Extension } | Select-Object -First 1
    if (-not $ext) { Write-Host "没有扩展 $Extension（$($Config.extensionsPath)）"; return $null }
    if ($ext.error) { Write-Host "扩展 $Extension 的 extension.json 无效：$($ext.error)"; return $null }
    if (-not $ext.enabled) { Write-Host "扩展 $Extension 已停用（enabled: false）"; return $null }
    return $ext
}

function Show-Extensions {
    $config = Get-RequiredConfig
    $tunnel = Get-ExtensionTunnel
    Write-Host "EXTENSIONS_PATH=$($config.extensionsPath)"
    Write-Host "EXT_TUNNEL=$(if ($tunnel.Process) { "running pid $($tunnel.Process.Id): $($tunnel.State.forwards)" } else { 'stopped' })"
    foreach ($ext in (Get-Extensions -Config $config)) {
        $status = if ($ext.error) { "invalid: $($ext.error)" } elseif (-not $ext.enabled) { 'disabled' }
        elseif (-not $ext.healthPort) { 'enabled' }
        elseif (Test-TcpPort -Port $ext.healthPort) { "enabled, up (port $($ext.healthPort) listens)" }
        else { "enabled, down (port $($ext.healthPort) not listening)" }
        $forwards = ($ext.forwards | ForEach-Object { Format-Forward $_ }) -join ' '
        $start = if ($ext.start) { 'start' } else { 'no start' }
        Write-Host "EXT=$($ext.name)`t$status`tforwards: $(if ($forwards) { $forwards } else { '-' })`t$start`t$($ext.description)"
    }
    return 0
}

function Invoke-ExtStart {
    $config = Get-RequiredConfig
    $ext = Get-NamedExtension $config
    if (-not $ext) { return 1 }
    if ((Start-ExtensionTunnel -Config $config) -ne 0) { return 1 }
    if ($ext.healthPort -and (Test-TcpPort -Port $ext.healthPort)) {
        Write-Host "$($ext.name) 已在运行（工作端端口 $($ext.healthPort) 在监听）。"
        return 0
    }
    if (-not $ext.start) {
        Write-Host "扩展 $($ext.name) 没有 start 命令：请用户在工作端启动这个工具。$($ext.description)"
        return 2
    }
    $stateName = "ext-$($ext.name).json"
    if (Get-TrackedProcess -State (Read-StateJson -Name $stateName)) {
        Write-Host "$($ext.name) 已启动，仍在等待端口 $($ext.healthPort)。"
    } else {
        $logPath = Join-Path (Get-LocalOffloadDir) "ext-$($ext.name).log"
        $processId = Start-DetachedCommand -Name "ext-$($ext.name)" -Command $ext.start.command -WorkingDirectory $ext.start.cwd -LogPath $logPath
        if (-not $processId) { return 1 }
        Write-StateJson -Name $stateName -Value ([pscustomobject]@{ pid = $processId; startedAt = (Get-Date).ToString('o'); log = $logPath }) | Out-Null
        Write-Host "已启动 $($ext.name)（PID $processId），日志：$logPath"
    }
    if (-not $ext.healthPort) { return 0 }
    $deadline = (Get-Date).AddSeconds($ext.start.waitSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-TcpPort -Port $ext.healthPort) { Write-Host "$($ext.name) 就绪：端口 $($ext.healthPort)"; return 0 }
        Start-Sleep -Milliseconds 500
    }
    Write-Host "$($ext.start.waitSec)s 内端口 $($ext.healthPort) 没有监听。最近日志："
    Show-LogTail -Path (Join-Path (Get-LocalOffloadDir) "ext-$($ext.name).log") -Lines $Lines
    return 1
}

function Invoke-ExtStop {
    $config = Get-RequiredConfig
    $ext = Get-NamedExtension $config
    if (-not $ext) { return 1 }
    $code = 0
    if ($ext.stop) { $code = Invoke-ChildCommand -Command $ext.stop.command -WorkingDirectory $ext.stop.cwd }
    $stateName = "ext-$($ext.name).json"
    $state = Read-StateJson -Name $stateName
    $process = Get-TrackedProcess -State $state
    if ($process) { [void](Stop-ProcessTree -ProcessId $process.Id); Write-Host "已停止 $($ext.name)（PID $($process.Id)）。" }
    elseif (-not $ext.stop) { Write-Host "没有由 ext-start 启动的 $($ext.name) 进程。" }
    if ($state) { Remove-StateJson -Name $stateName }
    return $code
}

# PROTOCOL= is the integer in the PROTOCOL file at the repository root (bumped when what the
# reasoning side relies on in this script changes); REV= is the checkout's short commit.
function Show-ProtocolVersion {
    $repo = Split-Path -Parent $PSScriptRoot
    $file = Join-Path $repo 'PROTOCOL'
    $protocol = if (Test-Path -LiteralPath $file) { (Get-Content -LiteralPath $file -Raw).Trim() } else { '0' }
    $rev = (& git -C $repo rev-parse --short HEAD 2>$null)
    if (-not $rev) { $rev = 'unknown' }
    Write-Host "PROTOCOL=$protocol"
    Write-Host "REV=$rev"
    return 0
}

function Invoke-NamedTask {
    param([string]$Name, $Config)
    $definition = Get-TaskDefinition -Config $Config -Name $Name
    if (-not $definition -or [string]::IsNullOrWhiteSpace($definition.command)) {
        Write-Host "未知任务：$Name"
        Write-Host '内置任务：chrome-start, chrome-restart, chrome-status, chrome-gpu, dev-start, dev-stop, dev-logs, sync-status, sync-resume, sync-flush, sync-create, sync-pause, host-repair, self-update, __version__, git-state, git-adopt, git-eol, projects, project-lookup, project-clone, project-snapshot, project-apply, project-add, project-remove, project-prepare, project-detach-git, ext-list, ext-reload, ext-start, ext-stop'
        $names = @($Config.tasks.PSObject.Properties | ForEach-Object Name)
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
    # The reasoning side's probe asks this first: it needs no project and no config.
    if ($PSCmdlet.ParameterSetName -eq 'Task' -and $Task -eq '__version__') { exit (Show-ProtocolVersion) }
    if ($ConfigPath) { $ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path }
    $config = Get-RequiredConfig

    if ($PSCmdlet.ParameterSetName -eq 'Base64') {
        try {
            $bytes = [System.Convert]::FromBase64String($CommandBase64)
        } catch {
            throw 'CommandBase64 不是合法 Base64。'
        }
        $command = [System.Text.Encoding]::UTF8.GetString($bytes)
        if ([string]::IsNullOrWhiteSpace($command)) { throw '解码后的命令为空。' }
        if ($Project -and -not (Select-TaskProject -Config $config)) { exit 4 }
        if (Select-TaskProject -Config $config -Quiet) {
            if (-not $NoFlush) { [void](Invoke-SyncFlush -Config $config) }
            Write-GitHeadWarning -Config $config
            $directory = $config.workingProjectPath
        } else {
            # Not in a paired project: run where nothing project-specific can go wrong.
            $directory = $env:USERPROFILE
            Write-Host "UNPAIRED=$(ConvertFrom-Base64Url $ReasoningPathB64)"
            Write-Host "[local-offload] $(ConvertFrom-Base64Url $ReasoningPathB64) 不在已配对的项目里；命令在 $directory 运行。"
        }
        exit (Invoke-ChildCommand -Command $command -WorkingDirectory $directory)
    }

    $name = $Task.ToLowerInvariant()
    switch ($name) {
        'chrome-start' { exit (Start-ChromeViaTask) }
        'chrome-restart' { exit (Restart-Chrome) }
        'chrome-status' { exit (Invoke-ChromeCdpScript -Action status) }
        'chrome-gpu' { exit (Invoke-ChromeCdpScript -Action gpu) }
        'self-update' { exit (Update-SelfCheckout) }
        { $_ -in 'host-repair', 'chrome-task-repair' } { exit (Invoke-HostRepair) }
        'projects' { exit (Show-Projects) }
        'project-lookup' { exit (Invoke-ProjectLookup) }
        'project-clone' { exit (Invoke-ProjectClone) }
        'project-snapshot' { exit (Invoke-ProjectSnapshot) }
        'project-apply' { exit (Invoke-ProjectApply) }
        'project-add' { exit (Invoke-ProjectAdd) }
        'project-remove' { exit (Invoke-ProjectRemove) }
        'project-prepare' { exit (Invoke-ProjectPrepare) }
        'project-detach-git' { exit (Invoke-ProjectDetachGit) }
        'ext-list' { exit (Show-Extensions) }
        'ext-reload' { exit (Start-ExtensionTunnel -Config $config -Force) }
        'ext-start' { exit (Invoke-ExtStart) }
        'ext-stop' { exit (Invoke-ExtStop) }
        '__list__' {
            [void](Select-TaskProject -Config $config -Quiet)
            exit (Invoke-NamedTask -Name $name -Config $config)
        }
    }

    # Everything else runs in a project.
    if (-not (Select-TaskProject -Config $config)) { exit 4 }
    switch ($name) {
        'dev-start' { exit (Start-DevServer) }
        'dev-stop' { exit (Stop-DevServer) }
        'dev-logs' { exit (Show-DevLogs) }
        'sync-status' { exit (Invoke-SyncTask -Action status) }
        'sync-resume' { exit (Invoke-SyncTask -Action resume) }
        'sync-pause' { exit (Invoke-SyncTask -Action pause) }
        'sync-create' { exit (Invoke-SyncTask -Action create) }
        'sync-flush' { exit (Invoke-SyncFlush -Config $config -Verbose) }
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
