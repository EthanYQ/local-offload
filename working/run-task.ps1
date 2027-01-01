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
      svc-start       后台启动项目的一个服务（-Service <name>，默认 dev；或 -Port <n> 按端口找服务）。
                      WMI 脱离 SSH 会话，日志写入 working/logs/<项目>/<服务>.log。已在运行时直接返回 0；
                      端口被另一个服务占用时先停掉它；达到 maxServices 时 SERVICES_FULL=，退出 3；
                      -Port 找不到服务时 NO_SERVICE=，退出 5
      svc-stop        停止一个服务（-Service，默认 dev）；-All 停止本项目的所有服务
      svc-logs        查看服务日志最近 N 行（-Service，-Lines）
      svc-list        列出调用方项目的服务（-All：所有项目）：SERVICE=<项目>/<服务>⇥端口⇥running|stopped⇥PID，
                      MAX_SERVICES=，RUNNING=（所有项目），PORT_CONFLICT=
      dev-start       同 svc-start -Service dev（Vite）
      dev-stop        同 svc-stop -Service dev
      dev-logs        同 svc-logs -Service dev
      sync-status     查看本项目的 Mutagen 会话；Watching 退出 0，有冲突退出 2，其他退出 1
      sync-resume     恢复暂停的 Mutagen 会话并 flush 一次，然后同 sync-status
      sync-flush      立即同步一轮（推理端刚改完文件时用，比等 Mutagen 的 10 秒轮询快）
      sync-create     （重新）创建本项目的 Mutagen 会话，-SyncMode two-way-resolved|two-way-safe；
                      -IgnoreB64：不同步的子目录（嵌套的其他工作空间），保存为项目的 syncIgnores
      sync-pause      暂停本项目的 Mutagen 会话
      host-repair     把计划任务（conhost --headless，不抢焦点）和桌面快捷方式（启动、停止）重新指向本仓库；
                      改名前的配置键一并改写。chrome-task-repair 是它的旧名
      self-update     把本仓库快进到最新的发布标签 vX.Y.Z（分支 release）；还没有标签时，或 -Channel main，
                      git pull --ff-only 分支 main。有未提交的改动时不动，退出 2
      bridge-restart  在桌面会话里重启桥接（计划任务 LocalOffload-BridgeRestart 运行 bridge-restart.ps1），
                      先开一条救援隧道（RESCUE_PORT=，只转发 SSH，限时关闭）。立即返回：BRIDGE_RESTART=started；
                      -IfStale 时桥接已在运行当前代码则 BRIDGE_RESTART=not-needed（BRIDGE_CODE=current|stale|down）
      bridge-restart-status  上一次重启的进度与结果（STATUS=running|rescue-failed|done，OK=，START_EXIT=）
                      和 bridge-restart.log 最近 -Lines 行

    项目（多项目与配对，见 references/projects.md；参数里的路径用 base64url 传递）：
      projects        列出已配对的项目、两端的开发目录和镜像根目录（MIRROR_ROOT=）：
                      PROJECT=<name>⇥推理端目录⇥工作端目录⇥dev 端口⇥<服务>:<端口>,...⇥基础项目（无则 -）
      project-lookup  -ReasoningPathB64 [-WorkingPathB64]：该推理端目录是否已配对、配对的工作端目录
                      里有没有 .git（PAIRED_HAS_GIT）、是否在镜像根目录之外（PAIRED_OUTSIDE）；
                      镜像根目录（MIRROR_ROOT）和该项目的镜像目录（MIRROR=<镜像根目录>\<同名>）；
                      工作端候选目录（默认 workingDevRoot\<同名>，即用户自己的检出）
                      是否存在、是否 git 仓库、origin、HEAD、分支、有无未提交改动（key=value）
      project-prepare -WorkingPathB64 -ReasoningPathB64：为配对准备一个空的工作端目录，须位于
                      镜像根目录之内（否则 REFUSED=，退出 2）。不存在则创建；
                      不为空则整个移到同级的 <目录>.local-offload-bak-<时间>（MOVED_TO=）再建空目录。
                      先停止在该目录运行的服务。是文件或已属于某个项目时 REFUSED=，退出 2；
                      移动失败（文件被占用）时 ERROR=，退出 1，什么也没有移动。
                      加 -CopyFromB64 <现有检出>：目标须不存在或为空（不移动任何东西），再把该检出里的
                      node_modules、dist 目录复制进来（COPIED=，失败时 COPY_WARNING=）；该检出本身不变。
                      先统计要复制的大小（COPY_BYTES=）；加 -CopyLimitBytes <n> 且超过时 COPY_TOO_LARGE=，
                      退出 3，什么也没有创建
      project-detach-git -Project <name>：把项目工作端目录里的 .git（目录，或 worktree 的 .git 文件）
                      移到 %USERPROFILE%\.local-offload\git-backups\<name>-<时间>\.git（MOVED_TO=）
      project-relocate -Project <name>：把镜像根目录之外的项目目录整个移到 <镜像根目录>\<name>：
                      停止其服务，结束其 Mutagen 会话，移动目录（同一卷，一次完成或完全不动），
                      改写 workingPath。输出 RELOCATED_FROM=、RELOCATED_TO=；已在镜像根目录内时
                      RELOCATED=already。目标已有内容、跨卷时 REFUSED=，退出 2；移动失败 ERROR=，退出 1。
                      之后由推理端重建会话（pair.sh --relocate）
      project-add     -Project <name> -WorkingPathB64 -ReasoningPathB64 [-Base <项目>]：登记到 config.local.json，
                      并分配一个没有被其他项目或服务使用的 devServerPort（DEV_SERVER_PORT=），
                      其他服务的端口同样另配（PORTS=）。-Base：该工作空间（git worktree）沿用基础项目的
                      tasks 和 services；project-prepare 也认 -Base（允许嵌套在基础项目的推理端目录里）
      project-remove  -Project <name>：停止该项目的服务，结束它的 Mutagen 会话并从配置删除（两端目录保留）；
                      -DeleteMirror：工作端目录在镜像根目录之内时一并删除（MIRROR_DELETED= / MIRROR_KEPT=）

    扩展（自定义工具的端口转发，见 docs/extending.md；extension.json 放在 extensionsPath 下）：
      ext-list        列出扩展、各自的转发、工作端端口是否在监听、扩展隧道是否在运行
      ext-reload      按当前的 extension.json 重启扩展隧道（第二条 SSH 隧道，不影响主隧道）
      ext-start       -Extension <name>：确保扩展隧道在运行；有 start 命令时在后台启动该工具（无窗口）
                      并等它的端口；没有 start 命令且未运行时退出 2（请用户启动）
      ext-stop        -Extension <name>：运行 stop 命令，或停止 ext-start 启动的进程树

    项目任务（配置任务、临时命令、svc-*、dev-*、sync-*）在哪个项目里运行：-Project <name>，
    否则是 -ReasoningPathB64（推理端调用方所在目录）所在的项目，都没给时是第一个项目。
    给了目录却没有配对的项目时打印 UNPAIRED=<目录> 并退出 4；临时命令则改在用户主目录运行。

    配置任务（typecheck、build 等）和 -CommandBase64 运行前会先 flush 一次 Mutagen，
    保证工作端看到推理端刚做的修改；-NoFlush 跳过。临时命令默认在本进程内运行，
    -Isolated 改为新开一个 pwsh 进程（命令会改动进程级状态时使用）。

    每个项目（工作空间）的服务都用自己的端口：与更早的项目冲突的端口自动另配，存入项目的 ports。
    命令里的占位符：{{port}}、{{port:<服务>}}、{{devServerPort}}、{{project}}、{{workingProjectPath}}、
    {{reasoningProjectPath}}；127.0.0.1:<端口> / localhost:<端口> 指向被另配的端口时自动改写。

    -TimeoutSec N：N 秒后结束本次运行及其启动的所有进程，退出 124（默认不限时）。
    -WatchCaller：标准输入到达末尾（推理端 work-task.sh 已退出或被杀、连接断开）时，
    同样结束本次运行启动的所有进程并退出（125）。work-task.sh 在等待期间一直保持标准输入打开；
    命令本身的标准输入改为 NUL。两者都记入 working/run-task.log。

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

    # The project a project task runs in, by name or by the reasoning-side directory the caller
    # is in (reasoning/work-task.sh passes it). Paths travel as base64url: cmd.exe
    # passes them through untouched.
    [ValidatePattern('^[A-Za-z0-9._-]*$')][string]$Project = '',
    [ValidatePattern('^[A-Za-z0-9_-]*$')][string]$ReasoningPathB64 = '',
    [ValidatePattern('^[A-Za-z0-9_-]*$')][string]$WorkingPathB64 = '',
    # project-prepare: an existing checkout whose node_modules and dist folders are copied
    # into the new folder (Mutagen never syncs those). The checkout itself is not changed.
    [ValidatePattern('^[A-Za-z0-9_-]*$')][string]$CopyFromB64 = '',
    # project-prepare -CopyFromB64: refuse (exit 3, nothing created) when the folders to copy
    # hold more than this many bytes. 0: no limit.
    [ValidateRange(0, [long]::MaxValue)][long]$CopyLimitBytes = 0,
    [ValidateSet('two-way-resolved', 'two-way-safe')][string]$SyncMode = 'two-way-resolved',
    # sync-create: the folders (relative, one per line, base64url) the project's sync leaves
    # out because other workspaces live there (git worktrees nested in the project). Saved in
    # the project's syncIgnores; without it sync-create keeps the saved list.
    [ValidatePattern('^[A-Za-z0-9_-]*$')][string]$IgnoreB64 = '',
    # project-add / project-prepare: the project this workspace is made from (a git worktree of
    # it). It inherits that project's tasks and services, with ports of its own.
    [ValidatePattern('^[A-Za-z0-9._-]*$')][string]$Base = '',
    # project-remove: also delete the working-side folder when it lies in the mirror root.
    [switch]$DeleteMirror,
    # ext-start / ext-stop
    [ValidatePattern('^[A-Za-z0-9._-]*$')][string]$Extension = '',
    # svc-*: the service (default dev), or for svc-start the port it listens on; svc-stop -All
    # stops every service of the project.
    [ValidatePattern('^[A-Za-z0-9._-]*$')][string]$Service = '',
    [ValidateRange(0, 65535)][int]$Port = 0,
    [switch]$All,
    # self-update: release (the newest vX.Y.Z tag) or main (the main tip, for testing)
    [ValidateSet('release', 'main')][string]$Channel = 'release',
    # bridge-restart: only when the running bridge holds older code than this checkout
    [switch]$IfStale,
    # Stop this run and everything it started after N seconds; exit 124. 0: no limit.
    [ValidateRange(0, 604800)][int]$TimeoutSec = 0,
    # Stop this run and everything it started when standard input reaches end of file:
    # reasoning/work-task.sh keeps it open while it waits.
    [switch]$WatchCaller
)

$ErrorActionPreference = 'Stop'
$script:Config = $null
$script:BoundParameters = $PSBoundParameters
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'services.ps1')
Initialize-Utf8Console

# The config, read once; for project tasks main() has already made the task's project active.
function Get-RequiredConfig {
    if (-not $script:Config) {
        $script:Config = Read-LocalOffloadConfig -Path $ConfigPath
        # Every workspace's services get ports of their own (services.ps1).
        try { [void](Update-ProjectPorts -Config $script:Config) }
        catch { Write-Host "警告：无法为服务分配端口：$($_.Exception.Message)" }
    }
    return $script:Config
}

function ConvertTo-Base64Url {
    param([string]$Value)
    return [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Value)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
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
        Write-Host (Get-SchtasksFailureText -ExitCode $LASTEXITCODE -Reason (
                "计划任务 $taskName 不存在。请先在 Windows 本机运行：`n" +
                "  pwsh -NoProfile -File `"$(Join-Path $PSScriptRoot 'setup-host.ps1')`""))
        return 1
    }

    Write-Host "触发计划任务 $taskName ..."
    & schtasks.exe /run /tn $taskName | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Host (Get-SchtasksFailureText -ExitCode $LASTEXITCODE -Reason 'schtasks /run 失败。请确认当前 Windows 用户已交互式登录。')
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

# ---------------------------------------------------------------- services (services.ps1)
# The active project's service named -Service (default dev); $null after a message.
function Get-NamedService {
    param($Config, [string]$Name)
    if (-not $Name) { $Name = 'dev' }
    $entry = Select-ConfigProject -Config $Config -Name $Config.project
    $definition = Get-ServiceDefinition $Config $entry $Name
    if (-not $definition) {
        Write-Host "项目 $($Config.project) 没有服务 $Name。已定义：$((Get-ProjectServices $Config $entry | ForEach-Object name) -join ', ')"
    }
    return $definition
}

# svc-start's wait: -WaitSec when given, else the service's waitSec, else 20.
function Get-ServiceWait {
    param($Definition)
    if ($script:BoundParameters.ContainsKey('WaitSec')) { return $WaitSec }
    if ($Definition.waitSec -gt 0) { return [Math]::Min(600, $Definition.waitSec) }
    return $WaitSec
}

function Invoke-SvcStart {
    param([string]$Name)
    $config = Get-RequiredConfig
    $definition = Get-NamedService $config $Name
    if (-not $definition) { return 1 }
    return (Invoke-ServiceStart -Config $config -Definition $definition -WaitSec (Get-ServiceWait $definition) -Lines $Lines)
}

# svc-start -Port without -Service: the caller's project, if any, is already active.
function Invoke-SvcStartByPort {
    param([bool]$InProject)
    $config = Get-RequiredConfig
    $current = if ($InProject) { Select-ConfigProject -Config $config -Name $config.project }
    $definition = Find-ServiceByPort -Config $config -Port $Port -Current $current
    if (-not $definition) {
        Write-Host "NO_SERVICE=$Port"
        Write-Host "[local-offload] 没有（唯一的）服务使用端口 $Port：在项目目录里调用，或用 -Service 指定。"
        return 5
    }
    if (-not (Test-Path -LiteralPath (Select-ConfigProject -Config $config -Name $definition.project).workingPath)) {
        Write-Host "项目 $($definition.project) 的工作端目录不存在。"
        return 1
    }
    return (Invoke-ServiceStart -Config $config -Definition $definition -WaitSec (Get-ServiceWait $definition) -Lines $Lines)
}

function Invoke-SvcStop {
    param([string]$Name)
    $config = Get-RequiredConfig
    if ($All) { return (Stop-ProjectServices -Config $config -ProjectEntry (Select-ConfigProject -Config $config -Name $config.project) -PortFallback) }
    $definition = Get-NamedService $config $Name
    if (-not $definition) {
        # A service no longer in the config may still run.
        $definition = [pscustomobject]@{ project = $config.project; name = $Name; port = 0 }
        if (-not (Test-Path -LiteralPath (Get-ServiceStatePath $config.project $Name))) { return 1 }
    }
    return (Invoke-ServiceStop -Config $config -Definition $definition)
}

function Invoke-SvcLogs {
    param([string]$Name)
    $config = Get-RequiredConfig
    $definition = Get-NamedService $config $Name
    if (-not $definition) { $definition = [pscustomobject]@{ project = $config.project; name = $(if ($Name) { $Name } else { 'dev' }) } }
    return (Show-ServiceLogs -Config $config -Definition $definition -Lines $Lines)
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
# rescans every 10 s). Never fatal: a paused or missing session only prints a warning. The
# bridge resumes only sessions of projects an extension needs; the project init on the reasoning
# side (pair.sh --init) does the rest.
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
        Write-Host '（本项目的同步未启动时：在推理端的项目目录运行 pair.sh --init。）'
        return 1
    }
    if ($Verbose) { Write-Host "已同步（会话 $session）。" }
    return 0
}

# self-update. Default: fast-forward the branch release to the newest vX.Y.Z tag, creating it
# from the tag or switching to it from main (or a detached HEAD). -Channel main, or no such
# tag yet: git pull --ff-only of the current branch (main), the behaviour before releases.
function Update-SelfCheckout {
    $repo = Split-Path -Parent $PSScriptRoot
    $dirty = @(& git -C $repo status --porcelain 2>&1)
    if ($LASTEXITCODE -ne 0) { Write-Host "git status 失败：$($dirty -join ' ')"; return 1 }
    if ($dirty.Count -gt 0) {
        Write-Host "$repo 有未提交的改动，未更新："
        $dirty | Out-Host
        return 2
    }
    $branch = "$(& git -C $repo symbolic-ref --short -q HEAD 2>$null)"
    if ($Channel -eq 'release') {
        & git -C $repo fetch --tags --quiet 2>&1 | Out-Host
        if ($LASTEXITCODE -ne 0) { return 1 }
        $tag = & git -C $repo tag --list 'v*' --sort=-v:refname 2>$null | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } | Select-Object -First 1
        if ($tag) {
            if ($branch -ne 'release') {
                if ($branch -and $branch -ne 'main') {
                    Write-Host "$repo 在分支 $branch 上（不是 main 或 release），未更新。切换到 main 后重试，或用 -Channel main。"
                    return 1
                }
                & git -C $repo show-ref --verify --quiet refs/heads/release
                if ($LASTEXITCODE -eq 0) {
                    # Check before switching: a diverged release must not become the checked-out branch.
                    & git -C $repo merge-base --is-ancestor refs/heads/release "$tag^{commit}"
                    if ($LASTEXITCODE -ne 0) {
                        Write-Host "$repo 的本地分支 release 与 $tag 已分叉（有不在标签里的提交），未更新，仍在 $(if ($branch) { $branch } else { '游离 HEAD' }) 上。查看：git -C $repo log $tag..release"
                        return 1
                    }
                    & git -C $repo switch --quiet release 2>&1 | Out-Host
                } else { & git -C $repo switch --quiet --no-track -c release $tag 2>&1 | Out-Host }
                if ($LASTEXITCODE -ne 0) { return 1 }
                Write-Host "已从 $(if ($branch) { $branch } else { '游离 HEAD' }) 切换到分支 release。"
            }
            & git -C $repo merge --ff-only --quiet "$tag^{commit}" 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) { Write-Host "分支 release 无法快进到 $tag。"; return 1 }
            $ahead = [int]"$(& git -C $repo rev-list --count "$tag^{commit}..HEAD" 2>$null)"
            if ($ahead -gt 0) {
                Write-Host "分支 release 上有 $ahead 个超出 $tag 的本地提交，当前不是发布版本 $tag。查看：git -C $repo log $tag..release"
            } else {
                Write-Host "发布版本：$tag（分支 release）"
            }
            & git -C $repo log --oneline -1 2>&1 | Out-Host
            return 0
        }
        if (-not $branch) {
            Write-Host "$repo 处于游离 HEAD，且还没有发布标签（vX.Y.Z），未更新。请用 -Channel main。"
            return 1
        }
        Write-Host "还没有发布标签（vX.Y.Z），按当前分支 $branch 快进更新。"
    } elseif ($branch -ne 'main') {
        & git -C $repo switch --quiet main 2>&1 | Out-Host
        if ($LASTEXITCODE -ne 0) { return 1 }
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
            if ($IgnoreB64) {
                $project.syncIgnores = @((ConvertFrom-Base64Url $IgnoreB64) -split "`n" | ForEach-Object { $_.Trim().Trim('/') } | Where-Object { $_ } | Sort-Object -Unique)
                Save-ConfigProjects -Config $config
            }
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
            # No session yet (the bridge creates none): say so in a line pair.sh --init reads.
            & $mutagen sync list $session *> $null
            if ($LASTEXITCODE -ne 0) {
                Write-Host 'SESSION=missing'
                Write-Host "项目 $($config.project) 还没有 Mutagen 会话 $session：运行 sync-create 创建（推理端 pair.sh --init 会自动创建）。"
                return 1
            }
            & $mutagen sync resume $session 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) {
                Write-Host "无法恢复会话 $session。"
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
    $argument = Register-BridgeRestartTask
    Write-Host "scheduled task : $($script:BridgeRestartTaskName) -> conhost.exe $argument"
    Write-Host "shortcuts      : $(New-BridgeShortcutFile)"
    $configPath = if ($ConfigPath) { $ConfigPath } else { Join-Path (Get-LocalOffloadDir) 'config.local.json' }
    if (Test-Path -LiteralPath $configPath) {
        & (Join-Path (Get-LocalOffloadDir) 'init-config.ps1') -ConfigPath $configPath | Out-Null
        Write-Host "config         : $configPath"
    }
    return 0
}

# ---------------------------------------------------------------- bridge restart
# The reasoning side's self-update restarts the bridge through these when the bridge's code
# changed (reasoning/bridge-restart.sh). The restart itself runs in the desktop session
# (bridge-restart.ps1, started through a scheduled task), never in this SSH session, which
# ends with the main tunnel.
function Invoke-BridgeRestart {
    $config = Get-RequiredConfig
    $code = Get-BridgeCodeState -Config $config
    Write-Host "BRIDGE_CODE=$code"
    if ($IfStale -and $code -ne 'stale') {
        Write-Host 'BRIDGE_RESTART=not-needed'
        return 0
    }
    $previous = Read-StateJson -Name 'bridge-restart.json'
    if ($previous -and $previous.status -in 'requested', 'running') {
        try { $age = ((Get-Date) - [datetime]::Parse([string]$previous.updatedAt)).TotalSeconds } catch { $age = [double]::MaxValue }
        if ($age -lt 180) {
            Write-Host 'BRIDGE_RESTART=busy'
            Write-Host "上一次重启还在进行（$([int]$age) 秒前更新）：bridge-restart-status 查看。"
            return 1
        }
    }
    # Task Scheduler drops a run while an instance still runs (MultipleInstances IgnoreNew).
    $task = Get-ScheduledTask -TaskName $script:BridgeRestartTaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq 'Running') {
        Write-Host 'BRIDGE_RESTART=busy'
        Write-Host "计划任务 $($script:BridgeRestartTaskName) 仍在运行：bridge-restart-status 查看。"
        return 1
    }
    # Re-registered every time: cheap, and it always points at this checkout.
    [void](Register-BridgeRestartTask)
    Write-StateJson -Name 'bridge-restart.json' -Value ([pscustomobject]@{
            status    = 'requested'
            updatedAt = (Get-Date).ToString('o')
        }) | Out-Null
    & schtasks.exe /run /tn $script:BridgeRestartTaskName *> $null
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        Remove-StateJson -Name 'bridge-restart.json'
        Write-Host 'BRIDGE_RESTART=failed'
        Write-Host (Get-SchtasksFailureText -ExitCode $exitCode -Reason "schtasks /run $($script:BridgeRestartTaskName) 失败：当前 Windows 用户需要已交互式登录。")
        return 1
    }
    Write-Host 'BRIDGE_RESTART=started'
    Write-Host "RESCUE_PORT=$(Get-RescueReversePort -Config $config)"
    return 0
}

function Show-BridgeRestartStatus {
    $state = Read-StateJson -Name 'bridge-restart.json'
    if (-not $state) {
        Write-Host 'STATUS=none'
    } else {
        Write-Host "STATUS=$($state.status)"
        foreach ($pair in @(@('ok', 'OK'), @('stopExit', 'STOP_EXIT'), @('startExit', 'START_EXIT'), @('error', 'ERROR'), @('updatedAt', 'UPDATED_AT'))) {
            $property = $state.PSObject.Properties[$pair[0]]
            if ($property) { Write-Host "$($pair[1])=$($property.Value)" }
        }
    }
    $config = try { Get-RequiredConfig } catch { $null }
    Write-Host "BRIDGE_CODE=$(Get-BridgeCodeState -Config $config)"
    Show-LogTail -Path (Join-Path (Get-StateDirectory) 'bridge-restart.log') -Lines $Lines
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

# project-lookup describes a candidate folder that is a git repository.
function Invoke-ProjectGit {
    # Invoke-ProjectGit <repo> <git args...>. No param block on purpose: git flags such as -q
    # must reach git, not be bound as PowerShell parameters.
    $repo = [string]$args[0]
    $gitArgs = @($args | Select-Object -Skip 1 | ForEach-Object { [string]$_ })
    $output = & git -C $repo @gitArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Code = $code; Text = (($output | ForEach-Object { "$_" }) -join "`n").Trim() }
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
    Write-Host "MIRROR_ROOT=$($config.mirrorRoot)"
    # PROJECT=<name> <reasoning path> <working path> <dev port> <service:port,...> <base or ->
    foreach ($project in $config.projects) {
        $ports = Get-ProjectPortTable $config $project
        $list = ($ports.Keys | ForEach-Object { "${_}:$($ports[$_])" }) -join ','
        $base = if ($project.base) { $project.base } else { '-' }
        Write-Host "PROJECT=$($project.name)`t$($project.reasoningPath)`t$($project.workingPath)`t$($ports['dev'])`t$list`t$base"
    }
    return 0
}

# True when $Path lies inside the mirror root (not the root itself).
function Test-InMirrorRoot {
    param($Config, [string]$Path)
    if (-not $Config.mirrorRoot -or -not $Path) { return $false }
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $root = (Get-FullWorkingPath $Config.mirrorRoot) + $sep
    $full = (Get-FullWorkingPath $Path) + $sep
    return $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -and $full.Length -gt $root.Length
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
        PAIRED_OUTSIDE    = if ($paired -and -not (Test-InMirrorRoot $config $paired.workingPath)) { '1' } else { '0' }
        PAIRED_BASE       = if ($paired) { $paired.base } else { '' }
        # The folders its sync leaves out, sorted, one per line, base64url ('' when none).
        PAIRED_IGNORES    = if ($paired -and @($paired.syncIgnores).Count) { ConvertTo-Base64Url ((@($paired.syncIgnores) | Sort-Object) -join "`n") } else { '' }
        WORKING_DEV_ROOT  = $config.workingDevRoot
        MIRROR_ROOT       = $config.mirrorRoot
        MIRROR            = if ($config.mirrorRoot) { [System.IO.Path]::Combine($config.mirrorRoot, $leaf) } else { '' }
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
    if ($Base -and -not (Select-ConfigProject -Config $config -Name $Base)) { Write-Host "没有基础项目 $Base，没有改动。"; return 1 }
    # Its own dev server port, so its services can run next to the other projects'.
    $devPort = Get-FreeDevPort $config
    $entry = New-ProjectEntry $Project $workingPath $reasoningPath $(if ($devPort -ne $config.globalDevServerPort) { $devPort } else { 0 }) $null
    $entry.base = $Base
    $config.projects.Add($entry)
    # Its other services' ports: the base project's are taken.
    [void](Update-ProjectPorts -Config $config -NoSave)
    if (-not $config.workingDevRoot) { $config.workingDevRoot = Split-Path -Parent $workingPath }
    if (-not $config.reasoningDevRoot) { $config.reasoningDevRoot = $reasoningPath -replace '/[^/]+$', '' }
    Save-ConfigProjects -Config $config
    Write-Host "项目已登记：$Project  $reasoningPath <-> $workingPath$(if ($Base) { "（基于 $Base）" })"
    Write-Host "DEV_SERVER_PORT=$devPort"
    $ports = Get-ProjectPortTable $config $entry
    Write-Host "PORTS=$(($ports.Keys | ForEach-Object { "${_}:$($ports[$_])" }) -join ',')"
    return 0
}

function Invoke-ProjectRemove {
    $config = Get-RequiredConfig
    $entry = if ($Project) { Select-ConfigProject -Config $config -Name $Project }
    if (-not $entry) { Write-Host "没有这个项目：$Project"; return 1 }
    if ((Stop-ProjectServices -Config $config -ProjectEntry $entry) -ne 0) {
        Write-Host "警告：项目 $($entry.name) 有服务未能停止（svc-list 查看）。"
    }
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
    if (-not $DeleteMirror) {
        Write-Host "项目已删除：$($entry.name)（两端目录都保留）"
        return 0
    }
    # Only a folder local-offload made (in the mirror root) is deleted. Links inside it
    # (junctions from pnpm, say) are removed as links: their targets stay.
    $folder = $entry.workingPath
    if (-not (Test-InMirrorRoot $config $folder)) {
        Write-Host "项目已删除：$($entry.name)；$folder 不在镜像根目录之内，保留"
        Write-Host "MIRROR_KEPT=$folder"
        return 0
    }
    if (Test-Path -LiteralPath $folder) {
        try { [System.IO.Directory]::Delete($folder, $true) }
        catch {
            Write-Host "项目已删除：$($entry.name)；无法删除 ${folder}：$($_.Exception.Message)"
            Write-Host "MIRROR_KEPT=$folder"
            return 1
        }
    }
    Write-Host "项目已删除：$($entry.name)，镜像目录 $folder 已删除"
    Write-Host "MIRROR_DELETED=$folder"
    return 0
}

# Moves a project's working-side folder into the mirror root (<mirrorRoot>\<name>). Its
# Mutagen session is named after the folder, so it is ended here; the reasoning side creates
# the new one (pair.sh --relocate). Nothing is deleted: one rename, or nothing moves.
function Invoke-ProjectRelocate {
    $config = Get-RequiredConfig
    $entry = if ($Project) { Select-ConfigProject -Config $config -Name $Project }
    if (-not $entry) { Write-Host "没有这个项目：$Project"; return 1 }
    $from = Get-FullWorkingPath $entry.workingPath
    if (Test-InMirrorRoot $config $from) {
        Write-Host "RELOCATED=already"
        Write-Host "RELOCATED_TO=$from"
        return 0
    }
    if (-not $config.mirrorRoot) { Write-Host 'REFUSED=没有镜像根目录：在 config.local.json 里设置 mirrorRoot 或 workingDevRoot'; return 2 }
    $root = Get-FullWorkingPath $config.mirrorRoot
    $to = Join-Path $root $entry.name
    if (-not (Test-Path -LiteralPath $from -PathType Container)) { Write-Host "REFUSED=项目目录不存在：$from"; return 2 }
    if (Test-PathOverlap $from $root) { Write-Host "REFUSED=$from 与镜像根目录 $root 重叠"; return 2 }
    if ([System.IO.Path]::GetPathRoot($from) -ine [System.IO.Path]::GetPathRoot($root)) {
        Write-Host "REFUSED=$from 和镜像根目录 $root 不在同一个卷上，不能一次移动"
        return 2
    }
    if (Test-Path -LiteralPath $to) {
        if ((Test-Path -LiteralPath $to -PathType Leaf) -or (Get-ChildItem -LiteralPath $to -Force | Select-Object -First 1)) {
            Write-Host "REFUSED=$to 已存在且不为空"
            return 2
        }
        Remove-Item -LiteralPath $to -Force  # an empty folder
    }
    if ((Stop-ProjectServices -Config $config -ProjectEntry $entry) -ne 0) {
        Write-Host "ERROR=项目 $($entry.name) 有服务未能停止（svc-list 查看）；没有移动任何内容"
        return 1
    }
    $mutagen = Get-MutagenExecutable
    if ($mutagen) {
        $session = Get-MutagenSessionName -WorkingProjectPath $entry.workingPath
        & $mutagen sync list $session *> $null
        if ($LASTEXITCODE -eq 0) {
            & $mutagen sync terminate $session 2>&1 | Out-Host
            if ($LASTEXITCODE -ne 0) { Write-Host "ERROR=无法结束会话 $session；没有移动任何内容"; return 1 }
        }
    }
    try {
        New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
        Move-PathAtomic $from $to
    } catch {
        Write-Host "ERROR=$($_.Exception.Message); close programs using $from (an editor, a dev server) and retry. The folder did not move; its sync session is ended: pair.sh --init restarts it"
        return 1
    }
    $entry.workingPath = $to
    Save-ConfigProjects -Config $config
    Write-Host "[local-offload] 项目 $($entry.name) 已从 $from 移到 $to"
    Write-Host "RELOCATED_FROM=$from"
    Write-Host "RELOCATED_TO=$to"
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

# Stops every service that runs in $Path or below.
function Stop-DevServerIn {
    param([string]$Path)
    Stop-ServicesIn -Config (Get-RequiredConfig) -Path $Path
}

function Invoke-ProjectPrepare {
    $config = Get-RequiredConfig
    $path = Get-FullWorkingPath (Get-ArgumentPath $WorkingPathB64 '-WorkingPathB64')
    $reasoningPath = (Get-ArgumentPath $ReasoningPathB64 '-ReasoningPathB64').TrimEnd('/')
    $refused = ''
    if (Test-Path -LiteralPath $path -PathType Leaf) { $refused = "$path 是一个文件，不是目录" }
    # Never empty %USERPROFILE%, workingDevRoot, the skill checkout, %USERPROFILE%\.local-offload,
    # or a folder that contains one of them.
    $guarded = @($env:USERPROFILE, $config.workingDevRoot, (Split-Path -Parent $PSScriptRoot),
        (Join-Path $env:USERPROFILE '.local-offload')) | Where-Object { $_ }
    foreach ($keep in $guarded) {
        if ($refused) { break }
        $full = Get-FullWorkingPath $keep
        if (($full + '\').StartsWith($path + '\', [StringComparison]::OrdinalIgnoreCase)) {
            $refused = "$path 是（或包含）$full，不是项目目录"
        }
    }
    foreach ($other in $config.projects) {
        if ($refused) { break }
        if (Test-PathOverlap $path $other.workingPath) {
            $refused = "$path 与已配对项目 $($other.name) 的工作端目录 $($other.workingPath) 重叠"
        }
    }
    $pairedHere = Select-ConfigProject -Config $config -ReasoningPath $reasoningPath
    # A workspace nested in its base project (a git worktree inside the repository) is a project
    # of its own; the base's sync leaves its folder out (syncIgnores, set by pair.sh).
    if ($pairedHere -and $Base -and $pairedHere.name -eq $Base -and $pairedHere.reasoningPath -ne $reasoningPath) { $pairedHere = $null }
    if (-not $refused -and $pairedHere) {
        $refused = "推理端目录 $reasoningPath 已属于项目 $($pairedHere.name)（工作端目录 $($pairedHere.workingPath)）"
    }
    if (-not $refused -and -not (Test-InMirrorRoot $config $path)) {
        $refused = if ($config.mirrorRoot) { "$path 不在镜像根目录 $($config.mirrorRoot) 之内" }
        else { '没有镜像根目录：在 config.local.json 里设置 mirrorRoot 或 workingDevRoot' }
    }
    $source = ''
    if (-not $refused -and $CopyFromB64) {
        $source = Get-FullWorkingPath (Get-ArgumentPath $CopyFromB64 '-CopyFromB64')
        if (-not (Test-Path -LiteralPath $source -PathType Container)) { $refused = "要复制的目录 $source 不存在" }
        elseif (Test-PathOverlap $path $source) { $refused = "$path 与要复制的目录 $source 重叠" }
        elseif ((Test-Path -LiteralPath $path -PathType Container) -and (Get-ChildItem -LiteralPath $path -Force | Select-Object -First 1)) {
            $refused = "$path 不为空；复制方式只用新的或空的目录（不移动任何东西）"
        }
    }
    if ($refused) { Write-Host "REFUSED=$refused"; return 2 }

    $toCopy = @()
    if ($source) {
        # Measure before anything is created, so a copy over the limit leaves no trace.
        $toCopy = @(Get-UnsyncedFolders $source)
        $copyBytes = [long]0
        foreach ($folder in $toCopy) { $copyBytes += Get-FolderBytes $folder.FullName }
        Write-Host "COPY_BYTES=$copyBytes"
        if ($CopyLimitBytes -gt 0 -and $copyBytes -gt $CopyLimitBytes) {
            $names = ($toCopy | ForEach-Object { $_.FullName.Substring($source.Length).TrimStart('\') }) -join ';'
            Write-Host "COPY_TOO_LARGE=$names"
            return 3
        }
    }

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
    if ($source) { Copy-UnsyncedFolders -Source $source -Destination $path -Folders $toCopy }
    Write-Host "PREPARED=$path"
    Write-Host "MOVED_TO=$movedTo"
    return 0
}

# Every node_modules and dist folder of an existing checkout, at any depth: the folders Mutagen
# never syncs. .git and links (junctions, symlinks) are not searched.
function Get-UnsyncedFolders {
    param([string]$Source)
    $pending = New-Object System.Collections.Generic.Queue[string]
    $pending.Enqueue($Source)
    while ($pending.Count) {
        $folder = $pending.Dequeue()
        foreach ($child in @(Get-ChildItem -LiteralPath $folder -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($child.Name -ieq '.git') { continue }
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($child.Name -ieq 'node_modules' -or $child.Name -ieq 'dist') { $child; continue }
            $pending.Enqueue($child.FullName)
        }
    }
}

# Total size in bytes of the files under a folder, as robocopy /SJ /SL copies them: links
# (pnpm, workspaces) are not followed, so their targets are not counted.
function Get-FolderBytes {
    param([string]$Path)
    $bytes = [long]0
    $pending = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    $pending.Push([System.IO.DirectoryInfo]::new($Path))
    while ($pending.Count) {
        $dir = $pending.Pop()
        try { $entries = @($dir.EnumerateFileSystemInfos()) } catch { continue }
        foreach ($entry in $entries) {
            if ($entry -is [System.IO.DirectoryInfo]) {
                if (-not ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $pending.Push($entry) }
            } elseif (-not ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $bytes += $entry.Length
            }
        }
    }
    return $bytes
}

# Copies the given node_modules and dist folders (Get-UnsyncedFolders) of an existing checkout
# to the same place in a new folder, so the copy builds without a fresh install. Links are
# copied as links, so they point where the originals point. Never fails the pairing: a copy
# that stopped short prints COPY_WARNING= and the reasoning side suggests an install.
function Copy-UnsyncedFolders {
    param([string]$Source, [string]$Destination, [object[]]$Folders)
    $copied = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    foreach ($child in $Folders) {
        $relative = $child.FullName.Substring($Source.Length).TrimStart('\')
        $target = Join-Path $Destination $relative
        Write-Host "[local-offload] 复制 $relative ..."
        & robocopy.exe $child.FullName $target /E /SJ /SL /COPY:DAT /DCOPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { $warnings.Add("$relative (robocopy $LASTEXITCODE)"); continue }
        $copied.Add($relative)
        $stuck = Update-CopiedLinks -Root $target -Source $Source -Destination $Destination
        if ($stuck) { $warnings.Add("$relative ($stuck links still point into $Source)") }
    }
    $global:LASTEXITCODE = 0
    Write-Host "COPIED_FROM=$Source"
    Write-Host "COPIED=$($copied -join ';')"
    Write-Host "COPY_WARNING=$($warnings -join ';')"
}

# robocopy /SJ /SL copies links as they are. pnpm's junctions hold absolute targets inside the
# checkout (node_modules\pkg -> node_modules\.pnpm\...), so the copies would still load packages
# from the original. Points every link under Root whose absolute target lies inside Source at
# the same place inside Destination. Links to elsewhere and relative links stay as they are.
# Returns how many links could not be changed.
function Update-CopiedLinks {
    param([string]$Root, [string]$Source, [string]$Destination)
    $prefix = $Source.TrimEnd('\') + '\'
    $stuck = 0
    $pending = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    $pending.Push([System.IO.DirectoryInfo]::new($Root))
    while ($pending.Count) {
        $dir = $pending.Pop()
        try { $entries = @($dir.EnumerateFileSystemInfos()) } catch { continue }
        foreach ($entry in $entries) {
            if (-not ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                if ($entry -is [System.IO.DirectoryInfo]) { $pending.Push($entry) }
                continue
            }
            $linkTarget = [string]$entry.LinkTarget
            if ($linkTarget.StartsWith('\\?\')) { $linkTarget = $linkTarget.Substring(4) }
            if (-not [IO.Path]::IsPathFullyQualified($linkTarget) -or
                -not ($linkTarget + '\').StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $rest = if ($linkTarget.Length -gt $prefix.Length) { $linkTarget.Substring($prefix.Length) } else { '' }
            $newTarget = if ($rest) { Join-Path $Destination $rest } else { $Destination }
            $isJunction = $entry -is [System.IO.DirectoryInfo] -and $entry.LinkType -eq 'Junction'
            try {
                if ($entry -is [System.IO.DirectoryInfo]) { [IO.Directory]::Delete($entry.FullName, $false) }
                else { [IO.File]::Delete($entry.FullName) }
                if ($isJunction) { New-Item -ItemType Junction -Path $entry.FullName -Target $newTarget -ErrorAction Stop | Out-Null }
                elseif ($entry -is [System.IO.DirectoryInfo]) { [IO.Directory]::CreateSymbolicLink($entry.FullName, $newTarget) | Out-Null }
                else { [IO.File]::CreateSymbolicLink($entry.FullName, $newTarget) | Out-Null }
            } catch {
                $stuck++
                # Put the original link back when the new one could not be made.
                if (-not (Test-Path -LiteralPath $entry.FullName)) {
                    try {
                        if ($isJunction) { New-Item -ItemType Junction -Path $entry.FullName -Target $linkTarget -ErrorAction Stop | Out-Null }
                        elseif ($entry -is [System.IO.DirectoryInfo]) { [IO.Directory]::CreateSymbolicLink($entry.FullName, $linkTarget) | Out-Null }
                        else { [IO.File]::CreateSymbolicLink($entry.FullName, $linkTarget) | Out-Null }
                    } catch { Write-Verbose "cannot restore link $($entry.FullName)" }
                }
            }
        }
    }
    return $stuck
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

# Resumes the paused sync of the projects these extensions need. Problems are warnings only.
function Resume-ProjectsOfExtensions {
    param($Config, [object[]]$Extensions)
    $needing = @($Extensions | Where-Object { $_.enabled -and -not $_.error -and $_.syncProjects.Count })
    if (-not $needing.Count) { return }
    $mutagen = Get-MutagenExecutable
    foreach ($ext in $needing) {
        foreach ($problem in (Resume-ExtensionSync -Config $Config -Extension $ext -Mutagen $mutagen).Problems) {
            Write-Host "警告：扩展 $($ext.name)：$problem"
        }
    }
}

function Invoke-ExtReload {
    $config = Get-RequiredConfig
    $code = Start-ExtensionTunnel -Config $config -Force
    Resume-ProjectsOfExtensions -Config $config -Extensions (Get-Extensions -Config $config)
    return $code
}

function Invoke-ExtStart {
    $config = Get-RequiredConfig
    $ext = Get-NamedExtension $config
    if (-not $ext) { return 1 }
    $tunnelCode = Start-ExtensionTunnel -Config $config
    Resume-ProjectsOfExtensions -Config $config -Extensions @($ext)
    if ($tunnelCode -ne 0) { return 1 }
    if ($ext.healthPort -and (Test-TcpPort -Port $ext.healthPort)) {
        Write-Host "$($ext.name) 已在运行（工作端端口 $($ext.healthPort) 在监听）。"
        return 0
    }
    # Nothing to start: it only keeps projects in sync.
    if (-not $ext.start -and -not $ext.healthPort -and $ext.syncProjects.Count) { return 0 }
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
    if ($process) {
        if (-not (Stop-ProcessTree -ProcessId $process.Id)) {
            Write-StopFailure -What $ext.name -ProcessIds @($process.Id)
            return 1
        }
        Write-Host "已停止 $($ext.name)（PID $($process.Id)）。"
    } elseif (-not $ext.stop) { Write-Host "没有由 ext-start 启动的 $($ext.name) 进程。" }
    if ($state) { Remove-StateJson -Name $stateName }
    return $code
}

# PROTOCOL= is the integer in the PROTOCOL file at the repository root (bumped when what the
# reasoning side relies on in this script changes). REV= describes the checkout for display:
# the release tag (v1.0.0), commits past it (v1.0.0-2-gabc1234), or the short commit before
# the first release.
function Show-ProtocolVersion {
    $repo = Split-Path -Parent $PSScriptRoot
    $file = Join-Path $repo 'PROTOCOL'
    $protocol = if (Test-Path -LiteralPath $file) { (Get-Content -LiteralPath $file -Raw).Trim() } else { '0' }
    $rev = (& git -C $repo describe --tags --always --match 'v[0-9]*' 2>$null)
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
        Write-Host '内置任务：chrome-start, chrome-restart, chrome-status, chrome-gpu, svc-start, svc-stop, svc-logs, svc-list, dev-start, dev-stop, dev-logs, sync-status, sync-resume, sync-flush, sync-create, sync-pause, host-repair, self-update, bridge-restart, bridge-restart-status, __version__, projects, project-lookup, project-add, project-remove, project-prepare, project-relocate, project-detach-git, ext-list, ext-reload, ext-start, ext-stop'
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
    # Every task, --cmd and self-update reach the internet through the proxy when one is
    # configured (working/proxy.ps1). An invalid proxy file stops the call here.
    Set-ProxyEnvironment
    if ($WatchCaller -or $TimeoutSec -gt 0) {
        $callerInput = if ($WatchCaller) { Disconnect-StandardInput } else { [IntPtr]::Zero }
        if ($callerInput -ne [IntPtr]::Zero -or $TimeoutSec -gt 0) {
            $what = if ($PSCmdlet.ParameterSetName -eq 'Base64') { '临时命令' } else { "任务 $Task" }
            $script:CallerWatchdog = Start-CallerWatchdog -Handle $callerInput -TimeoutSec $TimeoutSec -What $what
        }
    }
    # self-update needs no config either: it must work while the config is broken.
    if ($PSCmdlet.ParameterSetName -eq 'Task' -and $Task -eq 'self-update') { exit (Update-SelfCheckout) }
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
        { $_ -in 'host-repair', 'chrome-task-repair' } { exit (Invoke-HostRepair) }
        'projects' { exit (Show-Projects) }
        'project-lookup' { exit (Invoke-ProjectLookup) }
        'project-add' { exit (Invoke-ProjectAdd) }
        'project-remove' { exit (Invoke-ProjectRemove) }
        'project-prepare' { exit (Invoke-ProjectPrepare) }
        'project-relocate' { exit (Invoke-ProjectRelocate) }
        'project-detach-git' { exit (Invoke-ProjectDetachGit) }
        'ext-list' { exit (Show-Extensions) }
        'ext-reload' { exit (Invoke-ExtReload) }
        'ext-start' { exit (Invoke-ExtStart) }
        'ext-stop' { exit (Invoke-ExtStop) }
        'bridge-restart' { exit (Invoke-BridgeRestart) }
        'bridge-restart-status' { exit (Show-BridgeRestartStatus) }
        'svc-list' {
            # The caller's project only; -All, or a caller in no project: every project's.
            $only = if (-not $All -and ($Project -or $ReasoningPathB64) -and (Select-TaskProject -Config $config -Quiet)) { Select-ConfigProject -Config $config -Name $config.project }
            exit (Show-ServiceList -Config $config -Only $only)
        }
        '__list__' {
            [void](Select-TaskProject -Config $config -Quiet)
            exit (Invoke-NamedTask -Name $name -Config $config)
        }
    }

    # svc-start -Port (the browser opened that port): the caller's project if it has such a
    # service, else any project's.
    if ($name -eq 'svc-start' -and $Port -and -not $Service) {
        if ($Project -and -not (Select-TaskProject -Config $config)) { exit 4 }
        exit (Invoke-SvcStartByPort -InProject (Select-TaskProject -Config $config -Quiet))
    }

    # Everything else runs in a project.
    if (-not (Select-TaskProject -Config $config)) { exit 4 }
    switch ($name) {
        'svc-start' { exit (Invoke-SvcStart -Name $Service) }
        'svc-stop' { exit (Invoke-SvcStop -Name $(if ($Service) { $Service } else { 'dev' })) }
        'svc-logs' { exit (Invoke-SvcLogs -Name $Service) }
        'dev-start' { exit (Invoke-SvcStart -Name 'dev') }
        'dev-stop' { exit (Invoke-SvcStop -Name 'dev') }
        'dev-logs' { exit (Invoke-SvcLogs -Name 'dev') }
        'sync-status' { exit (Invoke-SyncTask -Action status) }
        'sync-resume' { exit (Invoke-SyncTask -Action resume) }
        'sync-pause' { exit (Invoke-SyncTask -Action pause) }
        'sync-create' { exit (Invoke-SyncTask -Action create) }
        'sync-flush' { exit (Invoke-SyncFlush -Config $config -Verbose) }
        default { exit (Invoke-NamedTask -Name $Task -Config $config) }
    }
} catch {
    Write-Host "错误：$($_.Exception.Message)"
    exit 1
}
