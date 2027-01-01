# run-task.ps1：任务、参数与退出码

`working/run-task.ps1` 的完整契约，供维护和排查桥接的人阅读。agent 读取精简版 [references/quoting-and-tasks.md](../references/quoting-and-tasks.md)。

`working/run-task.ps1`（PowerShell 7，在工作端）是推理端调用的唯一入口。`reasoning/work-task.sh` 构造调用：

```text
ssh working-side "<WORK_PWSH>" -NoProfile -NonInteractive -File "<WORK_RUN_TASK>" <args>
```

`WORK_PWSH` 和 `WORK_RUN_TASK` 来自 `~/.config/local-offload/reasoning.env`（由 `reasoning/setup-ssh-alias.sh` 写入）。Windows OpenSSH 的默认 shell 是 `cmd.exe`，因此只有这一层引号：两个带引号的路径加若干普通参数。

## 参数

| 参数 | 含义 |
| --- | --- |
| `-Task <name>` | 内置任务，或 `working/config.local.json` 中 `tasks` 的键 |
| `-CommandBase64 <b64>` | Base64 编码的 UTF-8 PowerShell 代码；与 `-Task` 互斥 |
| `-Lines <1-5000>` | 显示的日志行数（`svc-logs`，以及 `svc-start` 失败时的输出）。默认 50 |
| `-WaitSec <1-120>` | `svc-start` 等待端口的时长（默认取服务的 `waitSec`，否则 20）；`chrome-start` 等待 `max(30, WaitSec)`。默认 20 |
| `-Service <name>` | `svc-start`、`svc-stop`、`svc-logs`。默认 `dev` |
| `-Port <n>` | 不带 `-Service` 的 `svc-start`：按端口选择服务 |
| `-All` | `svc-stop`：项目的所有服务 |
| `-ConfigPath <path>` | 另一个配置文件（很少需要） |
| `-Project <name>` | 在指定的已配对项目中运行项目任务（`work-task.sh --project <name>`） |
| `-ReasoningPathB64 <b64url>` | 调用方所在的推理端目录，用于选择项目。由 `work-task.sh` 传入 |
| `-NoFlush`、`-Isolated` | 配置任务和 `-CommandBase64` 运行前不刷新 Mutagen；命令在独立的 pwsh 进程中运行 |
| `-WorkingPathB64` | `project-*` 任务（配对，由 `reasoning/pair.sh` 驱动） |
| `-SyncMode two-way-resolved\|two-way-safe` | `sync-create`。默认 `two-way-resolved` |
| `-Extension <name>` | `ext-start`、`ext-stop` |
| `-Channel release\|main` | `self-update`：最新的发布标签，或 `main` 的最新提交（测试用）。默认 `release` |
| `-IfStale` | `bridge-restart`：仅当运行中的桥接代码比工作副本旧时才重启 |

路径以不带填充的 base64url 传递（`reasoning/common.sh` 中的 `b64url`），因为 `cmd.exe` 原样传递 `[-A-Za-z0-9_]`。`work-task.sh <task> [args…]` 只转发由 `[-A-Za-z0-9_.:/]` 组成的额外参数，因此 `-Lines 200`、`-WaitSec 60` 可用；其他内容须经 `--cmd` 传递。

## 任务在哪个项目中运行

项目任务包括配置任务、`-CommandBase64`、`svc-*`（`svc-list` 除外）、`dev-*` 和 `sync-*`。运行位置依次为：`-Project <name>` 指定的项目；`reasoningPath` 包含 `-ReasoningPathB64` 的已配对项目（最长匹配）；两者都未传入时（旧版调用方），`projects` 中的第一个项目。`work-task.sh` 在指定 `--project <name>` 或 `$LOCAL_OFFLOAD_PROJECT` 时传入 `-Project`，否则传入当前目录的 git 顶层目录（不是 git 仓库时传入当前目录；`$LOCAL_OFFLOAD_PROJECT_DIR` 可覆盖）。

目录不属于任何已配对项目时，项目任务输出 `UNPAIRED=<目录>` 和提示，退出码为 **4**；在该目录运行 `reasoning/pair.sh`。`-CommandBase64` 输出同样的 `UNPAIRED=` 行后仍会运行，位置为用户主目录。其他任务（`chrome-*`、`self-update`、`bridge-restart*`、`__version__`、`host-repair`、`projects`、`project-*`、`ext-*`、`svc-list`）不需要项目。调用方项目在该端口上没有服务时，`svc-start -Port <n>` 在所有项目的服务中查找。`LOCAL_OFFLOAD_PROJECT` 和 `--project <name>` 同样作用于 `project-*` 任务：参数中没有 `-Project` 时，`work-task.sh` 把名称作为 `-Project` 传入。

## 内置任务

| 任务 | 作用 | 退出码 |
| --- | --- | --- |
| `chrome-start` | CDP 在 `cdpPort` 上响应时，输出其版本后返回。否则运行计划任务 `LocalOffload-ChromeCDP`（在交互式桌面会话中运行，从而使用 GPU）并等待 CDP。 | 0 就绪 / 1 计划任务不存在、`schtasks` 失败或超时（输出 `chrome-cdp.log` 末尾） |
| `chrome-restart` | 只停止使用调试 `chromeProfileDir` 的 Chrome 进程，然后执行 `chrome-start`。用户日常使用的 Chrome 不受影响。 | 同 `chrome-start`；停止失败时为 1 |
| `chrome-status` | 输出配置目录、可执行文件、PID，以及 `CDP : healthy` 或 `CDP : not available …`。 | 始终为 0：须解析文本 |
| `chrome-gpu` | 经 CDP 打开一个后台 `about:blank` 标签页，读取 `WEBGL_debug_renderer_info` 后关闭。输出 `WebGL`、`Vendor`、`Renderer`，以及 `GPU : hardware` 或 `GPU : software …`。 | 0 硬件 / 2 SwiftShader 或无 WebGL / 1 CDP 不可达 |
| `svc-start` | 启动项目的 `-Service <name>`（默认 `dev`）。已在运行则直接返回。先停止本项目在同一端口上的其他服务；端口被另一个项目的服务占用时，输出 `PORT_BUSY=<port>⇥<project/service>`，不启动也不停止它。其他程序占用的端口不受影响。运行中的服务数达到 `maxServices` 时输出 `SERVICES_FULL=<max>` 和 `RUNNING=<project/service,…>`。否则经 WMI 启动命令（SSH 会话结束后继续运行），日志写入 `working/logs/<project>/<service>.log`，并最多等待 `-WaitSec` 秒直到端口监听（没有端口的服务：1 秒后进程仍在运行即可）。用 `-Port <n>` 代替 `-Service` 时，选择调用方项目中使用该端口的服务（有多个时依次取运行中的、`dev`、按名称排序的第一个）；调用方项目没有时，取所有项目中唯一的那个，有多个时取运行中的；都没有时输出 `NO_SERVICE=<port>`。 | 0 已监听、已在运行、仍在编译（进程存活）或端口被其他程序占用 / 1 进程退出（输出日志末尾）、服务未知或 `PORT_BUSY` / 3 `SERVICES_FULL` / 5 `NO_SERVICE` |
| `svc-stop` | `-Service <name>`（默认 `dev`）：停止跟踪的进程树，再停止该端口上命令行含项目路径或 `vite` 的其他进程（端口属于另一个服务时除外）。`-All`：项目的所有服务。 | 0 已停止或无需停止 / 1 端口被未知进程占用，或仍在监听 |
| `svc-logs` | `-Service <name>`（默认 `dev`）：其日志的最后 `-Lines` 行。 | 0 |
| `svc-list` | 调用方项目的服务；`-All`，或调用方不在任何项目中时，所有项目的服务。每个已定义的服务和其他运行中的服务各输出一行 `SERVICE=<project>/<service>⇥<端口或 ->⇥running\|stopped\|invalid: …⇥<PID 或 ->`，然后输出 `MAX_SERVICES=`（0 表示不限制）、`RUNNING=<数量>`（所有项目），以及多个已定义服务共用的每个端口的 `PORT_CONFLICT=<port>⇥<project/service,…>`。 | 0 |
| `dev-start`、`dev-stop`、`dev-logs` | `dev` 服务的 `svc-start`、`svc-stop`、`svc-logs`。 | 同对应任务 |
| `sync-status` | 本项目会话的 `mutagen sync list`；有冲突时同时列出冲突路径（`(alpha)` = 工作端，`(beta)` = 推理端）。 | 0 watching / 2 冲突 / 1 暂停、出错或没有会话 |
| `sync-resume` | 对该会话执行 `mutagen sync resume` 和 `flush`，然后同 `sync-status`。没有会话时输出 `SESSION=missing`（之后由 `pair.sh --init` 创建）。 | 同 `sync-status`；`SESSION=missing` 时为 1 |
| `sync-create` | 以 `-SyncMode` 创建项目的会话（替换已有会话）。`-IgnoreB64`：会话不同步的子目录（相对路径，每行一个，base64url），保存为项目的 `syncIgnores`；不传时沿用已保存的列表。等待进入 watching 并刷新，然后同 `sync-status`。可经 SSH 运行：连接由 `start-bridge` 在桌面会话中启动的 Mutagen 守护进程建立。 | 同 `sync-status` |
| `sync-pause` | 对该会话执行 `mutagen sync pause`。 | 0 / 1 |
| `sync-flush` | 对该会话执行 `mutagen sync flush`（超时 20 秒）：推理端的改动立即到达工作端，不必等 Mutagen 下一次 10 秒扫描。 | 0 已同步 / 1 暂停、会话不存在或超时 |
| `host-repair` | 为本工作副本重新注册 `LocalOffload-ChromeCDP`（经 `conhost --headless` 启动，不闪控制台、不抢焦点）；重建桌面快捷方式（启动和停止）；改写 working/reasoning 改名之前的配置键。旧名 `chrome-task-repair`。经 SSH 运行时不需要管理员权限。 | 0 / 1 注册失败 |
| `self-update` | 把包含 `run-task.ps1` 的工作端工作副本更新到最新发布：获取标签，把 `release` 分支快进到最新的 `vX.Y.Z` 标签（必要时创建该分支，或从 `main` 切换过去）。第一个标签出现之前，以及使用 `-Channel main`（测试用）时，对 `main` 执行 `git pull --ff-only`。不需要配置。`reasoning/self-update.sh` 对推理端的安装执行相同操作。 | 0 已更新或已是最新 / 2 有未提交的改动（列出改动，不做修改）/ 1 git 失败、工作副本在其他分支、本地 `release` 与标签分叉（停留在原分支），或第一个标签之前处于分离 HEAD |
| `bridge-restart` | 重启桥接（主隧道、看门狗、扩展隧道），使其运行工作副本中的代码；项目同步和调试 Chrome 继续运行。重新注册并运行计划任务 `LocalOffload-BridgeRestart`：`bridge-restart.ps1` 在桌面会话中运行，等待 3 秒，打开救援隧道（`rescueReversePort`，默认 `sshReversePort` + 100，只转发 SSH；10 分钟后自动关闭），然后执行 `stop-bridge.ps1 -KeepSync` 和 `start-bridge.ps1 -Headless`（失败重试一次）。立即返回 `BRIDGE_CODE=current\|stale\|down`、`BRIDGE_RESTART=started` 和 `RESCUE_PORT=`；使用 `-IfStale` 且桥接代码不旧时返回 `BRIDGE_RESTART=not-needed`。由 `reasoning/bridge-restart.sh` 驱动并等待。 | 0 已启动或无需重启 / 1 `BRIDGE_RESTART=busy`（已有重启在进行）或 `failed`（`schtasks` 失败：没有交互式登录） |
| `bridge-restart-status` | 最近一次重启：`STATUS=requested\|running\|rescue-failed\|done`、`OK=True\|False`、`STOP_EXIT=`、`START_EXIT=`、`ERROR=`、`BRIDGE_CODE=`，然后是 `working\.state\bridge-restart.log` 的最后 `-Lines` 行。主隧道断开期间经救援隧道查询：`LOCAL_OFFLOAD_SSH_PORT=<port> $WORK bridge-restart-status`。 | 0 |
| `__version__` | 输出 `PROTOCOL=<n>`（`PROTOCOL` 文件）和 `REV=<git describe：v1.0.0、v1.0.0-2-gabc1234，第一次发布前为短 SHA；或 unknown>`。不需要项目和配置。由 `probe.sh` 调用。 | 0 |
| `projects` | 输出 `WORKING_DEV_ROOT=`、`REASONING_DEV_ROOT=`、`MIRROR_ROOT=`，以及每个项目一行 `PROJECT=<name>⇥<推理端路径>⇥<工作端路径>⇥<dev 端口>⇥<服务>:<端口>,…⇥<基础项目或 ->`。 | 0 |
| `project-lookup` | `-ReasoningPathB64 [-WorkingPathB64]`：`PAIRED=`（包含该目录的项目）、候选的工作端目录（`-WorkingPathB64`，否则 `workingDevRoot\<目录名>`）及其内容：`EXISTS`、`EMPTY`、`IS_GIT`、`ORIGIN`、`HEAD`、`BRANCH`、`DIRTY`、`USED_BY`、`NAME_TAKEN`；`PAIRED_HAS_GIT=1\|0` 表示已配对项目的工作端目录是否含 `.git`；`PAIRED_OUTSIDE=1\|0` 表示它是否在镜像根目录之外；`PAIRED_BASE=` 基础项目；`PAIRED_IGNORES=` 其同步不包含的子目录（排序，每行一个，base64url）；`MIRROR_ROOT=` 镜像根目录，`MIRROR=<镜像根目录>\<目录名>`。 | 0 |
| `project-prepare` | `-WorkingPathB64 -ReasoningPathB64`：使目标成为空目录；目标须位于镜像根目录之内。目录不存在时创建；非空目录整体移到 `<path>.local-offload-bak-<yyyyMMdd-HHmmss>`（先停止在其中运行的服务）。带 `-CopyFromB64 <检出>`（`pair.sh --copy`）时不移动任何内容：目标须不存在或为空，并复制检出中的 `node_modules` 和 `dist`（`COPIED=`、`COPY_WARNING=`；检出不变）。先输出其大小（`COPY_BYTES=`）；带 `-CopyLimitBytes <n>` 且超过时，输出 `COPY_TOO_LARGE=<目录>`，退出码 3，不创建任何内容。输出 `PREPARED=<path>`、`MOVED_TO=<备份路径或空>`；拒绝时输出 `REFUSED=<原因>`，失败时输出 `ERROR=<信息>`。 带 `-Base <项目>` 时，推理端目录可以位于该基础项目的目录之内（嵌套的 worktree）。 | 0 / 2 拒绝（目标是文件、不在镜像根目录之内、与已配对项目的目录重叠、推理端目录已配对；带 `-CopyFromB64` 时：目标非空、检出不存在或两者重叠）/ 3 复制量超过 `-CopyLimitBytes` / 1 错误（不会只移动一半） |
| `project-detach-git` | `-Project <name>`（`work-task.sh --project <name> project-detach-git`）：把 `<workingPath>\.git` 移到 `%USERPROFILE%\.local-offload\git-backups\<name>-<yyyyMMdd-HHmmss>\.git`。输出 `MOVED_TO=<path>`（没有 `.git` 时为空）。 | 0 / 4 项目未知 / 1 错误 |
| `project-relocate` | `-Project <name>`（`pair.sh --relocate`）：把镜像根目录之外的项目目录移到 `<mirrorRoot>\<name>`：停止其服务，结束其 Mutagen 会话，在同一个卷上一次改名，改写 `workingPath`。输出 `RELOCATED_FROM=`、`RELOCATED_TO=`；已在镜像根目录之内时输出 `RELOCATED=already`。同步会话由推理端重建。 | 0 / 2 拒绝（`REFUSED=`：目标已有内容、跨卷、目录不存在）/ 1 错误（`ERROR=`，没有移动任何内容）或项目未知 |
| `project-add` | `-Project <name> -WorkingPathB64 -ReasoningPathB64`：把这对目录加入 `config.local.json` 的 `projects`，并分配一个其他项目和服务都未使用、也没有程序监听的 `devServerPort`（从顶层端口往上找；输出 `DEV_SERVER_PORT=`），其他服务的端口同样另配（输出 `PORTS=<服务>:<端口>,…`）。`-Base <项目>`：该项目是基础项目的工作空间（git worktree），沿用其 `tasks` 和 `services`。 | 0 已添加或已存在 / 1 与其他项目冲突，或基础项目不存在 |
| `project-remove` | `-Project <name>`：停止其服务，结束其 Mutagen 会话并从配置中删除；两端目录保留。`-DeleteMirror`：工作端目录在镜像根目录之内时一并删除（`MIRROR_DELETED=`；目录中的链接只删除链接本身），否则保留（`MIRROR_KEPT=`）。 | 0 / 1 |
| `ext-list` | `EXTENSIONS_PATH=`、`EXT_TUNNEL=running pid …: <转发>` 或 `stopped`，以及每个扩展一行 `EXT=<name>⇥<状态>⇥forwards: …⇥start\|no start⇥<说明>`（状态：`enabled, up` / `enabled, down` / `disabled` / `invalid: <原因>`）。见 [extending.md](extending.md)。 | 0 |
| `ext-reload` | 按所有已启用且有效的扩展的转发配置重启扩展隧道（第二条 SSH 隧道，经 WMI 启动，调用结束后继续运行）；主隧道不受影响。从推理端确认每个端口可连接，并恢复各扩展的 `syncProjects` 的同步（失败只给出警告）。 | 0 / 1 失败：扩展隧道未能启动（输出 `working/ext-tunnel.log`），或有端口无法连接（扩展隧道继续运行） |
| `ext-start` | `-Extension <name>`：确保扩展隧道在运行且端口可连接，并恢复该扩展的 `syncProjects` 的同步（失败只给出警告）；工具的健康检查端口未监听时，在后台（无窗口）运行其 `start` 命令并等待 `waitSec`。 | 0 已运行，或扩展只需要同步 / 2 未运行且没有 `start`（由用户启动）/ 1 失败 |
| `ext-stop` | `-Extension <name>`：运行其 `stop` 命令，没有时停止 `ext-start` 启动的进程。 | 0 / stop 命令的退出码 |

## 配置任务

其他名称在工作端 `working/config.local.json` 的 `tasks` 中查找（顶层表，被项目自己的 `tasks` 覆盖），格式为 `"name": "command"` 或 `"name": { "command": "…", "cwd": "相对或绝对路径" }`。`cwd` 默认为项目的工作端目录。占位符按项目展开：

| 占位符 | 值 |
| --- | --- |
| `{{devServerPort}}` | 项目 `dev` 服务的端口 |
| `{{port:<服务>}}` | 本项目另一个服务的端口 |
| `{{project}}` | 项目名，用于区分各工作空间的输出目录，如 `%TEMP%\{{project}}-public` |
| `{{workingProjectPath}}`、`{{reasoningProjectPath}}` | 两端的项目目录 |

命令中写死的 `127.0.0.1:<端口>` 或 `localhost:<端口>` 指向本项目被另配的端口时（见[服务](#服务)），自动改为新端口。

示例配置定义了 `typecheck`、`build` 和 `dev-start`（`services` 中没有 `dev` 时作为 `dev` 服务的命令）。名称未知时列出所有已知任务，退出码 1；`work-task.sh --list` 利用这一点，退出码 0。

返回命令自身的退出码（`$LASTEXITCODE`，cmdlet 失败时为 1）。

配置任务和 `-CommandBase64` 先执行 `mutagen sync flush`（失败不致命：会话暂停时输出警告，命令在现有文件上运行），因此推理端改动后立即运行的检查能看到改动。`-NoFlush` 跳过此步。命令在 run-task 自己的 pwsh 进程中运行，位于关闭严格模式、`$ErrorActionPreference = 'Continue'` 的子作用域；`-Isolated` 改用独立的 pwsh 进程（退出码相同；命令会修改进程级状态时使用）。输出为 UTF-8，中文不会乱码；Windows 工具仍可能输出 ANSI 颜色码。

## 服务

长时间运行的程序（开发服务器、API、watcher）在 `working/config.local.json` 的 `services` 中定义：顶层表，被项目自己的 `services` 覆盖，格式为 `"name": "command"` 或 `"name": { "command": "…", "port": 8080, "cwd": "相对或绝对路径", "waitSec": 60 }`。名称只能使用字母、数字和 `. _ -`。

- 每个项目都有 `dev` 服务：有 `dev` 条目时用它，否则用 `dev-start` 任务的命令，再否则用 `npm run dev -- --port {{port}} --host 127.0.0.1 --strictPort`。端口为项目的 `devServerPort`，条目中设置了 `port` 时除外。
- 占位符：`{{port}}`（服务的端口），以及配置任务的占位符。
- 每个项目（工作空间）的服务都有自己的端口。某个服务的端口已被排在前面的项目使用时，工作端另配一个空闲端口（从原端口往上找），写入该项目的 `ports`（服务名 → 端口）；本项目内共用一个端口的服务继续共用新端口。不是从其他项目派生的项目排在前面，因此基础项目保留配置中的端口，它的 worktree 换用新端口。命令中写死的 `127.0.0.1:<端口>` / `localhost:<端口>`（例如 preview 指向 API 的地址）随之改写；派生的工作空间把基础项目的端口改写为自己的端口。
- 可同时运行任意数量；顶层 `maxServices`（默认 0：不限制）设置上限。启动一个服务会停止本项目同一端口上的其他服务，不会停止其他项目的服务。
- 状态：`working/.state/services/<project>/<service>.json`；日志：`working/logs/<project>/<service>.log`。早期版本的单个 `vite.json` 在首次调用 `svc-*` 时转为其项目的 `dev` 服务。
- 按需启动：`new_page` 或 `navigate_page` 打开 `http://127.0.0.1:<n>` 或 `http://localhost:<n>` 时，`guard-chrome` hook 运行 `svc-start -Port <n>`（每个端口每个会话最多 15 秒一次；输出写到 stderr；不阻塞调用）。
- 端口只在工作端。调试 Chrome 在工作端访问这些端口；调用 API 用 `--cmd 'Invoke-RestMethod http://127.0.0.1:<port>/…'`。需要从推理端访问某个端口时，用扩展转发（[extending.md](extending.md)）。

## 临时命令：`-CommandBase64`

Bash → SSH → `cmd.exe` → `pwsh` 每一层都会重新解析引号，因此 `Get-Content 'a b.txt' | Select-String "x"` 这样的命令在传输中会被破坏。Base64 不含任何一层会特殊处理的字符。

```bash
reasoning/work-task.sh --cmd 'Get-ChildItem src -Recurse -Filter *.tsx | Measure-Object | % Count'
```

含单引号或多行的命令，以带引号的 heredoc 从 stdin 传入，bash 不做任何处理：

```bash
reasoning/work-task.sh --cmd - <<'PS'
Get-Content 'a b.txt' | Select-String "x"
[DateTime]::Now.ToString("o")
PS
```

两种写法都等同于下面的命令。该命令只供用户手动排查；agent 一律使用 `work-task.sh`，`guard-bash` hook 会拒绝直接的 `ssh working-side`：

```bash
B64=$(printf '%s' "$CMD" | base64 -w0)       # UTF-8 字节，不换行
ssh working-side "\"$WORK_PWSH\" -NoProfile -NonInteractive -File \"$WORK_RUN_TASK\" -CommandBase64 $B64"
```

说明：

- 命令是 **PowerShell**，不是 bash：`;` 分隔语句，`$env:NAME` 读取环境变量，用 `Test-Path`、`Get-Content -Tail`、`Select-String` 代替 `test`、`tail`、`grep`。
- 在项目的工作端目录中运行（见“任务在哪个项目中运行”），相对路径可用。不在已配对项目中时，在用户主目录中运行。
- `work-task.sh` 返回命令的退出码；`--cmd 'exit 7'` 返回 7。
- 用 `printf '%s'` 而不是 `echo`，避免编码末尾换行；`-w0` 使 Base64 保持一行（GNU coreutils）。
- bash 变量在编码前展开：`--cmd "Get-Content -Tail 20 '$file'"`，`$file` 中不能有单引号，或将其写成两个（`''`）。不带引号的 heredoc（`<<PS`）也会展开变量，但须把每个 PowerShell 的 `$` 写成 `\$`；优先使用 `<<'PS'`。
- 在读取 stdin 的循环中可以调用 `work-task.sh`，它不读取 stdin；`--cmd -` 除外。用户手动直接调用 `ssh` 时须加 `ssh -n`，否则 ssh 会读走其余输入。
- `work-task.sh` 在调用返回前退出时（被结束、Bash 超时、连接断开），工作端停止本次运行及其启动的所有进程，并记录到 `working/run-task.log`。需要持续运行的程序用服务（`svc-start`），或添加配置任务。
- 不要在 `--cmd` 中运行 `ssh <reasoningHost>` 或其他连回推理端的命令：在 SSH 会话中，Windows 的 ssh 客户端可能永远不退出。`probe.ps1 -Reasoning` 和 `start-bridge` 在工作端桌面上运行。

## 时间限制：`--timeout`

`work-task.sh --timeout <s> <task|--cmd …>`（1-604800 秒）到时停止本次运行及其启动的所有进程，退出码 **124**，并输出 `[local-offload] 超过 N 秒（--timeout）…`。不指定时没有限制，长时间构建不会被中断。用于可能挂起的命令，例如等待输入的测试运行器或网络调用。`--timeout` 和 `--project` 可以任意顺序写在任务之前。

`work-task.sh` 在等待期间保持调用的标准输入打开（传入 `-WatchCaller`）；工作端的命令改为从 NUL 读取输入，因此提示输入会立即得到文件结束。协议 4 之前的工作端会不带 `-WatchCaller` 重新调用一次，两项保护都没有。

## 耗时

每次调用在命令运行前约需 1-1.5 秒：一条复用的 SSH 连接（`ControlPersist=30m`）和一次启动 `run-task.ps1` 的 pwsh；命令在该进程中运行，`-Isolated` 除外。能合并的步骤尽量合并到一个 `--cmd` 中。
