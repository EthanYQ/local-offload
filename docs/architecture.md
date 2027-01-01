# 设计说明

## 组件职责

| 组件 | 职责 | 不负责 |
| --- | --- | --- |
| Windows OpenSSH Server | 接受经反向隧道转发的 SSH 连接 | 启动图形程序 |
| SSH 反向隧道 | 将推理端 `127.0.0.1:2222/9222` 转发到工作端 | 传输项目数据 |
| 扩展隧道 | 第二条反向隧道，转发扩展（`extension.json`）声明的端口；可单独重载 | 主隧道的 2222/9222 |
| Mutagen | 每个已配对项目一个会话，双向同步两端项目目录 | 端口转发 |
| 计划任务 `LocalOffload-ChromeCDP` | 在用户桌面会话中启动 Chrome | 常驻或开机自启 |
| Chrome CDP | 页面渲染、WebGL、自动化调试 | 使用日常 Chrome 的 profile |
| `run-task.ps1` | 推理端调用工作端功能的统一入口 | 自定义协议 |
| `reasoning/work-task.sh` | 封装 `ssh working-side … run-task.ps1`：临时命令以 Base64 传输，并附带调用方所在的项目目录 | 在推理端执行构建 |
| `reasoning/pair.sh` | 将推理端项目目录与工作端目录配对：准备空的工作端目录（原内容移到备份目录）、登记、创建会话 | 删除任何一端的内容 |
| `chrome-devtools-mcp` | 推理端的 agent 通过 `--browserUrl http://127.0.0.1:9222` 控制工作端的 Chrome | 在推理端下载或启动浏览器 |
| `SKILL.md` | 约束推理端的 agent：禁止在推理端运行重负载，规定编辑→同步→验证流程 | 部署步骤 |

## 数据流

1. 推理端的 agent 修改推理端的项目目录。
2. Mutagen 将改动同步到工作端的项目目录（`projects[].workingPath`）。
3. 工作端的服务（Vite 等，由 `svc-start` 启动，各项目可同时运行）热更新；工作端桌面会话中的 Chrome 加载 `http://127.0.0.1:<端口>`。浏览器打开某个服务的端口时，推理端的 `guard-chrome` hook 按需启动该服务。
4. 推理端的 agent 通过 `chrome-devtools` MCP（连接 `127.0.0.1:9222` 的 CDP）控制该 Chrome：截图、检查控制台、验证 WebGL。
5. 推理端通过 `reasoning/work-task.sh`（`ssh working-side`，即 `127.0.0.1:2222`）调用工作端的 `run-task.ps1`，执行类型检查、构建、重启等任务。

## 多项目与配对

一个项目由推理端目录、工作端目录和一个 Mutagen 会话（名称取自工作端路径的哈希）组成。配置只保存项目列表（`projects`）和两端的开发目录。

- `run-task.ps1` 按调用方所在目录选择项目（`work-task.sh` 传入 git 顶层目录），采用最长前缀匹配，因此在项目的任意子目录中调用都有效。
- 未配对的目录不会回退到默认项目：项目任务退出码为 4，临时命令在用户主目录中运行，避免在错误的项目中构建或安装依赖。

配对（`pair.sh`）只做三件事：工作端的 `project-prepare` 在镜像根目录（`mirrorRoot`，默认 `<workingDevRoot>\local-offload-mirror`）中准备一个空目录（原有内容整体移到同级的 `<目录>.local-offload-bak-<yyyyMMdd-HHmmss>`，不删除任何内容），`project-add` 登记项目，再创建 Mutagen 会话。工作端目录起始为空，首次同步由推理端填充。首次同步使用 `two-way-safe`：两端都存在且内容不同的文件报告为冲突，而不是被覆盖；无冲突后切换为 `two-way-resolved`。

## git：只在推理端

Mutagen 不同步 `.git`。项目的 git 仓库只在推理端，工作端目录是构建镜像，没有 `.git`。这样不存在两个仓库指向同一份文件的问题，也不需要对齐提交或统一换行设置。用户通过 VS Code Remote-SSH 查看和编辑推理端的文件。

早期版本配对的项目在工作端目录中仍有 `.git`：`probe.sh` 以 `working-git` 警告报告，`project-detach-git` 把它移到 `%USERPROFILE%\.local-offload\git-backups\`（同步目录之外）。

### 构建时读取 git 的工具

工作端没有 git 仓库，构建时读取 git 的工具找不到仓库：

- husky：在工作端设置环境变量 `HUSKY=0` 跳过安装钩子（例如配置任务写成 `$env:HUSKY='0'; npm install`）。
- `git describe` 等版本号：在推理端读取，通过环境变量传给构建（例如 `work-task.sh --cmd '$env:APP_VERSION="1.2.3"; npm run build'`），构建脚本优先读取该变量。

## Session 0 与显卡隔离

Windows 服务（包括 OpenSSH Server 的 `sshd`）运行在 Session 0。Session 0 没有交互式桌面，图形驱动通常无法提供完整的硬件加速，WebGL 会回退到软件渲染。

因此 Chrome 不由 SSH 会话直接启动，而是在用户桌面会话中启动：

- `setup-host.ps1` 用 `New-ScheduledTaskPrincipal -LogonType Interactive` 注册计划任务；
- 任务没有触发器，只由 `schtasks /run` 按需启动；
- 任务执行 `chrome-cdp.ps1 -Action start`，由桌面会话中的 pwsh 启动 Chrome。

用户未登录桌面时 `schtasks /run` 会失败。这是预期行为：此时没有可用于 GPU 渲染的桌面会话。

## 进程边界

| 进程 | 启动方式 | 生命周期 |
| --- | --- | --- |
| 调试 Chrome | 计划任务 → `Start-Process chrome.exe` | 独立于 SSH 会话；由 `chrome-cdp.ps1 -Action stop` 结束 |
| SSH 反向隧道 | `Start-Process ssh -N` | 在工作端长期运行；状态记录在 `working/.state/ssh-tunnel.json` |
| Mutagen | 常驻 daemon 与会话 | `pause` 保留配置，`resume` 恢复，`terminate` 删除会话 |
| 服务（Vite 等）、扩展隧道、扩展的 `start` 命令、看门狗 | WMI `Win32_Process.Create` → `conhost.exe --headless` → pwsh 启动脚本 | 独立于 SSH 会话，在任何会话中都不显示窗口；PID 记录在 `working/.state/*.json`，日志如 `working/logs/<项目>/<服务>.log` |

- Windows OpenSSH 在会话结束时会结束其 job object 中的子进程。WMI 创建的进程挂在 `WmiPrvSE` 下，不随 SSH 会话退出。
- WMI 进程运行在调用者的会话中。从桌面（`start-bridge.cmd`）启动时即为用户桌面会话，因此经 `conhost.exe --headless` 启动，避免显示控制台窗口。

## 更新后重启桥接

桥接中的常驻进程（主隧道、看门狗、扩展隧道）在启动时加载代码，更新副本后仍运行旧代码。`start-bridge.ps1` 启动主隧道时，把 `start-bridge.ps1`、`bridge-watchdog.ps1`、`common.ps1` 的哈希记入 `working\.state\bridge.json`；哈希与副本不同即为过期（`bridge-restart -IfStale`）。

- 重启在桌面会话中进行：计划任务 `LocalOffload-BridgeRestart` 运行 `bridge-restart.ps1`。它不属于任何 SSH 会话，主隧道停止时不受影响。
- 主隧道承载推理端的全部 SSH 调用。重启前先建立救援隧道（`rescueReversePort` → 工作端 22），推理端在主隧道恢复前经它查看进度、读取日志、处理失败。救援隧道的远端命令在推理端上等待，到时自动结束；重启成功后，推理端创建 `~/.cache/local-offload/rescue-end` 使它提前结束。救援隧道建立不了时不重启。
- 项目的 Mutagen 会话不经过隧道，重启时保持运行（`stop-bridge.ps1 -KeepSync`）；调试 Chrome 也不停止。
- 隧道的 `ssh.exe` 以 `CREATE_NO_WINDOW` 启动（`start-bridge.ps1 -Headless`）：没有窗口，不抢焦点；也不挂在计划任务的控制台上，计划任务随之结束。

## 引号与编码

推理端 shell → SSH → Windows `cmd.exe` → `pwsh` 的链路中有多层引号解析：

- Windows OpenSSH 的默认 shell 是 `cmd.exe`；`work-task.sh` 只传递两个带引号的路径和纯字母数字参数。
- 固定任务只传递 `-Task <name>`，任务内容保存在工作端的 JSON 中。
- 临时命令通过 `-CommandBase64` 传入；Base64 字符集不含 shell 元字符。
- 所有入口将控制台输入输出设为 UTF-8，子进程再显式设置 `[Console]::OutputEncoding`。

## 工作端环境要求

- **PowerShell 不能是 Store 版**：Store 版的 `pwsh.exe` 是 App Execution Alias，`sshd` 在 Session 0 中执行它会得到 `Access is denied` 或 `The system cannot execute the specified program`。应使用 MSI 版或便携版，并将目录加到机器级 PATH 前部。`reasoning/work-task.sh` 使用 `reasoning.env` 中 `pwsh.exe` 的绝对路径；手动执行 `ssh … pwsh …` 时，`cmd.exe` 按该 PATH 解析 `pwsh.exe`。
- **机器级 PATH 与 sshd**：修改机器级 PATH 后需重启 `sshd`，新会话才会继承新 PATH。
- **sshd 服务注册可能丢失**：Windows 可选功能或 MSI 的收尾、回滚可能删除服务注册而保留二进制文件。缺少 `install-sshd.ps1` 时，`setup-host.ps1 -Install` 用 `sc.exe create` 重建 `sshd` 服务。
- **Mutagen 不在 winget 中**：安装脚本从 GitHub Releases 下载 zip；API 限流时回退到固定版本 v0.18.1。
- **防火墙**：反向隧道只使用回环地址，默认不创建 22 端口入站规则；仅 `-OpenFirewall` 显式开放。

## 幂等性

- `setup-host.ps1`：重复注册计划任务（`-Force`）、设置服务启动类型、检查 ACL。
- `chrome-cdp.ps1 start`：先探测 `/json/version`，已正常运行时直接返回。
- `start-bridge.ps1`：全局，不涉及任何项目；只启动 Mutagen 守护进程，验证已运行的隧道，只在它不通时重建；以锁文件串行运行，重复运行不会产生重复进程。项目的 Mutagen 会话由推理端的项目初始化（`pair.sh --init`）创建或恢复。
- `stop-bridge.ps1`：按状态文件和命令行标记定位进程；找不到时只报告，不结束无关进程。
- `setup-host.ps1 -AuthorizedKeyPath`：同一公钥只保留原有行并就地加上 `restrict`，已有 `restrict` 时不写文件。
- `reasoning/setup-ssh-alias.sh`：只维护 `~/.ssh/config` 中带标记的托管块，内容相同时不写入。
- `reasoning/setup-claude.sh`：已安装时不重复安装；MCP 条目与预期一致时不修改，不一致时替换；`~/.claude/settings.json` 中只替换带 `#local-offload` 标记的 hook 条目，内容不变时不写入；插件 `local-offload-worktrees` 已安装或被用户禁用时不改动。
- `reasoning/verify-bridge.sh`：只读检查，退出时清理 Mutagen 探针文件。
- `working/init-config.ps1`：只修改传入的字段，内容不变时不写入。
- `working/probe.ps1`、`reasoning/probe.sh`、`working/handoff.ps1`：只读。

## 部署流程

部署由 agent 按 `references/deploy-working.md` 和 `deploy-reasoning.md` 分阶段执行，遵循以下原则：

- **探测、计划、执行。** 每个阶段先运行只读探针，只执行失败项对应的步骤，完成后再次探测确认。探针为每项给出 `fix:` 命令，agent 无需推测修复方法。
- **幂等即可恢复。** 每个脚本都可重复运行；中途失败时，修复原因后重新运行同一步骤，无需回滚或记录进度。
- **无需交互。** 每个需要输入的步骤都有非交互方式：`init-config.ps1` 代替 `Read-Host`，`setup-host.ps1 -Elevate` 代替手动以管理员身份运行，`handoff.ps1 -Format env` 经 SSH 写入推理端配置（不经过 bash 或 cmd 的引号解析），`setup-ssh-alias.sh --yes` 不暂停，`--print-pubkey` 使工作端直接获取推理端公钥。
- **等待有上限。** 所有网络调用都有超时：`probe.ps1` 的 SSH 调用读到结束标记即返回，超时后结束进程；一次性 `ssh` 调用均使用 `BatchMode=yes`。
- **仅人工步骤交给用户，并一次说明：** UAC 确认、首次输入推理端密码、在推理端登录 Claude Code、重启 Claude Code 以加载 MCP。

## 状态：只保存输入，不保存健康状况

| 内容 | 位置 | 原因 |
| --- | --- | --- |
| 输入（主机、路径、端口） | 两端的配置文件（见 README 的[用户文件](../README.md#用户文件)） | 无法通过探测获得 |
| 本机笔记（工具位置、安全软件、已知问题、用户的决定） | 两端的本机笔记（同上） | 仅对该机器成立，不纳入仓库；由用户和 agent 维护 |
| 进程身份（隧道、Vite 的 PID 与启动时间） | `working/.state/*.json` | 用于安全地结束自己启动的进程 |
| 健康状况（隧道、MCP、同步是否正常） | **不保存** | 隧道随时可能断开，缓存的结论会误导 agent；探针只需数秒，每次实时检查 |
| 本机角色 | **不保存** | 由操作系统决定（Windows 为工作端，Linux 为推理端），在 SKILL.md 开头判断 |
| 部署进度 | **不保存** | 每个阶段由探针判断是否完成；重新开始即从第一个失败项继续 |

## 配置的两处来源

端口与路径分别保存在两台机器上，修改时需保持一致。各字段的默认值见 [setup-working-side.md 第 2 节](setup-working-side.md#2-配置workingconfiglocaljson)。

| 值 | 工作端 `working/config.local.json` | 推理端 `~/.config/local-offload/reasoning.env` |
| --- | --- | --- |
| 回连 SSH 端口 | `sshReversePort` | `WORK_SSH_PORT`（`setup-ssh-alias.sh --port`） |
| CDP 端口 | `cdpPort` | `CDP_PORT`（直接编辑 `reasoning.env`） |
| Vite（`dev` 服务）端口 | `devServerPort` | `DEV_SERVER_PORT`（同上） |
| 开发目录 | `workingDevRoot`、`reasoningDevRoot` | 不需要 |
| 交付目录（`deliver.sh`） | 不需要 | `WORK_DELIVER_DIR`（直接编辑 `reasoning.env`；默认工作端 `%USERPROFILE%\Downloads`） |
| 已配对的项目 | `projects[]`（`name`、`workingPath`、`reasoningPath`，可选 `devServerPort`、`tasks`、`services`），由 `pair.sh` 维护 | 不需要：按调用方所在目录选择项目 |
| 默认项目（在项目目录外运行脚本时） | 第一个项目 | `REASONING_PROJECT`、`WORK_PROJECT`（`--reasoning-project`、`--working-project`） |

## 威胁模型

**信任边界。** 控制推理端的人（推理端账户、其连接工作端的 SSH 私钥、在推理端运行的 agent）可以在工作端以桥接用户（推理端登录工作端所用的 Windows 账户）的身份运行任意命令；该账户是管理员时，命令同样具有管理员权限。这包括写入项目文件（经 Mutagen 同步，之后由 `npm` 脚本在工作端执行），以及通过 CDP 操作调试 Chrome。推理端 `127.0.0.1` 上的 CDP 端口和扩展端口没有认证，推理端的任何本机用户都能连接。反方向上，工作端保存着登录推理端的密钥（隧道和 Mutagen 使用）。

**保护推理端。** 推理端是这套环境中最需要保护的机器：

- SSH 只允许密钥登录，及时安装系统更新；
- sshd 使用较短的保活时限（例如 `ClientAliveInterval 30`、`ClientAliveCountMax 3`），断开的工作端留下的隧道监听很快关闭；
- 不与他人共用推理端账户，也不在推理端运行不受信任的多用户服务。

**降低影响。**

- 尽可能让桥接使用标准（非管理员）Windows 账户。
- `setup-host.ps1 -AuthorizedKeyPath` 以 `restrict` 授权推理端公钥：该密钥不能转发端口、agent 或 X11，也不能分配 pty；命令、`scp` 和 `sftp` 不受影响。`restrict` 不限制可运行的命令。之前版本授权的公钥需按 [CHANGELOG](../CHANGELOG.md) 的升级步骤重新授权。
- 不使用时关闭隧道：运行 `stop-bridge.cmd`（桌面 “local-offload bridge (stop)”），或设置 `tunnelIdleHours`，让桥接在空闲后自动停止（默认 `0`，关闭）。空闲判断统计推理端的 SSH 会话、CDP 客户端和扩展客户端（到扩展工作端端口的连接）：推理端的 SSH 连接复用（`ControlPersist`，30 分钟）在最后一次调用后仍保持会话，保持连接的 CDP 客户端（例如仍在运行、已连接过调试 Chrome 的浏览器 MCP）也算作活动，因此空闲计时可能晚于预期开始；每次调用才建立连接的扩展只在连接打开时算作活动。见 [setup-working-side.md 第 4 节](setup-working-side.md#4-启动与停止)。
- 调试 Chrome 使用独立的 profile（`chromeProfileDir`），不要在其中登录个人账户。
- sshd 只监听回环地址：Windows 的 sshd 默认监听所有网卡、允许密码登录，OpenSSH 安装程序通常还会自行添加 22 端口入站防火墙规则（如 `OpenSSH-Server-In-TCP`），因此局域网内的其他主机可能连接到工作端的 sshd。桥接只需要 `127.0.0.1` 上的 sshd。`setup-host.ps1 -Install` 和 `-SshdLoopbackOnly` 在 `sshd_config` 中设置 `ListenAddress 127.0.0.1`；带 `-OpenFirewall` 时不设置。脚本不修改 `PasswordAuthentication` 和安装程序添加的入站规则。
- 推理端的 Claude Code 会话在 pasta 网络命名空间中运行（`reasoning/pasta-netns.sh`）：会话中的 `ss` 和 `/proc/net/tcp` 只显示会话自己的连接，环境变量 `SSH_CLIENT` 和 `SSH_CONNECTION` 被清除，避免用户的 IP 地址进入 agent 的上下文。这不是安全边界：会话以同一用户身份运行，可以读取该用户的文件，也可以访问网络和推理端 `127.0.0.1` 上的端口。

**数据流。** 项目文件、命令输出、截图和控制台消息会到达推理端，并经 agent 发送给模型提供方。只对允许离开工作站的代码使用桥接。

**桥接不做的事。**

- 不为隧道开放入站端口：隧道由工作端向外建立，只监听推理端的 `127.0.0.1`；`setup-host.ps1` 仅在 `-OpenFirewall` 时创建 22 端口入站规则。OpenSSH 安装程序自己添加的入站规则不受桥接控制，见上文“sshd 只监听回环地址”。
- 只转发列出的端口：`sshReversePort` → 工作端 22、`cdpPort`，以及扩展在 `extension.json` 中声明的端口。
- 只结束自己的残留会话：建立隧道前，工作端经自己的 SSH 登录运行 `reasoning/clear-stale-listeners.sh`，它只结束同时满足以下条件的进程：属于同一用户的 sshd 会话进程、监听 `127.0.0.1:<待转发端口>`、其 SSH 连接的对端 IP 与调用方相同、不是调用方自己的会话或其上级进程。其他监听者保持不变并被报告。被结束的也可能是本工作站一条仍在运行、但没有状态文件的隧道（例如非提升的启动看不到的、经 SSH 启动的隧道）；它在工作端的 `ssh.exe` 随之退出。
- 工作端脚本运行时可能被本机安全软件误报为恶意程序；用户可能需要按 [setup-working-side.md 第 7 节](setup-working-side.md#7-安全软件) 将其加入允许列表。
