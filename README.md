# local-offload

让**远程 Linux 服务器上的 Claude Code** 借用**本地 Windows 工作站的独显与内存**：Vite / `tsc` / 构建在 Windows 上跑，页面与 WebGL 在 Windows 的 GPU Chrome 里验证，远程只负责编辑代码。

这个仓库有两种身份：

- **部署工具**：`local/`（Windows 端 PowerShell）和 `remote/`（Linux 端 bash），负责搭桥。
- **Claude Code Skill**：仓库根目录就是 skill 目录，克隆到远程 `~/.claude/skills/local-offload` 后，Claude Code 读取 `SKILL.md` 并按其中规则把重任务交给 Windows。

无合规风险，只复用成熟组件，不自建代理：Windows OpenSSH Server、SSH 反向隧道、Mutagen、Chrome DevTools Protocol、Windows 计划任务、[chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp)。

## 工作原理

```text
┌──────────── 本地 Windows（独显 / Chrome / Vite） ────────────┐
│ start-bridge.ps1                                             │
│   ├─ Mutagen  本地项目 ◀═══ 双向同步 ═══▶ 远程项目            │
│   └─ ssh -N -R 2222:127.0.0.1:22 -R 9222:127.0.0.1:9222      │
│ OpenSSH Server :22   ← run-task.ps1（构建 / Vite / Chrome）   │
│ GPU Chrome     :9222 ← 计划任务在桌面会话中启动，独立 profile   │
│ Vite           :5173 ← 只给本机 Chrome 访问                   │
└──────────────────────────┬───────────────────────────────────┘
                           │ 本地主动连出的反向隧道（只绑远程 127.0.0.1）
┌──────────────────────────▼──── 远程 Linux 2C2G ──────────────┐
│ ssh win-local (127.0.0.1:2222) → remote/win-task.sh           │
│ http://127.0.0.1:9222          → chrome-devtools MCP          │
│ Claude Code + SKILL.md：禁止本机跑 vite/tsc/build，全部 offload │
└──────────────────────────────────────────────────────────────┘
```

设计细节（Session 0 与显卡、进程边界、引号策略、幂等性）见 [docs/architecture.md](docs/architecture.md)。

## 快速开始

顺序很重要：远程端的配置脚本要通过 Windows 建立的隧道来验证，所以先配 Windows。

### 1. Windows（PowerShell 7；MSI 或便携版，不要用 Store 版）

```powershell
git clone git@github.com:EthanYQ/local-offload.git; cd local-offload
pwsh -NoProfile -File .\local\setup-host.ps1 -Install           # 需管理员：OpenSSH Server / Mutagen / Chrome / 计划任务
Copy-Item .\local\config.example.json .\local\config.local.json  # 填 remoteHost / remoteProjectPath / localProjectPath
ssh <remoteHost> echo ok                                         # 必须免密：Mutagen 和隧道都依赖它
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
```

参数、配置字段、密钥、日志位置：[docs/setup-windows.md](docs/setup-windows.md)。

### 2. 远程 Linux

```bash
# 克隆到 skills 目录即完成 skill 安装；已有工作副本也可以 ln -sfn <副本> ~/.claude/skills/local-offload
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload

remote/setup-ssh-alias.sh --user <windows用户名> \
  --pwsh 'C:\Tools\PowerShell\pwsh.exe' \
  --run-task 'D:\path\to\local-offload\local\run-task.ps1' \
  --remote-project /root/dev/<project> --win-project 'D:\path\to\<project>'
remote/setup-mcp.sh       # 全局安装 chrome-devtools-mcp（不下载浏览器）并注册到 Claude Code
remote/verify-bridge.sh   # 隧道端口 → ssh + run-task → CDP → Mutagen 往返
```

如果 Windows 还没授权这台主机的公钥，`setup-ssh-alias.sh` 会打印一条在 Windows 管理员 PowerShell 中执行的命令，然后等你确认。三个脚本都可重复执行；各脚本说明见 [remote/README.md](remote/README.md)。

完成后重启 Claude Code，用 `/mcp` 确认 `chrome-devtools` 已连接。

## 日常使用

Windows（远程 Claude Code 开始工作前）：

```powershell
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome   # 启动
pwsh -NoProfile -File .\local\stop-bridge.ps1 -StopChrome    # 停止
```

远程上平时直接让 Claude Code 干活，skill 会自动选用正确的命令。手动操作时：

```bash
remote/verify-bridge.sh                 # 出问题先跑这个
remote/win-task.sh dev-start            # 后台启动 Vite（脱离 SSH 会话）
remote/win-task.sh typecheck            # config.local.json 里的任务
remote/win-task.sh --cmd 'npm install'  # 临时 PowerShell 命令，自动 Base64
remote/win-task.sh chrome-restart       # WebGL Context Lost 时恢复
```

全部任务与退出码：[references/quoting-and-tasks.md](references/quoting-and-tasks.md)。

更新：两台机器各自在仓库里 `git pull`。

## 文档地图

| 文件 | 读者 | 内容 |
| --- | --- | --- |
| `README.md` | 人 | 是什么、怎么装、日常命令 |
| `docs/setup-windows.md` | 人 | Windows 端每一步的细节与可选参数 |
| `docs/troubleshooting.md` | 人 | 故障排查 |
| `docs/architecture.md` | 人 | 设计说明 |
| `remote/README.md` | 人 | 远程脚本一览 |
| `SKILL.md` | Claude | 规则、编辑→同步→验证循环、恢复手册 |
| `references/quoting-and-tasks.md` | Claude（人也可查） | `run-task.ps1` 任务、参数、退出码、Base64 |
| `references/webgl-verification.md` | Claude | Three.js / WebGL 真 GPU 验证步骤 |

`references/` 只放 `SKILL.md` 按需加载的资料；给人看的文档放 `docs/`。

## 安全

- 隧道只绑定远程 `127.0.0.1`，不暴露公网端口；本地 Windows 默认不开放 22 入站。
- 调试 Chrome 使用独立 `--user-data-dir`，`chrome-restart` / `-StopChrome` 只结束该 profile 的进程。
- 机器相关信息不进仓库：`local/config.local.json`、`local/.state/`、`local/*.log`、远程 `~/.config/local-offload/remote.env`。
