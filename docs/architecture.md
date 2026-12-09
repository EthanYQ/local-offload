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
| `reasoning/pair.sh` | 将推理端项目目录与工作端目录配对：克隆、对齐文件、登记、创建会话 | 覆盖任一端未提交的改动 |
| `chrome-devtools-mcp` | 推理端 Claude Code 通过 `--browserUrl http://127.0.0.1:9222` 控制工作端的 Chrome | 在推理端下载或启动浏览器 |
| `SKILL.md` | 约束推理端 Claude Code：禁止在推理端运行重负载，规定编辑→同步→验证流程 | 部署步骤 |

## 数据流

1. 推理端 Claude Code 修改推理端的项目目录。
2. Mutagen 将改动同步到工作端的项目目录（`projects[].workingPath`）。
3. 工作端的 Vite（由 `dev-start` 启动）热更新；工作端桌面会话中的 Chrome 加载 `http://127.0.0.1:5173`。
4. 推理端 Claude Code 通过 `chrome-devtools` MCP（连接 `127.0.0.1:9222` 的 CDP）控制该 Chrome：截图、检查控制台、验证 WebGL。
5. 推理端通过 `reasoning/work-task.sh`（`ssh working-side`，即 `127.0.0.1:2222`）调用工作端的 `run-task.ps1`，执行类型检查、构建、重启等任务。

## 多项目与配对

一个项目由推理端目录、工作端目录和一个 Mutagen 会话（名称取自工作端路径的哈希）组成。配置只保存项目列表（`projects`）和两端的开发目录。

- `run-task.ps1` 按调用方所在目录选择项目（`work-task.sh` 传入 git 顶层目录），采用最长前缀匹配，因此在项目的任意子目录中调用都有效。
- 未配对的目录不会回退到默认项目：项目任务退出码为 4，临时命令在用户主目录中运行，避免在错误的项目中构建或安装依赖。

Mutagen 的 `two-way-resolved` 模式在首次同步时以工作端为准解决所有冲突，因此 `pair.sh` 在创建会话前先使两端文件一致：

1. 用临时索引将一端的工作区（已跟踪文件和未被忽略的未跟踪文件，原始字节）记录为以 HEAD 为父的快照提交，不改动真实的索引和文件。
2. 两端快照的 tree 相同时直接配对；不同时由用户选择保留哪一端。被覆盖的一端先执行 `stash -u`，为可能丢失的分支提交创建备份分支，再将分支和 HEAD 移到快照的父提交，用 `read-tree -u --reset` 写入快照文件，并将索引重置为 HEAD。完成后两端的提交、分支、未提交改动和未跟踪文件完全相同。
3. 被 git 忽略的文件（如 `.env`）不在快照中。首次同步使用 `two-way-safe`：两端都存在且内容不同的文件报告为冲突，而不是被覆盖；无冲突后切换为 `two-way-resolved`。

快照提交通过工作端到推理端的 SSH（`git push/fetch`）传输，与 `git-align.sh` 交换提交的方式相同。新克隆优先从 origin 获取，失败时从推理端仓库克隆。

## git：一份工作区，两个仓库

Mutagen 只同步文件，不同步 `.git`（两端同时写入会损坏仓库）。因此两端各有一个仓库，指向同一份文件：用户可在工作端用 IDE 或 SourceTree 提交，Claude 在推理端直接使用 git。一端移动 HEAD 后，另一端的仓库落后，并将这些改动显示为未提交。

`reasoning/git-align.sh` 使两个仓库指向同一提交：

1. 两端分别报告 HEAD、分支、是否有暂存改动，以及 HEAD 最后一次移动的时间（取 reflog 条目时间，而非提交时间）。
2. HEAD 不同时，由工作端发起传输：将本端 HEAD 推送到推理端仓库的 `refs/local-offload/working/HEAD`，并将推理端 HEAD 取回到 `refs/local-offload/reasoning/HEAD`。推理端无需 SSH 回工作端执行 git。
3. HEAD 是对方祖先的一端为落后端。落后端用 `update-ref`、`symbolic-ref` 和 `git reset`（mixed）移动分支、HEAD 和暂存区；文件已由 Mutagen 同步，工作区不变。
4. 以下情况停止并以退出码 2 交由用户决定：历史分叉；落后端的 HEAD 移动时间更晚（可能是有意的 reset，对齐会撤销它）；待移动的一端有暂存改动。

换行：Windows 上常见的 `core.autocrlf=true` 以 CRLF 检出文件，同步到推理端后，推理端的 git 会把每个文件视为已修改。两端仓库均设置 `core.autocrlf=input`：检出时不转换（两端字节一致），提交时 CRLF 转为 LF。项目自身的 `.gitattributes`（如 `*.cmd eol=crlf`）在两端同样生效，结果一致。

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
| Vite、扩展隧道、扩展的 `start` 命令 | WMI `Win32_Process.Create` → `conhost.exe --headless` → pwsh 启动脚本 | 独立于 SSH 会话，在任何会话中都不显示窗口；PID 记录在 `working/.state/*.json`，日志如 `working/vite.log` |

- Windows OpenSSH 在会话结束时会结束其 job object 中的子进程。WMI 创建的进程挂在 `WmiPrvSE` 下，不随 SSH 会话退出。
- WMI 进程运行在调用者的会话中。从桌面（`start-bridge.cmd`）启动时即为用户桌面会话，因此经 `conhost.exe --headless` 启动，避免显示控制台窗口。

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
- `start-bridge.ps1`：复用已有的 Mutagen 会话，检测已运行的隧道 PID，重复运行不会产生重复进程。
- `stop-bridge.ps1`：按状态文件和命令行标记定位进程；找不到时只报告，不结束无关进程。
- `reasoning/setup-ssh-alias.sh`：只维护 `~/.ssh/config` 中带标记的托管块，内容相同时不写入。
- `reasoning/setup-claude.sh`：已安装时不重复安装；MCP 条目与预期一致时不修改，不一致时替换；`~/.claude/settings.json` 中只替换带 `#local-offload` 标记的 hook 条目，内容不变时不写入。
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
| 输入（主机、路径、端口） | 工作端 `working/config.local.json`；推理端 `~/.config/local-offload/reasoning.env` | 无法通过探测获得 |
| 本机笔记（工具位置、安全软件、已知问题、用户的决定） | 工作端 `%USERPROFILE%\.local-offload\notes.md`；推理端 `~/.config/local-offload/notes.md` | 仅对该机器成立，不纳入仓库；由用户和 agent 维护 |
| 进程身份（隧道、Vite 的 PID 与启动时间） | `working/.state/*.json` | 用于安全地结束自己启动的进程 |
| 健康状况（隧道、MCP、同步是否正常） | **不保存** | 隧道随时可能断开，缓存的结论会误导 agent；探针只需数秒，每次实时检查 |
| 本机角色 | **不保存** | 由操作系统决定（Windows 为工作端，Linux 为推理端），在 SKILL.md 开头判断 |
| 部署进度 | **不保存** | 每个阶段由探针判断是否完成；重新开始即从第一个失败项继续 |

## 配置的两处来源

端口与路径分别保存在两台机器上，修改时需保持一致：

| 值 | 工作端 `working/config.local.json` | 推理端 `~/.config/local-offload/reasoning.env` |
| --- | --- | --- |
| 回连 SSH 端口 | `sshReversePort`（默认 2222） | `WORK_SSH_PORT`（`setup-ssh-alias.sh --port`） |
| CDP 端口 | `cdpPort`（默认 9222） | `CDP_PORT`（直接编辑 `reasoning.env`） |
| Vite 端口 | `devServerPort`（默认 5173） | `DEV_SERVER_PORT`（同上） |
| 开发目录 | `workingDevRoot`、`reasoningDevRoot` | 不需要 |
| 已配对的项目 | `projects[]`（`name`、`workingPath`、`reasoningPath`，可选 `devServerPort`、`tasks`），由 `pair.sh` 维护 | 不需要：按调用方所在目录选择项目 |
| 默认项目（在项目目录外运行脚本时） | 第一个项目 | `REASONING_PROJECT`、`WORK_PROJECT`（`--reasoning-project`、`--working-project`） |
