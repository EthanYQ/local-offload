# 设计说明

## 组件职责

| 组件 | 职责 | 不做什么 |
| --- | --- | --- |
| Windows OpenSSH Server | 接受推理端反向隧道转发的 SSH 连接 | 不启动图形程序 |
| SSH 反向隧道 | 把推理端 `127.0.0.1:2222/9222` 转发到工作端 | 不承载项目数据 |
| 扩展隧道 | 第二条反向隧道，承载用户扩展（`extension.json`）声明的端口；可单独重载 | 不碰主隧道的 2222/9222 |
| Mutagen | 每个已配对项目一个会话，两端项目目录双向同步 | 不处理端口转发 |
| 计划任务 `LocalOffload-ChromeCDP` | 在用户桌面会话中启动 Chrome | 不常驻、不自启 |
| Chrome CDP | 页面渲染、WebGL、自动化调试 | 不使用日常主力 profile |
| `run-task.ps1` | 推理端调用工作端能力的稳定入口 | 不引入自定义协议 |
| `reasoning/work-task.sh` | 推理端对 `ssh working-side … run-task.ps1` 的封装，临时命令自动 Base64，带上调用方所在的项目目录 | 不在推理端执行任何构建 |
| `reasoning/pair.sh` | 把推理端的项目目录和工作端的一个目录配对（克隆、对齐文件、登记、建会话） | 不覆盖任何一端未提交的改动 |
| `chrome-devtools-mcp` | 推理端 Claude Code 通过 `--browserUrl http://127.0.0.1:9222` 控制工作端的 Chrome | 不在推理端下载或启动浏览器 |
| `SKILL.md` | 约束推理端 Claude Code：禁止在推理端跑重负载，规定编辑→同步→验证流程 | 不包含部署步骤 |

## 数据流

1. 推理端 Claude Code 修改推理端项目目录。
2. Mutagen 把变更同步到该项目在工作端的目录（`projects[].workingPath`）。
3. 工作端的 Vite（`dev-start` 启动）热更新；Chrome（工作端桌面会话）加载 `http://127.0.0.1:5173`。
4. 推理端 Claude Code 通过 `chrome-devtools` MCP（连 `127.0.0.1:9222` 的 CDP）控制该 Chrome，执行截图、控制台检查、WebGL 验证。
5. 推理端通过 `reasoning/work-task.sh`（`ssh working-side`，即 `127.0.0.1:2222`）回连工作端的 SSH，调用 `run-task.ps1` 触发类型检查、构建、重启等任务。

## 多项目与配对

一个项目 = 推理端一个目录 + 工作端一个目录 + 一个 Mutagen 会话（会话名取工作端路径的哈希）。配置里只存这张表（`projects`）和两端的开发目录；`run-task.ps1` 按推理端调用方所在目录（`work-task.sh` 传 git 顶层目录）选项目，最长前缀匹配，所以在项目的任何子目录里调用都对。没有配对的目录不会落到某个“默认项目”上：项目任务退出 4，临时命令改在用户主目录运行，避免在错误的项目里构建或安装依赖。

配对的难点是两边可能各有不同的文件，而 Mutagen 的 `two-way-resolved` 在第一次同步时会让工作端赢下所有冲突。所以 `pair.sh` 在建会话之前先让两边文件一致：

1. 用临时索引把一端的工作区（已跟踪 + 未跟踪未忽略的文件，原始字节）记成一个以 HEAD 为父的“快照”提交，不碰真正的索引和文件。
2. 两边快照的 tree 相同就直接配对；不同时由用户选保留哪边。让步的一端先 `stash -u`，会丢的分支头留一个备份分支，再把分支 / HEAD 移到快照的父提交，用 `read-tree -u --reset` 写入快照的文件，`reset` 回 HEAD 的索引。结果：两端提交、分支、未提交改动、未跟踪文件都相同。
3. 被 git 忽略的文件（`.env` 等）不在快照里，第一次同步用 `two-way-safe`：两端都有且不同的文件报冲突而不是被覆盖；没有冲突再换成 `two-way-resolved`。

快照提交通过工作端已有的 SSH（到推理端的 `git push/fetch`）传输，与 `git-align.sh` 交换提交的方式相同。新克隆优先从 origin 拉（不占推理端的带宽），失败时从推理端仓库克隆。

## git：一份工作区，两个仓库

Mutagen 只同步文件，不同步 `.git`（两端同时写 `.git` 会损坏它）。所以两端各有一个仓库，指向同一份文件：工作端的你可以用 IDE / SourceTree 提交，推理端的 Claude 直接用 git。代价是一端移动 HEAD 后另一端的仓库落后，会把这些改动显示为“未提交”。

`reasoning/git-align.sh` 负责让两个仓库指向同一提交：

1. 两端各报告 HEAD、分支、是否有暂存改动、HEAD 最后一次移动的时间（reflog 条目的时间，而不是提交时间）。
2. 不同时，由工作端发起传输（它本来就能 SSH 到推理端）：把自己的 HEAD 推到推理端仓库的 `refs/local-offload/working/HEAD`，再取回推理端的 HEAD 到 `refs/local-offload/reasoning/HEAD`。推理端不需要能 SSH 回工作端执行 git。
3. 谁的 HEAD 是对方的祖先，谁就落后；落后一端用 `update-ref` + `symbolic-ref` + `git reset`（mixed）移动分支、HEAD 和暂存区。文件已经由 Mutagen 同步好，所以不碰工作区。
4. 不猜：历史分叉、落后一端的 HEAD 反而更晚移动过（像是有意 reset，对齐会撤销它）、要移动的一端有暂存改动，都停下来（退出 2）交给用户决定。

换行：Windows 上常见的 `core.autocrlf=true` 会把文件检出成 CRLF，同步到推理端后，推理端的 git 认为每个文件都被改过。两端仓库都设 `core.autocrlf=input`：检出不转换（两端字节相同），提交时 CRLF 转 LF。项目自己的 `.gitattributes`（例如 `*.cmd eol=crlf`）在两端照样生效，结果仍然一致。

## Session 0 与显卡隔离

Windows 服务（包括 OpenSSH Server 的 `sshd`）运行在 Session 0。Session 0 没有交互式桌面，图形驱动通常无法提供完整硬件加速，WebGL 会回退到软件渲染。

解决方式不是修改服务权限，而是让“启动 Chrome”这一动作发生在用户桌面会话：

- `setup-host.ps1` 用 `New-ScheduledTaskPrincipal -LogonType Interactive` 注册任务；
- 任务没有触发器，只能由 `schtasks /run` 按需触发；
- 动作执行 `chrome-cdp.ps1 -Action start`，Chrome 由桌面会话中的 pwsh 拉起。

如果用户未登录桌面，`schtasks /run` 会失败——这是预期行为，因为此时也不存在可用的 GPU 桌面。

## 进程边界

| 动作 | 启动方式 | 生命周期 |
| --- | --- | --- |
| 调试 Chrome | 计划任务 → `Start-Process chrome.exe` | 独立于 SSH 会话；由 `chrome-cdp.ps1 -Action stop` 清理 |
| SSH 反向隧道 | `Start-Process ssh -N` | 工作端长期运行；状态记录在 `working/.state/ssh-tunnel.json` |
| Mutagen | 常驻 daemon + session | `pause` 保留配置，`resume` 恢复；`terminate` 删除会话 |
| Vite、扩展隧道、扩展的 `start` 命令 | WMI `Win32_Process.Create` → `conhost.exe --headless` → pwsh launcher | 脱离 SSH 会话，任何会话里都不出现窗口；PID 记录在 `working/.state/*.json`，日志如 `working/vite.log` |

这些进程用 WMI 而不是普通 `Start-Process` 启动，是因为 Windows OpenSSH 会在会话结束时清理其 job object 内的子进程；WMI 创建进程挂在 `WmiPrvSE` 下，不随 SSH 会话退出。WMI 进程落在调用者的会话里：从桌面（`start-bridge.cmd`）启动时就是用户的桌面会话，所以要经 `conhost.exe --headless` 启动，才不会弹出控制台窗口。

## 引号与编码策略

推理端 shell → SSH → Windows `cmd.exe` → `pwsh` 的链路中存在多层引号解析：

- Windows OpenSSH 的默认 shell 是 `cmd.exe`，`work-task.sh` 只传两个带引号的路径和纯字母数字参数；
- 固定任务只传 `-Task <name>`，任务内容保存在工作端的 JSON 中；
- 临时命令通过 `-CommandBase64` 传入，Base64 字符集不含 shell 元字符；
- 所有入口把控制台输入/输出设为 UTF-8，子进程再显式设置一次 `[Console]::OutputEncoding`。

## 宿主机环境注意事项

- **PowerShell 必须是非打包版**：Store 版的 `pwsh.exe` 只是一个 App Execution Alias，`sshd` 在 Session 0 下通过它启动会得到 `Access is denied` / `The system cannot execute the specified program`。应使用 MSI 版或便携版，并把目录放到机器级 PATH 前部。`reasoning/work-task.sh` 使用 `reasoning.env` 里的 `pwsh.exe` 绝对路径调用；手写 `ssh … pwsh …` 时 `cmd.exe` 才会按该 PATH 解析 `pwsh.exe`。
- **机器级 PATH 与 sshd**：修改 Machine PATH 后需重启 `sshd` 服务，服务派生出的会话才会继承新 PATH。
- **sshd 服务可能只剩二进制**：Windows 可选功能或 MSI 的收尾/回滚可能移除服务注册。`setup-host.ps1 -Install` 会在缺少 `install-sshd.ps1` 时用 `sc.exe create` 重建 `sshd` 服务。
- **Mutagen 不在 winget**：安装脚本从 GitHub Releases 下载 zip；API 限流时回退到固定版本 v0.18.1。
- **防火墙**：反向隧道只需要回环访问，默认不创建 22 入站规则；`-OpenFirewall` 才显式开放。

## 幂等性

- `setup-host.ps1`：重复注册计划任务（`-Force`）、重复设置服务启动类型、重复检查 ACL。
- `chrome-cdp.ps1 start`：先探测 `/json/version`，已健康则直接返回。
- `start-bridge.ps1`：复用已存在的 Mutagen 会话；检测已运行的隧道 PID；重复运行不会叠加进程。
- `stop-bridge.ps1`：按状态文件和命令行标记定位，找不到时报告而非误杀。
- `reasoning/setup-ssh-alias.sh`：`~/.ssh/config` 中只维护带标记的托管块，内容相同时不写盘。
- `reasoning/setup-mcp.sh`：已安装则不重装，MCP 条目与期望一致时不改动，不一致才替换。
- `reasoning/verify-bridge.sh`：只读检查，Mutagen 探针文件在退出时清理。
- `working/init-config.ps1`：只改传入的字段，内容不变时不写盘。
- `working/probe.ps1`、`reasoning/probe.sh`、`working/handoff.ps1`：只读。

## 部署流程的设计原则

部署由 agent 按 `references/deploy-working.md` / `deploy-reasoning.md` 分阶段执行，几条原则贯穿所有脚本：

- **先探测，后计划，再执行。** 每个阶段先跑只读 probe，只做失败项对应的步骤，做完再 probe 一次确认。probe 每项给出 `fix:` 命令，agent 不需要自己猜修复办法。
- **幂等即可恢复。** 每个脚本都能重复运行；中途失败时修复原因后重跑同一步，不需要回滚，也不需要记住做到了哪一步。
- **无人值守。** 每个需要输入的地方都有非交互入口：`init-config.ps1` 代替 `Read-Host`，`setup-host.ps1 -Elevate` 代替“请以管理员身份运行”，`handoff.ps1 -Format env` 通过 SSH 写推理端配置（不经过 bash/cmd 引号），`setup-ssh-alias.sh --yes` 不暂停，`--print-pubkey` 让工作端直接取得推理端公钥。
- **有界等待。** 所有网络调用都有超时：`probe.ps1` 的 SSH 调用读到结束标记就返回，超时即结束进程；一次性 `ssh` 都带 `BatchMode=yes`。
- **只有人能做的事交给人，并且一次说清楚：** UAC 确认、首次输入推理端密码、在推理端登录 Claude Code、Claude Code 重启以加载 MCP。

## 状态：只存输入，不存健康度

| 存什么 | 在哪里 | 原因 |
| --- | --- | --- |
| 输入（主机、路径、端口） | 工作端 `working/config.local.json`；推理端 `~/.config/local-offload/reasoning.env` | 无法探测出来，必须记住 |
| 本机笔记（工具位置、安全软件、遇到过的问题、用户的决定） | 工作端 `%USERPROFILE%\.local-offload\notes.md`；推理端 `~/.config/local-offload/notes.md` | 只对这一台机器成立，不进仓库；由用户和 agent 维护 |
| 进程身份（隧道、Vite 的 PID 与启动时间） | `working/.state/*.json` | 用来安全地停止自己启动的进程，不误杀 |
| 健康度（隧道通不通、MCP 是否可用、同步是否正常） | **不存** | 隧道随时会断，缓存的结论会误导 agent；probe 只要几秒，每次现查 |
| 本机是哪一端 | **不存** | 由操作系统决定（Windows = 工作端，Linux = 推理端），SKILL.md 开头即判断 |
| 部署进度 | **不存** | 每个阶段由 probe 判断是否已完成；重新开始等价于从第一个失败项继续 |

## 配置的两处来源

端口与路径分别存在两台机器上，修改时需要两边一致：

| 值 | 工作端 `working/config.local.json` | 推理端 `~/.config/local-offload/reasoning.env` |
| --- | --- | --- |
| 回连 SSH 端口 | `sshReversePort`（默认 2222） | `WORK_SSH_PORT`（`setup-ssh-alias.sh --port`） |
| CDP 端口 | `cdpPort`（默认 9222） | `CDP_PORT`（直接编辑 `reasoning.env`） |
| Vite 端口 | `devServerPort`（默认 5173） | `DEV_SERVER_PORT`（同上） |
| 开发目录 | `workingDevRoot`、`reasoningDevRoot` | 不需要 |
| 已配对的项目 | `projects[]`（`name`、`workingPath`、`reasoningPath`，可选 `devServerPort`、`tasks`），由 `pair.sh` 维护 | 不需要：项目按调用方所在目录选 |
| 默认项目（在项目目录之外运行脚本时） | 第一个项目 | `REASONING_PROJECT`、`WORK_PROJECT`（`--reasoning-project`、`--working-project`） |
