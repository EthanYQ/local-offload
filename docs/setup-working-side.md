# 工作端配置（Windows 工作站）

README 的[快速开始](../README.md#快速开始)是最短路径；本文是每一步的细节和可选参数。让 Claude Code 自动部署时，它按 [references/deploy-working.md](../references/deploy-working.md) 调用的也是这里的脚本。

## 0. 前置条件

- **PowerShell 7，MSI 版或便携版。** 不要用 Microsoft Store 版：它的 `pwsh.exe` 是 App Execution Alias，`sshd` 所在的 Session 0 执行它会报 `Access is denied`。把安装目录放到**机器级 PATH 前部**，改完 PATH 后重启 `sshd`。所有 `working/*.ps1` 都要求 PowerShell 7（`#Requires -Version 7.0`）。
- Windows 用户已交互式登录桌面（GPU Chrome 只能在桌面会话里启动）。
- 能用密钥免密登录推理端（见第 3 步）。

## 1. 初始化宿主：`setup-host.ps1`

```powershell
git clone git@github.com:EthanYQ/local-offload.git
cd local-offload
pwsh -NoProfile -File .\working\setup-host.ps1            # 只检测：pwsh / OpenSSH Server / Mutagen / Chrome，并注册计划任务
pwsh -NoProfile -File .\working\setup-host.ps1 -Install   # 缺什么装什么（管理员 PowerShell）
```

它会注册计划任务 `LocalOffload-ChromeCDP`（Interactive 登录类型、无触发器，只由 `schtasks /run` 按需触发），这样推理端唤醒的 Chrome 运行在桌面会话里，能用独显。原因见 [architecture.md](architecture.md#session-0-与显卡隔离)。

可选参数：

| 参数 | 作用 |
| --- | --- |
| `-Install` | 安装缺失组件。OpenSSH Server 优先走 winget 官方 MSI（DISM 可选功能在部分机器上会长时间卡在 CBS）；`sshd` 服务注册丢失时用 `sc.exe create` 重建 |
| `-MutagenInstallDir 'C:\Tools\Mutagen'` | Mutagen 不在 winget 中，默认从 GitHub Releases 下载到 `%LOCALAPPDATA%\Mutagen\bin` 并加入用户 PATH；用它换位置 |
| `-AuthorizedKeyPath <file.pub>` | 把推理端的公钥加入 `sshd` 实际读取的文件（管理员账户是 `C:\ProgramData\ssh\administrators_authorized_keys`，否则 `%USERPROFILE%\.ssh\authorized_keys`） |
| `-FixAuthorizedKeysAcl` | 把 `administrators_authorized_keys` 的 ACL 修成只允许 Administrators + SYSTEM |
| `-OpenFirewall` | 开放 22 入站。反向隧道只走回环地址，默认不需要；只有局域网 SSH 才加 |
| `-StopSshAgentService` | 停止并改为手动启动系统级 `ssh-agent`。winget 的 OpenSSH MSI 会把它注册为自动启动的 LocalSystem 服务，和 SourceTree 等 GUI 工具的用户级 agent 冲突（`Access is denied`） |
| `-SkipScheduledTask` | 不注册计划任务 |
| `-DesktopShortcut` | 在桌面创建 “local-offload bridge” 快捷方式，指向 `working\start-bridge.cmd` |
| `-Elevate` | 当前终端未提权时，以相同参数通过 UAC 重新启动自身，等待结束并回放输出（`working/.state/setup-host-elevated.log`），退出码与提权进程一致；UAC 被拒绝时退出码 3。供 agent 等非管理员终端使用 |

脚本可重复运行。

## 2. 配置：`working/config.local.json`

```powershell
Copy-Item .\working\config.example.json .\working\config.local.json
notepad .\working\config.local.json
```

该文件已被 git 忽略。也可以用非交互方式生成或修改（只改传入的字段，没有变化就不写文件）：

```powershell
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost my-server -WorkingDevRoot D:\src -ReasoningDevRoot /home/ubuntu/projects
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningProjectPath /home/ubuntu/projects/app -WorkingProjectPath D:\src\app   # 可选：直接登记一个项目
pwsh -NoProfile -File .\working\init-config.ps1          # 只显示当前值；缺必填项时退出码 2 并打印 MISSING
```

项目一般不在这里登记，而是由推理端的 `reasoning/pair.sh` 配对（它会处理两边文件不同的情况），见 [references/projects.md](../references/projects.md)。
`start-bridge.ps1` 发现文件不存在时，也会在交互式终端里询问推理端主机和第一个项目的两个目录。

推理端的 SSH 端口不是 22 时，先在工作端的 `~/.ssh/config` 里建一个 `Host` 别名，再把别名填进 `reasoningHost`：Mutagen 和隧道都原样使用 `reasoningHost`，无法携带端口。

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `reasoningHost` | 是 | 工作端 `~/.ssh/config` 里的推理端别名，或 `user@ip` |
| `workingDevRoot` | 是 | 工作端的开发目录：`pair.sh` 在这里找同名目录，没有就克隆到这里 |
| `reasoningDevRoot` | 是 | 推理端的开发目录（Linux 绝对路径） |
| `projects` | 否 | 已配对的项目：`{ "name", "workingPath", "reasoningPath" }`，可选 `devServerPort`、`tasks`（覆盖顶层同名任务）。由 `pair.sh` 维护；旧版的顶层 `reasoningProjectPath` / `workingProjectPath` 会被读成只有一个项目的列表 |
| `sshReversePort` | 否 | 推理端 `127.0.0.1` 上回连工作端 22 的端口，默认 `2222` |
| `cdpPort` | 否 | Chrome CDP 端口（工作端与推理端相同），默认 `9222` |
| `devServerPort` | 否 | Vite 端口，默认 `5173`（项目可单独设置） |
| `chromePath` | 否 | 留空自动查找 Chrome |
| `chromeProfileDir` | 否 | 调试 Chrome 的独立数据目录，默认 `C:\Temp\chrome-remote-dev` |
| `extensionsPath` | 否 | 用户扩展目录（每个工具一个 `extension.json`），默认 `%USERPROFILE%\.local-offload\extensions`，见 [extending.md](extending.md) |
| `tasks` | 否 | 推理端可调用的任务表：`"name": "command"` 或 `"name": { "command": "…", "cwd": "…" }` |

`tasks` 命令可用占位符 `{{devServerPort}}`、`{{workingProjectPath}}`、`{{reasoningProjectPath}}`（都指当前项目的值）。`cwd` 默认是项目的工作端目录。名为 `dev-start` 的任务会替换内置 Vite 启动命令。

端口改了以后，推理端 `~/.config/local-offload/reasoning.env` 要同步修改，见 [architecture.md](architecture.md#配置的两处来源)。

## 3. 工作端 → 推理端的免密登录

Mutagen 和反向隧道都由工作端主动 `ssh <reasoningHost>`，必须能免密登录：

```powershell
ssh-keygen -t ed25519                     # 已有密钥可跳过
type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <user>@<ip> -p <port> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"
ssh <reasoningHost> echo ok                  # 不应再要求密码
```

建议在工作端的 `~/.ssh/config` 里给推理端主机起别名，并把别名填进 `reasoningHost`。

（反方向，推理端 → 工作端的密钥由推理端的 `reasoning/setup-ssh-alias.sh` 处理。）

## 4. 启动与停止

日常直接双击 `working\start-bridge.cmd`（或桌面快捷方式 “local-offload bridge”，用 `setup-host.ps1 -DesktopShortcut` 创建）。它自动找到 PowerShell 7 并运行 `start-bridge.ps1`（不带 `-WithChrome`：调试 Chrome 由推理端在需要时通过 `chrome-ready.sh` 拉起），成功后 5 秒自动关闭，失败时停住并指出日志位置。`working\stop-bridge.cmd` 同理（带 `-StopChrome`）。两个 `.cmd` 都把额外参数原样传给对应的 `.ps1`。

等价的命令行：

```powershell
pwsh -NoProfile -File .\working\start-bridge.ps1
```

1. 创建或恢复 Mutagen 会话（`two-way-resolved`，忽略 `node_modules` / `.git` / `dist` / `.claude`），等待进入 watching；
2. 启动保活 SSH 反向隧道：推理端 `127.0.0.1:<sshReversePort>` → 工作端 22，推理端 `127.0.0.1:<cdpPort>` → 工作端 `<cdpPort>`；
3. 可选 `-WithChrome`：顺便通过计划任务拉起调试 Chrome（平时不需要，推理端会按需拉起）；
4. 从推理端确认这些端口在监听。

其他参数：`-SkipMutagen`、`-SkipTunnel`、`-ConfigPath`。重复运行不会叠加进程。

```powershell
pwsh -NoProfile -File .\working\stop-bridge.ps1                    # 停隧道、暂停 Mutagen
pwsh -NoProfile -File .\working\stop-bridge.ps1 -StopChrome        # 同时停调试 Chrome（日常 Chrome 不受影响）
pwsh -NoProfile -File .\working\stop-bridge.ps1 -TerminateMutagen  # 删除 Mutagen 会话而不是暂停
```

隧道、Mutagen、调试 Chrome 都是长期进程；重启电脑或注销后需要再双击一次 `start-bridge.cmd`。隧道通着的时候，推理端可以自己处理其余部分：`chrome-start` / `chrome-restart`、`dev-start` / `dev-stop`、`sync-status` / `sync-resume` / `sync-create`，以及新项目的配对（`pair.sh`）。

## 5. 检查与交接

```powershell
pwsh -NoProfile -File .\working\probe.ps1            # 只读：本机组件、配置、免密 SSH、隧道、Mutagen、CDP
pwsh -NoProfile -File .\working\probe.ps1 -Reasoning    # 另外通过一次 SSH 检查推理端：工具、Claude Code、skill 版本、reasoning.env、端口、推理端→工作端免密、MCP
pwsh -NoProfile -File .\working\run-task.ps1 -Task chrome-gpu   # 调试 Chrome 的 WebGL 是否走独显（0 独显 / 2 软件渲染）
pwsh -NoProfile -File .\working\handoff.ps1          # 给推理端 Claude Code 的交接消息
pwsh -NoProfile -File .\working\handoff.ps1 -Format env    # reasoning.env 内容，可直接通过 ssh 写到推理端
pwsh -NoProfile -File .\working\handoff.ps1 -Format args   # reasoning/setup-ssh-alias.sh 的参数
```

`probe.ps1` 什么都不改，每个失败项下面给出修复命令；`-Json` 输出机器可读结果。

## 6. 在工作端安装 skill（可选）

工作端的 Claude Code 只有在要部署或修复桥接时才需要加载这个 skill，日常运行不需要。要装的话，它必须和计划任务运行的是同一个工作副本：直接克隆到 `%USERPROFILE%\.claude\skills\local-offload`，或者给已有工作副本建目录联接：

```powershell
New-Item -ItemType Junction -Path $env:USERPROFILE\.claude\skills\local-offload -Target D:\path\to\local-offload
```

工作副本换了位置后，运行 `pwsh -NoProfile -File .\working\run-task.ps1 -Task host-repair`（或在推理端 `reasoning/work-task.sh host-repair`），让计划任务和桌面快捷方式指向新路径，并更新推理端 `reasoning.env` 里的 `WORK_RUN_TASK`（`probe.ps1` 的 `schtask` 检查会提示）。

## 7. 安全软件

桥接的行为和远程管理工具相似：sshd 启动无窗口的 PowerShell，经 WMI 和计划任务创建进程，命令以 Base64 传入，并对外建立 SSH 反向隧道。安全软件可能因此拦截或弹出警告，表现为 `work-task.sh` 返回 255 或没有输出，或 `dev-start`、`ext-start`、`chrome-start` 报进程刚启动就退出、日志里却没有错误。

不要关闭安全软件。可能需要把下面几项加入它的允许列表（白名单、信任区等，名称因产品而异），以免它干扰桥接：

| 项目 | 原因 | 在本机查路径 |
| --- | --- | --- |
| skill 工作副本（文件夹） | `run-task.ps1` 等脚本，以及 `working\.state\` 里生成的启动脚本 | 仓库根目录 |
| PowerShell 7（文件夹） | 所有任务都在无窗口的 `pwsh.exe` 里运行 | `$PSHOME` |
| OpenSSH 服务端（文件夹） | `sshd.exe` 接收推理端的调用 | `(Get-CimInstance Win32_Service -Filter "Name='sshd'").PathName` |
| OpenSSH 客户端 `ssh.exe` | 反向隧道、Mutagen 的传输 | `(Get-Command ssh).Source` |
| Mutagen（文件夹） | 同步守护进程 | `(Get-Command mutagen).Source` |
| Node.js（文件夹） | `npm`、Vite、`tsc` | `(Get-Command node).Source` |
| 扩展目录（仅当某个扩展有 `start` 命令） | 在后台启动的无界面工具 | `%USERPROFILE%\.local-offload\extensions` |

产品按行为而不是按程序拦截时（例如“无窗口启动 PowerShell”），在它的提示或日志里对上面这些程序选择允许。不要把 `conhost.exe`、`cmd.exe`、`svchost.exe`、`WmiPrvSE.exe` 这类系统程序加入允许列表：那等于信任它们启动的一切。

信任 PowerShell 和 sshd 之后，安全软件不再检查推理端在这台机器上运行的命令（见 README 的“安全”一节）。本机装了什么安全软件、已经加了哪些、怎么查看它的日志，记在本机笔记 `%USERPROFILE%\.local-offload\notes.md` 里（见 README 的“你自己的文件”）。

## 日志与状态

都在仓库的 `working/` 下，已被 git 忽略：

| 文件 | 内容 |
| --- | --- |
| `working/ssh-tunnel.log`、`working/ssh-tunnel.err.log` | 反向隧道输出 |
| `working/chrome-cdp.log` | 调试 Chrome 启停 |
| `working/vite.log` | `dev-start` 启动的 Vite（推理端用 `work-task.sh dev-logs` 查看） |
| `working/.state/*.json` | 隧道、Vite 的 PID 与启动时间 |
| `working/.state/setup-host-elevated.log` | `setup-host.ps1 -Elevate` 提权进程的输出 |
