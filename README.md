# local-offload

[English](README.en.md) | 简体中文

让**远程 Linux 服务器上的 Claude Code** 借用**本地 Windows 工作站的独显与内存**：Vite / `tsc` / 构建在 Windows 上跑，页面与 WebGL 在 Windows 的 GPU Chrome 里验证，远程只负责编辑代码。

这个仓库有两种身份：

- **部署工具**：`local/`（Windows 端 PowerShell）和 `remote/`（Linux 端 bash），负责搭桥。
- **Claude Code Skill**：仓库根目录就是 skill 目录，克隆到 `~/.claude/skills/local-offload` 即完成安装。远程的 Claude Code 按 `SKILL.md` 把重任务交给 Windows；Windows 上的 Claude Code 用它部署和修复桥接。

无合规风险，只复用成熟组件，不自建代理：Windows OpenSSH Server、SSH 反向隧道、Mutagen、Chrome DevTools Protocol、Windows 计划任务、[chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp)。

## 工作原理

<p align="center"><img src="docs/assets/architecture.zh.svg" alt="local-offload 工作原理：Windows 通过 SSH 反向隧道把 OpenSSH 与 GPU Chrome 暴露给远程 Linux，Mutagen 双向同步项目目录" width="100%"></p>

设计细节（Session 0 与显卡、进程边界、引号策略、幂等性）见 [docs/architecture.md](docs/architecture.md)。

## 快速开始

### 方式一：让 Windows 上的 Claude Code 部署（推荐）

前提：Windows 已装 Git 和 Claude Code，你能用 SSH 登录远程 Linux（有没有免密都行）。

```powershell
git clone git@github.com:EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
```

然后在 Windows 的 Claude Code 里说：**“用 local-offload skill 部署桥接”**。它按 [references/deploy-local.md](references/deploy-local.md) 分阶段执行：先探测两台机器的现状，一次性问齐缺少的信息和安装许可，每进入一个阶段告诉你一声，然后：

1. 写 `local/config.local.json`；
2. 确认 Windows → 远程免密 SSH（没有密钥时给你一条命令，需要你在自己的终端输一次远程密码）；
3. 检查远程的 git / jq / node / Claude Code，把本仓库装到远程 `~/.claude/skills/local-offload`；
4. 一次提权（弹一次 UAC）安装 OpenSSH Server / Mutagen / Chrome、注册计划任务、授权远程公钥；
5. 启动桥接，确认 Chrome 用的是独显；
6. 通过 SSH 配好远程（`remote.env`、`Host win-local`、浏览器 MCP）并跑完整验证；
7. 输出一段交接消息。你在远程 `claude` 里粘贴它，远程 Claude Code 会在自己的会话里检查浏览器 MCP。

你只需要做三件 agent 做不了的事：点 UAC、必要时输一次远程密码、首次在远程登录 Claude Code。

已有的 Windows 工作副本不必重新克隆，建一个目录联接即可（不需要管理员）：
`New-Item -ItemType Junction -Path $env:USERPROFILE\.claude\skills\local-offload -Target <工作副本>`。
这个联接只在让 Windows 上的 Claude Code 部署或修复桥接时需要；日常运行直接用工作副本里的脚本。

### 方式二：手动

顺序很重要：远程端的脚本要通过 Windows 建立的隧道来验证，所以先配 Windows。

Windows（PowerShell 7；MSI 或便携版，不要用 Store 版）：

```powershell
cd $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File .\local\setup-host.ps1 -Install -DesktopShortcut -Elevate   # OpenSSH Server / Mutagen / Chrome / 计划任务 / 桌面快捷方式
pwsh -NoProfile -File .\local\init-config.ps1 -RemoteHost <别名> -RemoteProjectPath <Linux 路径> -LocalProjectPath <Windows 路径>
ssh <remoteHost> echo ok                                           # 必须免密：Mutagen 和隧道都依赖它
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
pwsh -NoProfile -File .\local\handoff.ps1 -Format args            # 远程 setup-ssh-alias.sh 要用的参数
```

远程 Linux：

```bash
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload
remote/setup-ssh-alias.sh <上一步 handoff.ps1 -Format args 输出的参数>
remote/setup-mcp.sh       # 全局安装 chrome-devtools-mcp（不下载浏览器）并注册到 Claude Code
remote/verify-bridge.sh   # 隧道端口 → ssh + run-task → CDP → Mutagen 往返 → 独显
```

如果 Windows 还没授权这台主机的公钥，`setup-ssh-alias.sh` 会打印一条在 Windows 管理员 PowerShell 中执行的命令，然后等你确认。完成后重启 Claude Code，用 `/mcp` 确认 `chrome-devtools` 已连接。

每一步的参数与细节：[docs/setup-windows.md](docs/setup-windows.md)、[remote/README.md](remote/README.md)。

### 随时检查状态

两边各有一个只读探针，几秒钟，失败项下面给出修复命令：

```bash
pwsh -NoProfile -File .\local\probe.ps1 -Remote   # Windows：本机 + 通过 SSH 检查远程
remote/probe.sh                                    # 远程
```

## 日常使用

Windows 上只有一件事：开机或重新登录后，**双击桌面上的 “local-offload bridge”**（即 `local\start-bridge.cmd`；部署时会创建这个快捷方式，也可以用 `setup-host.ps1 -DesktopShortcut` 补建）。它启动同步和隧道（独显 Chrome 由远程的 Claude Code 在需要看页面时自己拉起），成功后窗口自动关闭，失败时停住显示原因；重复双击是安全的。要停止就双击 `local\stop-bridge.cmd`。

只有 Windows 能启动桥接：它建立的隧道是远程访问 Windows 的唯一通道。隧道通了以后，其余的维护（Chrome 启动与重启、Vite 启停、Mutagen 恢复）都由远程的 Claude Code 通过 skill 自己完成；隧道断了它会请你再双击一次。这些操作都在后台进行，不会弹出窗口或抢走焦点；调试 Chrome 被其他窗口挡住时也照常渲染。

同步的范围：Mutagen 双向同步项目目录，但不同步 `node_modules`、`.git`、`dist`、`.claude`。依赖装在 Windows 上（`remote/win-task.sh --cmd 'npm install'`），git 操作在远程做。

手动操作时：

```bash
remote/verify-bridge.sh                 # 出问题先跑这个
remote/win-task.sh dev-start            # 后台启动 Vite（脱离 SSH 会话）
remote/win-task.sh typecheck            # config.local.json 里的任务
remote/win-task.sh --cmd 'npm install'  # 临时 PowerShell 命令，自动 Base64
remote/win-task.sh --cmd - <<'PS'       # 含单引号或多行的命令从 stdin 传，bash 不再转义
Get-Content 'a b.txt' | Select-String "x"
PS
remote/win-task.sh sync-flush           # 刚改的文件立刻同步到 Windows（typecheck/build/--cmd 会自动先做）
remote/win-task.sh chrome-restart       # WebGL Context Lost 时恢复
remote/win-task.sh chrome-gpu           # WebGL 走独显时退出码 0
```

全部任务与退出码：[references/quoting-and-tasks.md](references/quoting-and-tasks.md)。

更新：在远程的 skill 目录里 `git pull --ff-only`，再运行 `remote/win-task.sh self-update` 让 Windows 的工作副本跟上（Windows 那边有本地改动时它会拒绝，不会覆盖）。两边必须是同一版本（远程脚本调用的是 Windows 上的 `run-task.ps1`），两个 probe 都会比对版本。

不要移动 Windows 上的工作副本：计划任务、桌面快捷方式和远程 `remote.env` 里的 `WIN_RUN_TASK` 都指向它。移动后要重新运行 `setup-host.ps1 -DesktopShortcut`，并更新 `WIN_RUN_TASK`。

## 文档地图

| 文件 | 读者 | 内容 |
| --- | --- | --- |
| `README.md` / `README.en.md` | 人 | 是什么、怎么装、日常命令（中文 / 英文） |
| `docs/setup-windows.md` | 人 | Windows 端每一步的细节与可选参数 |
| `docs/troubleshooting.md` | 人 | 故障排查 |
| `docs/architecture.md` | 人 | 设计说明 |
| `remote/README.md` | 人 | 远程脚本一览 |
| `SKILL.md` | Claude | 判断本机角色；远程规则、编辑→同步→验证循环、恢复手册 |
| `references/deploy-local.md` | Claude（Windows） | 从 Windows 端部署全流程（分阶段、先探测后执行） |
| `references/deploy-remote.md` | Claude（远程） | 远程端收尾、MCP 冒烟测试、远程先行时如何交接 |
| `references/quoting-and-tasks.md` | Claude（人也可查） | `run-task.ps1` 任务、参数、退出码、Base64 |
| `references/webgl-verification.md` | Claude | Three.js / WebGL 真 GPU 验证步骤 |

`references/` 只放 `SKILL.md` 按需加载的资料；给人看的文档放 `docs/`。

架构图是生成的：修改 `docs/assets/gen_architecture_svg.py` 后运行 `python3 docs/assets/gen_architecture_svg.py docs/assets`，中英文两张图一起更新。

## 安全

- 隧道只绑定远程 `127.0.0.1`，不暴露公网端口；本地 Windows 默认不开放 22 入站。
- 调试 Chrome 使用独立 `--user-data-dir`，`chrome-restart` / `-StopChrome` 只结束该 profile 的进程。
- 机器相关信息不进仓库：`local/config.local.json`、`local/.state/`、`local/*.log`、远程 `~/.config/local-offload/remote.env`。
- 远程通过 SSH 以你的 Windows 账号执行命令；账号是管理员时，会话也是提权的。所以能登录远程服务器、读到它 SSH 私钥的人，就能以你的身份控制这台 Windows。保护好远程服务器的账号，不用时双击 `stop-bridge.cmd` 断开隧道。

## 卸载

Windows（管理员 PowerShell）：

```powershell
.\local\stop-bridge.ps1 -StopChrome -TerminateMutagen           # 断开隧道、删除同步会话、关闭调试 Chrome
Unregister-ScheduledTask LocalOffload-ChromeCDP -Confirm:$false
Remove-Item "$env:USERPROFILE\Desktop\local-offload bridge.lnk" -ErrorAction SilentlyContinue
```

再从 `C:\ProgramData\ssh\administrators_authorized_keys`（管理员账号）或 `~\.ssh\authorized_keys` 删掉远程服务器的那行公钥。OpenSSH Server、Mutagen、Chrome 是普通软件，按需自行卸载。

远程：

```bash
claude mcp remove -s user chrome-devtools
# 删除 ~/.ssh/config 里 "# >>> local-offload win-local >>>" 到 "# <<< local-offload win-local <<<" 之间的内容
rm -rf ~/.config/local-offload ~/.claude/skills/local-offload
```
