# 工作端配置

[README 的快速开始](../README.md#快速开始)给出最短路径；本文说明每一步的细节和参数。由 agent 自动部署时，[references/deploy-working.md](../references/deploy-working.md) 调用的也是这些脚本。

## 0. 前提条件

- **PowerShell 7（MSI 版或便携版）。** 不支持 Microsoft Store 版：其 `pwsh.exe` 是 App Execution Alias，`sshd` 所在的 Session 0 执行它会报 `Access is denied`。将安装目录加到**机器级 PATH 的前部**，修改后重启 `sshd`。所有 `working/*.ps1` 都要求 PowerShell 7（`#Requires -Version 7.0`）。
- Windows 用户已交互式登录桌面：GPU Chrome 只能在桌面会话中启动。
- 工作端可用密钥免密登录推理端（见第 3 步）。

## 1. 初始化主机：`setup-host.ps1`

```powershell
git clone https://github.com/EthanYQ/local-offload.git
cd local-offload
pwsh -NoProfile -File .\working\run-task.ps1 -Task self-update   # 切换到最新的发布版本
pwsh -NoProfile -File .\working\setup-host.ps1            # 检测 pwsh、OpenSSH Server、Mutagen、Chrome，并注册计划任务；不修改 sshd 设置
pwsh -NoProfile -File .\working\setup-host.ps1 -Install   # 安装缺失组件（管理员 PowerShell）
```

脚本注册计划任务 `LocalOffload-ChromeCDP`：Interactive 登录类型，无触发器，只由 `schtasks /run` 按需启动。因此推理端启动的 Chrome 运行在桌面会话中，可以使用 GPU。原理见 [architecture.md](architecture.md#session-0-与显卡隔离)。

| 参数 | 作用 |
| --- | --- |
| `-Install` | 安装缺失组件。OpenSSH Server 优先使用 winget 的官方 MSI（DISM 可选功能在部分机器上会长时间停在 CBS）；`sshd` 服务注册丢失时用 `sc.exe create` 重建。安装后，`ssh-agent` 服务恢复到安装前的状态；原先没有该服务时将其禁用。同时执行 `-SshdLoopbackOnly` |
| `-SshdLoopbackOnly` | 在 `%ProgramData%\ssh\sshd_config` 中设置 `ListenAddress 127.0.0.1` 并重启 sshd（需要管理员权限）。之后局域网、VPN 中的其他主机无法直接连接 22 端口，桥接不受影响。原文件备份为同目录的 `sshd_config.local-offload-bak-<yyyyMMdd-HHmmss>`；`sshd -t`、重启或监听检查失败时恢复原文件。不带此参数和 `-Install` 时只检查，报 `sshd-listen` 并给出修复命令 |
| `-MutagenInstallDir 'C:\Tools\Mutagen'` | Mutagen 不在 winget 中，默认从 GitHub Releases 下载到 `%LOCALAPPDATA%\Mutagen\bin` 并加入用户 PATH；此参数指定其他位置 |
| `-AuthorizedKeyPath <file.pub>` | 把推理端公钥加入 `sshd` 实际读取的文件：管理员账户为 `C:\ProgramData\ssh\administrators_authorized_keys`，否则为 `%USERPROFILE%\.ssh\authorized_keys`。该行以 `restrict` 开头：禁止端口转发、agent 转发、X11 转发和 pty，命令、`scp` 和 `sftp` 不受影响（所有隧道都由工作端发起）。文件中已有同一公钥（无论选项和注释）时就地改写该行，不重复追加；文件有改动时，原文件备份为同目录的 `<文件名>.bak-<yyyyMMdd-HHmmss>`。ACL 处理不变。不带此参数时不改文件，只检查：注释以 `local-offload` 开头的公钥没有 `restrict` 时报 `key restrict`，并给出修复命令 |
| `-FixAuthorizedKeysAcl` | 将 `administrators_authorized_keys` 的 ACL 设为仅 Administrators 和 SYSTEM |
| `-OpenFirewall` | 开放 22 端口入站。反向隧道只使用回环地址，默认不需要；仅用于局域网 SSH。带此参数时不修改 sshd 的监听地址，与 `-Install` 或 `-SshdLoopbackOnly` 同用时也是如此；`sshd_config` 已限定 `127.0.0.1` 时，须删除其中的 `ListenAddress` 并重启 sshd。注意：sshd 默认允许密码登录，见 [威胁模型](architecture.md#威胁模型) |
| `-StopSshAgentService` | 停止并禁用系统级 `ssh-agent` 服务。桥接不使用它；它以 LocalSystem 运行时，会与 SourceTree 等 GUI 工具的用户级 agent 冲突（`Access is denied`）。需要 agent 保存带密码的私钥时，使用 Git 自带的用户级 `ssh-agent` |
| `-SkipScheduledTask` | 不注册计划任务 |
| `-DesktopShortcut` | 在桌面创建快捷方式 “local-offload bridge”（`working\start-bridge.cmd`）和 “local-offload bridge (stop)”（`working\stop-bridge.cmd`） |
| `-Elevate` | 当前终端未提权时，经 UAC 以相同参数重新启动自身，等待结束并回放输出（`working/.state/setup-host-elevated.log`），退出码与提权进程一致；UAC 被拒绝时退出码为 3。供 agent 等非管理员终端使用 |

脚本可重复运行。

## 2. 配置：`working/config.local.json`

```powershell
Copy-Item .\working\config.example.json .\working\config.local.json
notepad .\working\config.local.json
```

该文件已被 git 忽略。也可以用非交互方式生成或修改（只修改传入的字段，内容不变时不写文件）：

```powershell
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost my-server -WorkingDevRoot D:\src -ReasoningDevRoot /home/ubuntu/projects
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningProjectPath /home/ubuntu/projects/app -WorkingProjectPath D:\src\app   # 可选：直接登记一个项目
pwsh -NoProfile -File .\working\init-config.ps1 -TunnelIdleHours 8                                                             # 可选：空闲 8 小时后自动停止桥接
pwsh -NoProfile -File .\working\init-config.ps1          # 显示当前值；缺少必填项时退出码为 2 并输出 MISSING
```

项目通常由推理端的 `reasoning/pair.sh` 配对和登记（工作端目录原有的文件移到备份目录，再由推理端填充），见 [projects.md](projects.md)。文件不存在时，`start-bridge.ps1` 会在交互式终端中询问推理端主机和第一个项目的两个目录。

推理端 SSH 端口不是 22 时，先在工作端的 `~/.ssh/config` 中定义 `Host` 别名，再将别名填入 `reasoningHost`：Mutagen 和隧道原样使用 `reasoningHost`，无法附带端口。

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `reasoningHost` | 是 | 工作端 `~/.ssh/config` 中的推理端别名，或 `user@ip` |
| `workingDevRoot` | 是 | 工作端开发目录（用户自己的检出）：`pair.sh --copy` 从同名目录复制依赖 |
| `mirrorRoot` | 否 | 镜像根目录：local-offload 在工作端创建或配对的目录都放在这里（`<mirrorRoot>\<name>`），默认 `<workingDevRoot>\local-offload-mirror` |
| `reasoningDevRoot` | 是 | 推理端开发目录（Linux 绝对路径） |
| `projects` | 否 | 已配对的项目：`{ "name", "workingPath", "reasoningPath" }`，可选 `devServerPort`、`tasks`、`services`（覆盖顶层同名项）。由 `pair.sh` 维护，新项目自动分配一个未被占用的 `devServerPort`；旧版顶层的 `reasoningProjectPath` / `workingProjectPath` 读作单个项目 |
| `sshReversePort` | 否 | 推理端 `127.0.0.1` 上转发到工作端 22 端口的端口，默认 `2222` |
| `rescueReversePort` | 否 | 重启桥接时救援隧道在推理端使用的端口（只转发 SSH），默认 `sshReversePort` + 100（被扩展占用时顺延到下一个空闲端口）。显式设置后，扩展不能再使用这个端口 |
| `cdpPort` | 否 | Chrome CDP 端口（两端相同），默认 `9222` |
| `devServerPort` | 否 | Vite（`dev` 服务）端口，默认 `5173`（可按项目设置） |
| `chromePath` | 否 | 留空时自动查找 Chrome |
| `chromeProfileDir` | 否 | 调试 Chrome 的独立数据目录，默认 `C:\Temp\chrome-remote-dev` |
| `tunnelIdleHours` | 否 | 连续多少小时没有推理端 SSH 会话、CDP 连接和扩展连接后自动停止桥接，默认 `0`（关闭）。见第 4 步 |
| `tunnelReconnect` | 否 | 隧道意外断开后自动重连，默认 `true`。见第 4 步 |
| `extensionsPath` | 否 | 扩展目录（每个工具一个 `extension.json`），默认 `%USERPROFILE%\.local-offload\extensions`，见 [extending.md](extending.md) |
| `tasks` | 否 | 推理端可调用的任务：`"name": "command"` 或 `"name": { "command": "…", "cwd": "…" }` |
| `services` | 否 | 长期运行的服务（dev server、API、watcher）：`"name": "command"` 或 `"name": { "command": "…", "port": 8080, "cwd": "…", "waitSec": 60 }`。每个项目都有 `dev` 服务（默认使用 `dev-start` 任务的命令和 `devServerPort`） |
| `maxServices` | 否 | 同时运行的服务数量上限，默认 `0`（不限） |

`tasks` 中的命令支持占位符 `{{devServerPort}}`、`{{workingProjectPath}}`、`{{reasoningProjectPath}}`（均取当前项目的值）。`cwd` 默认为项目的工作端目录。名为 `dev-start` 的任务替换内置的 Vite 启动命令。`services` 的命令另外支持 `{{port}}`（该服务的端口）。

修改端口后，需同步修改推理端的 `~/.config/local-offload/reasoning.env`，见 [architecture.md](architecture.md#配置的两处来源)。

## 3. 工作端到推理端的免密登录

Mutagen 和反向隧道都由工作端发起 `ssh <reasoningHost>`，必须免密：

```powershell
ssh-keygen -t ed25519                     # 已有密钥时跳过
type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <user>@<ip> -p <port> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"
ssh <reasoningHost> echo ok               # 不应再要求输入密码
```

建议在工作端的 `~/.ssh/config` 中为推理端定义别名，并将别名填入 `reasoningHost`。

反方向（推理端到工作端）的密钥由推理端的 `reasoning/setup-ssh-alias.sh` 配置。

建立隧道前，`start-bridge.ps1` 和 `ext-reload` 经同一登录在推理端运行 `~/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh`（推理端 skill 的固定安装位置），结束推理端残留的、仍占用待转发端口的 sshd 会话。该登录因此不能使用强制命令（`command=`）。推理端没有该脚本（旧版本）时只给出警告。

推理端 sshd 建议设置较短的保活时限，例如在 `/etc/ssh/sshd_config.d/` 下的文件中写入 `ClientAliveInterval 30` 和 `ClientAliveCountMax 3`，再 `sshd -t` 检查并重新加载 ssh 服务。工作端未关闭 TCP 连接就断开（睡眠、断网）时，推理端在 `ClientAliveInterval` × `ClientAliveCountMax` 秒内保留旧隧道的监听，期间新隧道无法转发这些端口。

## 4. 启动与停止

日常使用 `working\start-bridge.cmd`（或桌面快捷方式 “local-offload bridge”，由 `setup-host.ps1 -DesktopShortcut` 创建）。它查找 PowerShell 7 并运行 `start-bridge.ps1`（不带 `-WithChrome`：调试 Chrome 由推理端的 `chrome-ready.sh` 按需启动）；成功后 10 秒自动关闭（按任意键立即关闭），失败时保留窗口并指出日志位置。`working\stop-bridge.cmd`（桌面快捷方式 “local-offload bridge (stop)”）同理，停止隧道、扩展隧道和调试 Chrome，暂停同步。两个 `.cmd` 都将额外参数原样传给对应的 `.ps1`。

等价命令：

```powershell
pwsh -NoProfile -File .\working\start-bridge.ps1
```

`start-bridge.ps1` 依次：

0. 检查工作端网络代理：直连、已配置且可连通、已配置但无法连通，或配置无效（只检查代理端口能否建立 TCP 连接，3 秒，不显示地址）。无法连通时给出警告：经代理的连接会失败，不会改为直连；
1. 在桌面会话启动 Mutagen 守护进程。桥接是全局环境，与项目无关：不创建任何项目的会话。项目的会话由推理端的项目初始化（在项目目录运行 `reasoning/pair.sh --init`）创建或恢复（`two-way-resolved`，排除 `node_modules`、`.git`、`dist`、`.claude`），由这里启动的守护进程建立连接；扩展需要的项目在第 5 步恢复；
2. 启动保活的 SSH 反向隧道：推理端 `127.0.0.1:<sshReversePort>` → 工作端 22，推理端 `127.0.0.1:<cdpPort>` → 工作端 `<cdpPort>`。启动前先请推理端清理这些端口上残留的 sshd 会话（见第 3 节）；推理端仍报告端口被占用（`remote port forwarding failed`）时，再清理一次并重试一次，仍失败则指出端口；
3. 经 SSH 在推理端验证隧道：连接 `127.0.0.1:<sshReversePort>` 须得到工作端 sshd 的应答，`127.0.0.1:<cdpPort>` 须能建立连接（Chrome 不必运行）。新隧道最多等待约 45 秒。已在运行或被接管的隧道同样验证；推理端可达、本机 sshd 正常而隧道不通时，停止旧隧道并重建一次。验证未通过即为启动失败（见下文）。通过后经 `reasoning/proxy.sh check` 读取推理端代理的状态；代理无法连通、无效或没有应答时给出警告（推理端技能版本没有 `check` 时只显示“未知”）；
4. 启动看门狗（`tunnelReconnect` 为 `false` 且 `tunnelIdleHours` 为 `0` 时不启动）；
5. 有扩展时另起扩展隧道，从推理端确认每个转发端口可连接，并恢复扩展的 `syncProjects` 列出的项目的已暂停会话（每个最多等 30 秒，见 [extending.md](extending.md#保持项目同步)）。扩展的问题不影响主隧道和看门狗；
6. 指定 `-WithChrome` 时，通过计划任务立即启动调试 Chrome。一般不需要：推理端在第一次浏览器调用前按需启动它；
7. 结尾显示一条色带和摘要。摘要每项一行：推理端主机、隧道端口、看门狗、Mutagen、扩展（名称和状态）、两端代理（及 `-WithChrome` 时调试 Chrome），其后是警告和以“扩展 <名称>：”开头的扩展问题。过程中只显示实际执行的动作和问题；已在运行的部分只出现在摘要中。推理端首次配置的交接命令（`handoff.ps1`）只在首次生成配置时显示。

| 色带 | 含义 | 退出码 |
| --- | --- | --- |
| 绿色 `OK  桥接已就绪` | 隧道已验证，没有警告 | 0 |
| 黄色 `桥接已就绪，扩展有问题` | 隧道已验证，只有扩展有问题 | 3 |
| 黄色 `就绪，有警告` | 隧道已验证，有其他警告 | 3 |
| 黄色 `隧道未启动（-SkipTunnel）` | 没有可验证的隧道 | 0 |
| 红色 `失败` | 隧道未通过验证，或配置有错误 | 1 |

退出码不是 0 时，`start-bridge.cmd` 的窗口保持打开。

隧道未通过验证时，红色色带下说明原因：

| 原因 | 处理 |
| --- | --- |
| 连不上推理端 | 检查本机网络、代理和推理端主机 |
| 能连上推理端，但端口没有转发到本机 | 端口未监听或被其他会话占用，见 [troubleshooting.md](troubleshooting.md#隧道与-ssh) |
| 端口已转发，但本机 sshd 没有应答 | 启动 OpenSSH Server 服务 |

`tunnelReconnect` 开启时，启动失败后看门狗仍在后台重试，网络恢复后自动重连，不需要再次启动；红色结果下会说明这一点。配置错误（缺少配置、代理文件无效、找不到 `connect.exe`）不重试。

同一时间只有一个 `start-bridge.ps1` 在运行（锁文件 `working/.state/start-bridge.lock`，进程退出即释放）：用户双击、看门狗重连和 `bridge-restart` 依次进行，等待超过 120 秒（`-LockWaitSec`）时报错退出。

其他参数：`-SkipMutagen`（不启动 Mutagen 守护进程，也不恢复同步；看门狗重连时仍恢复扩展需要的同步）、`-SkipTunnel`、`-ConfigPath`。重复运行不会产生重复进程：隧道、扩展隧道和看门狗以 `working/.state/` 中的状态文件记录。状态文件丢失时，`start-bridge.ps1` 按命令行找到本工具启动的进程：转发端口与当前配置一致的隧道被接管（重新写入状态文件），其他的先停止。`stop-bridge.ps1` 同样停止没有状态文件的这些进程。

看门狗 `bridge-watchdog.ps1` 在后台运行（无窗口），负责断线重连和空闲关闭。

**断线重连**（`tunnelReconnect`，默认开启）：每 15 秒检查主隧道和扩展隧道。进程已结束而状态文件仍在，即为意外断开：立即重连，失败后依次等待 5、10、20、40 秒，之后每 60 秒一次，直到恢复。`stop-bridge.ps1` 先停止看门狗并删除状态文件，因此不会重连。网络中断时，`ssh` 最多约 90 秒后才判定连接断开。

**空闲关闭**（`tunnelIdleHours` 大于 0）：每 5 分钟统计一次：

- 推理端的 SSH 会话：隧道的 `ssh.exe` 到本机 `sshd`（22 端口）的连接，每个会话一条；
- CDP 客户端：到 `127.0.0.1:<cdpPort>` 的连接；
- 扩展客户端：到已启用扩展的工作端转发端口的本机连接（例如 Blender MCP 保持的连接）。

三者连续 `tunnelIdleHours` 小时都为 0 时，看门狗运行 `stop-bridge.ps1`（关闭隧道和扩展隧道，暂停同步，不停止调试 Chrome），把原因写入 `working/.state/watchdog.log` 后退出。重新打开桥接：双击 “local-offload bridge”。工作端睡眠和隧道断开的时间不计入空闲。`stop-bridge.ps1` 同时停止看门狗。推理端的 SSH 连接复用（`ControlPersist`）、保持连接的 CDP 客户端和保持连接的扩展客户端都算作活动。扩展客户端只在连接打开期间算作活动：每次调用才建立连接的扩展，在两次检查之间的使用不会被统计。

```powershell
pwsh -NoProfile -File .\working\stop-bridge.ps1                    # 停止隧道，暂停所有项目的 Mutagen 会话（下次项目初始化时恢复；扩展的 syncProjects 中的项目在下次启动桥接时恢复）
pwsh -NoProfile -File .\working\stop-bridge.ps1 -StopChrome        # 同时停止调试 Chrome（不影响日常使用的 Chrome）
pwsh -NoProfile -File .\working\stop-bridge.ps1 -TerminateMutagen  # 删除 Mutagen 会话而不是暂停
```

桥接账户是管理员时，经 SSH 启动的进程（例如推理端运行 `ext-reload` 启动的扩展隧道）具有管理员权限；未提升的桌面 PowerShell 读不到它们的命令行，也无法结束它们（`Stop-Process` 不报错，进程仍在）。`stop-bridge.ps1` 报告无法结束的进程时（退出码 1，`stop-bridge.cmd` 的窗口保持打开），在“以管理员身份运行”的 PowerShell 中再运行一次 `stop-bridge.ps1`。

隧道、Mutagen 和调试 Chrome 是长期运行的进程；重启或注销后需重新运行 `start-bridge.cmd`。隧道建立后，推理端可自行完成其余操作：`chrome-start` / `chrome-restart`、`svc-start` / `svc-stop`（Vite 等服务）、`sync-status` / `sync-resume` / `sync-create`，以及项目初始化与配对（`pair.sh --init`）。

## 5. 检查与交接

```powershell
pwsh -NoProfile -File .\working\probe.ps1                       # 只读：本机组件、配置、免密 SSH、隧道、Mutagen、CDP
pwsh -NoProfile -File .\working\probe.ps1 -Reasoning            # 另经一次 SSH 检查推理端：工具、Claude Code、skill 版本、reasoning.env、端口、推理端到工作端的免密登录、MCP
pwsh -NoProfile -File .\working\run-task.ps1 -Task chrome-gpu   # 调试 Chrome 的 WebGL 是否使用硬件 GPU（0 硬件 / 2 软件渲染）
pwsh -NoProfile -File .\working\handoff.ps1                     # 给推理端 agent 的交接消息
pwsh -NoProfile -File .\working\handoff.ps1 -Format env         # reasoning.env 的内容，可经 ssh 直接写入推理端
pwsh -NoProfile -File .\working\handoff.ps1 -Format args        # reasoning/setup-ssh-alias.sh 的参数
```

`probe.ps1` 不做任何修改，每个失败项附带修复命令；`-Json` 输出机器可读结果。

## 6. skill 的安装位置

工作端的 skill 必须安装在 `%USERPROFILE%\.claude\skills\local-offload`，桥接从该目录运行：计划任务、桌面快捷方式和推理端 `reasoning.env` 中的 `WORK_RUN_TASK` 都指向它，工作端的 Claude Code 也从这里加载本 skill。其他位置的克隆（如用于开发本 skill 的副本）不运行桥接，也不保存 `config.local.json`。

桥接从其他目录运行时，`probe.ps1` 的 `skill` 检查和推理端 `probe.sh` 的 `working-skill` 检查给出警告。迁移步骤见 README 的“移动工作副本”。

## 7. 安全软件

桥接的行为与远程管理工具相似：sshd 启动无窗口的 PowerShell，经 WMI 和计划任务创建进程，命令以 Base64 传入，并对外建立 SSH 反向隧道。安全软件可能因此拦截或告警，表现为 `work-task.sh` 返回 255 或无输出，或 `dev-start`、`ext-start`、`chrome-start` 报告进程启动后立即退出且日志中没有错误。

不要关闭或绕过安全软件。需要放行时，由用户和 IT 管理员将以下项目加入其允许列表（白名单、信任区等，名称因产品而异）：

| 项目 | 原因 | 查询路径 |
| --- | --- | --- |
| skill 工作副本（文件夹） | `run-task.ps1` 等脚本，以及 `working\.state\` 中生成的启动脚本 | 仓库根目录 |
| PowerShell 7（文件夹） | 所有任务都在无窗口的 `pwsh.exe` 中运行 | `$PSHOME` |
| OpenSSH 服务端（文件夹） | `sshd.exe` 接收推理端的调用 | `(Get-CimInstance Win32_Service -Filter "Name='sshd'").PathName` |
| OpenSSH 客户端 `ssh.exe` | 反向隧道和 Mutagen 的传输 | `(Get-Command ssh).Source` |
| Mutagen（文件夹） | 同步守护进程 | `(Get-Command mutagen).Source` |
| Node.js（文件夹） | `npm`、Vite、`tsc` | `(Get-Command node).Source` |
| 扩展目录（仅当扩展定义了 `start` 命令） | 后台启动的无界面工具 | `%USERPROFILE%\.local-offload\extensions` |

- 产品按行为（例如“无窗口启动 PowerShell”）而不是按程序拦截时，在其提示或日志中对上述程序选择允许。
- 不要将 `conhost.exe`、`cmd.exe`、`svchost.exe`、`WmiPrvSE.exe` 等系统程序加入允许列表，否则它们启动的所有程序都会被信任。
- 信任 PowerShell 和 sshd 后，安全软件不再检查推理端在本机运行的命令（见 [architecture.md 的“威胁模型”](architecture.md#威胁模型)）。
- 安全软件的产品、已允许的项目和日志查看方法记录在工作端的本机笔记中（见 README 的[用户文件](../README.md#用户文件)）。

## 日志与状态

均位于仓库的 `working/` 下，已被 git 忽略：

| 文件 | 内容 |
| --- | --- |
| `working/ssh-tunnel.log`、`working/ssh-tunnel.err.log` | 反向隧道输出 |
| `working/ext-tunnel.log` | 扩展隧道输出。该文件被其他进程占用时，本次启动改写 `working/ext-tunnel-<yyyyMMdd-HHmmss>.log` 并给出警告（服务日志同理） |
| `working/chrome-cdp.log` | 调试 Chrome 的启停 |
| `working/logs/<项目>/<服务>.log` | `svc-start` 启动的服务（推理端用 `work-task.sh svc-logs -Service <服务>` 查看）。v1.5.0 之前为 `working/vite.log` |
| `working/ext-<name>.log` | 扩展 `start` 命令的输出 |
| `working/.state/*.json`、`working/.state/services/<项目>/<服务>.json` | 隧道、服务等进程的 PID 与启动时间 |
| `working/.state/start-bridge.lock` | 启动锁：占用表示有一个 `start-bridge.ps1` 正在运行 |
| `working/.state/watchdog.log` | 看门狗的启动、断线与重连、活动变化和停止桥接的原因 |
| `working/.state/setup-host-elevated.log` | `setup-host.ps1 -Elevate` 提权进程的输出 |
