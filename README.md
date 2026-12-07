# local-offload

让**远程 2C2G Linux 上的 Claude Code** 借用**本地 Windows 工作站的独显与内存**：Vite / `tsc` / 构建在 Windows 上跑，页面与 WebGL 在 Windows 的 GPU Chrome 里验证，远程只负责编辑代码。

本仓库同时是一个 Claude Code Skill：远程主机上放到 `~/.claude/skills/local-offload` 即可（见[安装 Skill](#安装-skill)）。

只复用成熟组件，不自建代理：Windows OpenSSH Server、SSH 反向隧道、Mutagen、Chrome DevTools Protocol、Windows 计划任务、[chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp)。

## 架构

```text
┌──────────── 本地 Windows（独显 / Chrome / Vite） ────────────┐
│ start-bridge.ps1                                             │
│   ├─ Mutagen  本地项目 ◀═══ 双向同步 ═══▶ 远程项目            │
│   └─ ssh -N -R 2222:127.0.0.1:22 -R 9222:127.0.0.1:9222      │
│ OpenSSH Server :22   ← run-task.ps1（构建 / Vite / Chrome）   │
│ GPU Chrome     :9222 ← 计划任务在桌面会话中启动，独立 profile │
│ Vite           :5173 ← 只给本机 Chrome 访问                   │
└──────────────────────────┬───────────────────────────────────┘
                           │ 本地主动连出的反向隧道（只绑远程 127.0.0.1）
┌──────────────────────────▼──── 远程 Linux 2C2G ──────────────┐
│ ssh win-local (127.0.0.1:2222) → remote/win-task.sh           │
│ http://127.0.0.1:9222          → chrome-devtools MCP          │
│ Claude Code + SKILL.md：禁止本机跑 vite/tsc/build，全部 offload │
└──────────────────────────────────────────────────────────────┘
```

| 路径 | 内容 |
| --- | --- |
| `SKILL.md` | Skill 入口：规则、任务速查、编辑→同步→验证循环、故障恢复 |
| `references/quoting-and-tasks.md` | `run-task.ps1` 全部任务、退出码、Base64 调用方式 |
| `references/webgl-verification.md` | Three.js / WebGL 验证（`WEBGL_debug_renderer_info`、排除 SwiftShader） |
| `references/architecture.md` | 设计说明：Session 0、进程边界、幂等性 |
| `local/*.ps1` | Windows 端：宿主初始化、桥接启停、调试 Chrome、`run-task.ps1` 统一入口 |
| `remote/*.sh` | Linux 端：SSH 别名、MCP 配置、健康检查、`win-task.sh` 调用封装 |

=======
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

## 首次配置

### Windows（PowerShell 7，MSI/便携版，不要用 Store 版）

```powershell
git clone git@github.com:EthanYQ/local-offload.git; cd local-offload
pwsh -NoProfile -File .\local\setup-host.ps1 -Install          # OpenSSH Server / Mutagen / Chrome / 计划任务
Copy-Item .\local\config.example.json .\local\config.local.json  # 填 remoteHost / remoteProjectPath / localProjectPath / tasks
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
```

`config.local.json` 已被 git 忽略。`tasks` 里的命令可用 `{{devServerPort}}`、`{{localProjectPath}}`、`{{remoteProjectPath}}` 占位符。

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

### 远程 Linux

```bash
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload

# 1. ~/.ssh/config 写入 Host win-local，并把机器相关路径存到 ~/.config/local-offload/remote.env
remote/setup-ssh-alias.sh --user <windows用户名> \
  --pwsh 'C:\Tools\PowerShell\pwsh.exe' \
  --run-task 'D:\path\to\local-offload\local\run-task.ps1' \
  --remote-project /root/dev/<project> --win-project 'D:\path\to\<project>'

# 2. 全局安装 chrome-devtools-mcp（不下载任何浏览器），注册到 Claude Code（user scope）
remote/setup-mcp.sh

# 3. 四步健康检查：隧道端口 → ssh + run-task → CDP 版本 → Mutagen 往返
remote/verify-bridge.sh
```

如果 Windows 还没授权这台主机的公钥，`setup-ssh-alias.sh` 会打印公钥和一条要在 Windows 管理员 PowerShell 里执行的命令，然后等你确认。三个脚本都可重复执行。

## 日常使用

Windows（开机或重新登录后）：

```powershell
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome   # 启动
pwsh -NoProfile -File .\local\stop-bridge.ps1 -StopChrome    # 停止
```

远程：

```bash
remote/verify-bridge.sh                 # 出问题先跑这个
remote/win-task.sh chrome-start         # 唤醒 GPU Chrome
remote/win-task.sh dev-start            # 后台启动 Vite（脱离 SSH 会话）
remote/win-task.sh dev-logs -Lines 100
remote/win-task.sh typecheck            # config.local.json 里的任务
remote/win-task.sh --cmd 'npm run lint -- --fix'   # 临时命令，自动 Base64
remote/win-task.sh chrome-restart       # WebGL Context Lost 时恢复
```

Claude Code 里用 `/mcp` 确认 `chrome-devtools` 已连接；它控制的是 Windows 上的 Chrome，打开 `http://127.0.0.1:5173` 即本地 Vite。

## 安装 Skill

Skill 目录就是仓库根目录（`SKILL.md` 在根部）。二选一：

```bash
# 直接克隆到 skills 目录（推荐，git pull 即更新）
git clone -b main git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload

# 或者已有工作副本时软链接
ln -sfn /root/dev/local-offload ~/.claude/skills/local-offload
```

## 安全

- 隧道只绑定远程 `127.0.0.1`；Chrome 使用独立 `--user-data-dir`，`chrome-restart` 只结束该 profile 的进程。
- `local/config.local.json`、`local/.state/`、`~/.config/local-offload/remote.env` 都不进仓库。
- 管理员账户的公钥在 `C:\ProgramData\ssh\administrators_authorized_keys`，ACL 只能是 Administrators + SYSTEM（`setup-host.ps1 -FixAuthorizedKeysAcl` 可修复）。

## 故障排查

| 现象 | 处理 |
| --- | --- |
| 远程 2222/9222 未监听 | Windows 上重新 `start-bridge.ps1`；查看 `local/ssh-tunnel.err.log`（`ExitOnForwardFailure`：远程端口被占用时 ssh 直接退出） |
| `win-task.sh` 退出码 255 | SSH 失败：隧道断了或公钥未授权，跑 `remote/verify-bridge.sh` |
| 远端执行 `pwsh.exe` 报 `Access is denied` | Windows 上是 Store 版 PowerShell，Session 0 不能执行；装 MSI/便携版并放到机器级 PATH 前部，重启 `sshd` |
| `chrome-start` 超时 | Windows 用户未交互式登录，或计划任务 `LocalOffload-ChromeCDP` 不存在；看 `local/chrome-cdp.log` |
| WebGL 渲染器是 SwiftShader / Context Lost | `remote/win-task.sh chrome-restart` |
| Vite 页面空白或 dev-start 报进程退出 | `remote/win-task.sh dev-logs -Lines 200` |
| Mutagen 不同步 | Windows 上 `mutagen sync list`；确认远程项目目录可写 |
| MCP 打开页面超时 | 首次冷启动 Vite 可能超过 10 s，`new_page` 传 `timeout: 60000` |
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
