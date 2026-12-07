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

## 首次配置

### Windows（PowerShell 7，MSI/便携版，不要用 Store 版）

```powershell
git clone git@github.com:EthanYQ/local-offload.git; cd local-offload
pwsh -NoProfile -File .\local\setup-host.ps1 -Install          # OpenSSH Server / Mutagen / Chrome / 计划任务
Copy-Item .\local\config.example.json .\local\config.local.json  # 填 remoteHost / remoteProjectPath / localProjectPath / tasks
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
```

`config.local.json` 已被 git 忽略。`tasks` 里的命令可用 `{{devServerPort}}`、`{{localProjectPath}}`、`{{remoteProjectPath}}` 占位符。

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

更多设计细节见 [`references/architecture.md`](references/architecture.md)。
