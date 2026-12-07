# LocalOffload

让**远程 2C2G Linux 上的 Claude Code** 借用**本地 Windows 主机的独立显卡与算力**。

本项目只复用成熟组件，不自建代理网关：

- Windows OpenSSH Server：远程端 SSH 回连本机
- SSH 反向隧道：把本机 22 / 9222 映射到远程 `127.0.0.1`
- Mutagen：本地项目与远程项目双向实时同步
- Chrome CDP：用本机独显跑 WebGL / 页面调试
- Windows 计划任务：绕开 Session 0 显卡隔离，让 Chrome 在真实桌面会话中启动

> 本地敏感信息（远程地址、本地绝对路径）只写入 `local/config.local.json`，该文件已被 `.gitignore` 忽略。仓库内只保留脱敏模板 `local/config.example.json`。

## 架构

```text
┌─────────────────────────── 本地 Windows（独显 / Chrome / Vite） ───────────────────────────┐
│                                                                                          │
│  Mutagen  ◀──── 双向实时同步 ────▶  localProjectPath                                        │
│     ▲                                                                                    │
│     │ ssh                                                                                │
│  ┌──┴──────────────────────────────────────────────────────────────────────────────────┐  │
│  │  start-bridge.ps1                                                                  │  │
│  │    ├─ Mutagen session: two-way-resolved                                            │  │
│  │    └─ ssh -N -R 127.0.0.1:2222:127.0.0.1:22 -R 127.0.0.1:9222:127.0.0.1:9222 ...   │  │
│  └──┬──────────────────────────────────────────────────────────────────────────────────┘  │
│     │                                                                                    │
│  OpenSSH Server :22          Chrome CDP :9222（独立 profile，桌面会话，GPU 加速）           │
│  Vite dev server :5173                                                                   │
└─────┼────────────────────────────────────────────────────────────────────────────────────┘
      │ SSH 反向隧道（由本地主动连出）
┌─────┼──────────────────────────── 远程 Linux 2C2G ────────────────────────────────────────┐
│     ▼                                                                                    │
│  127.0.0.1:2222 ──▶ 本地 22     （远程 Claude Code 用 ssh -p 2222 回连 Windows）            │
│  127.0.0.1:9222 ──▶ 本地 9222   （远程通过 CDP 控制本地独显 Chrome）                        │
│                                                                                          │
│  远程项目目录 ◀──── Mutagen 同步 ──── 本地项目目录                                           │
└──────────────────────────────────────────────────────────────────────────────────────────┘
```

端口说明：

| 端口 | 位置 | 用途 |
| --- | --- | --- |
| 22 | 本地 Windows | OpenSSH Server，供反向隧道转发 |
| 2222 | 远程 `127.0.0.1` | 指向本地 22，只绑定回环地址 |
| 9222 | 本地 / 远程 `127.0.0.1` | Chrome DevTools Protocol |
| 5173 | 本地 Windows | Vite dev server（由本地 Chrome 访问，不改写远程等价配置） |

## 目录

```text
local/
  common.ps1          共享函数（配置、CDP、进程树、状态文件）
  config.example.json 脱敏配置模板
  config.local.json   本机真实配置（gitignored）
  setup-host.ps1      宿主初始化 / 依赖安装 / 计划任务注册
  chrome-cdp.ps1      独立调试 Chrome 的 start/stop/restart/status
  run-task.ps1        远程统一调用入口（内置任务 + tasks 表 + Base64）
  start-bridge.ps1    Mutagen + SSH 反向隧道 + 可选 Chrome
  stop-bridge.ps1     清理隧道 / 暂停同步 / 可选停止 Chrome
remote/               远程 Linux 端（后续实现）
references/           设计说明与排障资料
```

## 快速开始

### 1. 初始化宿主

```powershell
pwsh -NoProfile -File .\local\setup-host.ps1
```

脚本会检测 `pwsh`、OpenSSH Server、Mutagen、Chrome，并注册计划任务 `LocalOffload-ChromeCDP`。缺失组件可自动安装（需要管理员权限）：

```powershell
pwsh -NoProfile -File .\local\setup-host.ps1 -Install
```

> OpenSSH Server 安装后需要管理员权限。安装优先走 winget 的官方 MSI；DISM 可选功能在部分机器上会长时间卡在 CBS。
> Mutagen 不在 winget 中，`-Install` 会从 GitHub Releases 下载最新的 `mutagen_windows_amd64` 压缩包到 `%LOCALAPPDATA%\Mutagen\bin` 并加入用户 PATH。如需装到 D 盘：
>
> ```powershell
> pwsh -NoProfile -File .\local\setup-host.ps1 -Install -MutagenInstallDir 'C:\Tools\Mutagen'
> ```
>
> **PowerShell 7 必须是可被服务会话直接执行的版本。** 如果 `pwsh` 来自 Microsoft Store，它的 App Execution Alias 在 `sshd`（Session 0）下会报 `Access is denied`。请使用 MSI 版或便携版，并把安装目录放到**机器级 PATH 前部**；`setup-host.ps1` 会检测并提示。
>
> 反向隧道只访问本机回环地址，`setup-host.ps1` 默认不额外开放 22 入站。如需局域网 SSH，再加 `-OpenFirewall`。
>
> 如果使用 SourceTree，建议加 `-StopSshAgentService`：系统级 `ssh-agent`（LocalSystem）会与 SourceTree 的用户级 agent 冲突，报 `Access is denied`。

### 2. 配置

```powershell
Copy-Item .\local\config.example.json .\local\config.local.json
notepad .\local\config.local.json
```

必填：

- `remoteHost`：`~/.ssh/config` 里的别名，或 `user@ip`
- `remoteProjectPath`：远程 Linux 项目目录
- `localProjectPath`：本地 Windows 项目目录（绝对路径）
- `chromeProfileDir`：调试 Chrome 独立数据目录，默认 `C:\Temp\chrome-remote-dev`
- `tasks`：项目任务表；支持字符串简写，或 `{ "command": "...", "cwd": "..." }`

如果直接运行 `start-bridge.ps1` 且配置文件不存在，脚本会在交互式终端中询问这三项并自动生成。

`tasks` 中可使用占位符：

- `{{devServerPort}}`
- `{{localProjectPath}}`
- `{{remoteProjectPath}}`

### 3. 启动桥接

```powershell
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
```

它会：

1. 创建或恢复 Mutagen 会话（`--sync-mode=two-way-resolved`，忽略 `node_modules` / `.git` / `dist` / `.claude`），等待进入 watching；
2. 启动一条保活 SSH 反向隧道，同时映射 2222 和 9222；
3. 可选唤醒调试 Chrome（通过计划任务，在桌面会话中启动，保留 GPU/WebGL 加速）；
4. 从远程侧探测端口监听情况。

停止：

```powershell
pwsh -NoProfile -File .\local\stop-bridge.ps1 -StopChrome
```

### 4. 远程端调用

远程 Linux 上通过隧道回连本机（用户名是本地 Windows 登录名）：

```bash
ssh -p 2222 yuanyq@127.0.0.1
```

调用统一入口：

```bash
ssh -p 2222 yuanyq@127.0.0.1 \
  'pwsh -NoProfile -File "D:\src\local-offload\local\run-task.ps1" -Task chrome-start'
```

常用任务：

```bash
# 在桌面会话拉起独显调试 Chrome
run-task.ps1 -Task chrome-start

# WebGL context lost 卡死时快速恢复
run-task.ps1 -Task chrome-restart

# 查看 CDP / Chrome 进程状态
run-task.ps1 -Task chrome-status

# 后台启动 Vite（脱离 SSH 会话，日志 local/vite.log）
run-task.ps1 -Task dev-start

# 停止 Vite / 查看日志
run-task.ps1 -Task dev-stop
run-task.ps1 -Task dev-logs -Lines 100

# config.local.json 中定义的任务
run-task.ps1 -Task typecheck
run-task.ps1 -Task build
```

临时命令用 Base64，彻底避免引号转义：

```bash
CMD='npm run lint -- --fix'
B64=$(printf '%s' "$CMD" | base64 -w0)
ssh -p 2222 yuanyq@127.0.0.1 \
  'pwsh -NoProfile -File "D:\...\local\run-task.ps1" -CommandBase64 '"$B64"
```

## 为什么需要计划任务（Session 0）

Windows 的 OpenSSH Server 运行在 Session 0（服务会话），从这里直接启动 `chrome.exe` 会得到：

- 没有真实桌面窗口；
- 没有完整 GPU / WebGL 硬件加速；
- 部分图形驱动直接回退软件渲染。

因此 `setup-host.ps1` 注册计划任务 `LocalOffload-ChromeCDP`：

- 登录类型为 **Interactive**，只在当前用户已登录的桌面会话中运行；
- 没有触发器，只能按需 `schtasks /run`；
- 动作是 `pwsh -NoProfile -WindowStyle Hidden -File <绝对路径>\local\chrome-cdp.ps1 -Action start`。

远程端调用 `run-task.ps1 -Task chrome-start` 时，实际是触发该计划任务，Chrome 因此出现在真实桌面上并拿到独显加速。

## 安全说明

- 反向隧道只绑定远程 `127.0.0.1`，不暴露公网端口。
- Chrome 使用独立 `--user-data-dir`，`stop` 只终止命令行中带该目录的进程树，不会误杀日常 Chrome。
- `administrators_authorized_keys` 的 ACL 必须只允许 Administrators + SYSTEM；`setup-host.ps1 -FixAuthorizedKeysAcl` 可修复。
- `config.local.json` 与 `local/.state/` 均被 git 忽略。

## 故障排查

| 现象 | 处理 |
| --- | --- |
| SourceTree 报 `'ssh-agent' failed ... Access is denied` | 系统级 `ssh-agent` 服务（LocalSystem）与 SourceTree 用户级 agent 冲突：`Stop-Service ssh-agent; Set-Service ssh-agent -StartupType Manual`，或运行 `setup-host.ps1 -StopSshAgentService` |
| 远端执行 `pwsh.exe` 报 `Access is denied` 或 `The system cannot execute the specified program` | 当前 `pwsh` 是 Store 版别名，Session 0 无法执行。安装 MSI/便携版 PowerShell 7，并把目录加入机器级 PATH 前部 |
| `sshd` 服务不存在但 `System32\OpenSSH\sshd.exe` 存在 | 重新注册：`sc.exe create sshd binPath= "C:\Windows\System32\OpenSSH\sshd.exe" start= auto`，再 `Start-Service sshd` |
| `chrome-start` 超时 | 确认本地用户已交互式登录；查看 `local/chrome-cdp.log`；确认计划任务存在 |
| 远程 2222/9222 未监听 | 查看 `local/ssh-tunnel.err.log`；远程端口可能被占用，`ExitOnForwardFailure` 会让 ssh 立即退出 |
| Mutagen 不进入 watching | 确认远程可直接 SSH（Mutagen 会在远端自动部署 agent）；确认 `remoteProjectPath` 可写 |
| WebGL Context Lost | `run-task.ps1 -Task chrome-restart` |
| dev-start 后 SSH 断开进程消失 | 本实现通过 WMI `Win32_Process.Create` 脱离 SSH 会话；若被安全软件拦截，查看返回的 ReturnValue |
| 中文输出乱码 | 所有入口已设置 UTF-8；请确认调用端也使用 UTF-8 解码 |

更多设计细节见 [`references/architecture.md`](references/architecture.md)。
