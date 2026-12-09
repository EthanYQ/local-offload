# local-offload

[English](README.en.md) | 简体中文

让运行在小内存 Linux 服务器上的 Claude Code（**推理端**）使用 Windows 工作站（**工作端**）的 GPU 与内存：Vite、`tsc` 和构建在工作端执行，页面与 WebGL 在工作端的 GPU Chrome 中验证，推理端只负责推理和编辑代码。

本仓库同时是：

- **部署工具**：`working/`（工作端脚本，PowerShell 7）与 `reasoning/`（推理端脚本，bash）。
- **Claude Code skill**：仓库根目录即 skill 目录，克隆到 `~/.claude/skills/local-offload` 即完成安装。推理端的 Claude Code 依据 `SKILL.md` 把重负载交给工作端；工作端的 Claude Code 用它部署和修复桥接。

仅使用现有组件，不引入自定义代理：Windows OpenSSH Server、SSH 反向隧道、Mutagen、Chrome DevTools Protocol、Windows 计划任务和 [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp)。

### 术语

“本地”和“远程”对用户和对 Claude 指向相反的机器，因此本项目按角色命名两台机器：

| 名称 | 说明 | 当前平台 | 仓库目录 | 脚本中的名称 |
| --- | --- | --- | --- | --- |
| **工作端**（working side） | 用户的工作站：运行构建、开发服务器、GPU Chrome 等工具，并建立隧道 | Windows | `working/` | `$WORK`、`WORK_*`、`workingDevRoot`、`workingPath` |
| **推理端**（reasoning side） | Claude Code 运行、编辑代码并决定执行什么的主机 | 小内存 Linux 服务器 | `reasoning/` | `REASONING_*`、`reasoningHost`、`reasoningDevRoot`、`reasoningPath` |

仅在描述平台本身（PowerShell、Windows 桌面、cmd.exe）时使用 Windows / Linux。旧名称的迁移见 [CHANGELOG.md](CHANGELOG.md)。

## 工作原理

<p align="center"><img src="docs/assets/architecture.zh.svg" alt="local-offload 工作原理：工作端通过 SSH 反向隧道把 OpenSSH 与 GPU Chrome 暴露给推理端，Mutagen 双向同步项目目录" width="100%"></p>

设计细节（Session 0 与 GPU、进程边界、引号策略、幂等性）见 [docs/architecture.md](docs/architecture.md)。

## 快速开始

### 方式一：由工作端的 Claude Code 部署（推荐）

前提：

- 工作端已安装 Git 和 Claude Code。
- 工作端可以通过 SSH 登录推理端（密码或密钥均可）。

```powershell
git clone git@github.com:EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
```

在工作端的 Claude Code 中输入：**“用 local-offload skill 部署桥接”**。部署按 [references/deploy-working.md](references/deploy-working.md) 分阶段进行：先探测两台机器，一次性询问所需信息和安装许可，然后：

1. 记录两端的**开发目录**，生成 `working/config.local.json`。
2. 配置工作端到推理端的免密 SSH。
3. 检查推理端的 git、jq、node 和 Claude Code，并在推理端安装本 skill。
4. 以管理员权限（一次 UAC 确认）安装 OpenSSH Server、Mutagen 和 Chrome，注册计划任务，授权推理端公钥。
5. 启动桥接，确认 Chrome 使用硬件 GPU。
6. 通过 SSH 配置推理端（`reasoning.env`、`Host working-side`、浏览器 MCP）并完成验证。
7. 输出交接消息。在推理端的项目目录中运行 `claude` 并粘贴该消息，推理端的 Claude Code 会检查浏览器 MCP 并配对项目。

需要用户完成的操作：确认 UAC；没有密钥时输入一次推理端密码；首次在推理端登录 Claude Code。

工作端的 skill 必须安装在 `%USERPROFILE%\.claude\skills\local-offload`，桥接从该目录运行：计划任务、桌面快捷方式和推理端 `reasoning.env` 中的 `WORK_RUN_TASK` 都指向它。其他位置的克隆（如用于开发本 skill 的副本）不运行桥接。桥接不是从该目录运行时，`probe.ps1`（`skill`）和 `probe.sh`（`working-skill`）给出警告；迁移步骤见“移动工作副本”。

### 方式二：手动部署

推理端的脚本要经由工作端建立的隧道验证，因此先配置工作端。

工作端（PowerShell 7 的 MSI 版或便携版，不支持 Microsoft Store 版）：

```powershell
cd $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File .\working\setup-host.ps1 -Install -DesktopShortcut -Elevate   # OpenSSH Server、Mutagen、Chrome、计划任务、桌面快捷方式
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost <别名> -WorkingDevRoot <Windows 开发目录> -ReasoningDevRoot <Linux 开发目录>
ssh <reasoningHost> echo ok                                        # 必须免密：Mutagen 和隧道依赖它
pwsh -NoProfile -File .\working\start-bridge.ps1 -WithChrome
pwsh -NoProfile -File .\working\handoff.ps1 -Format args            # 输出 setup-ssh-alias.sh 的参数
```

推理端：

```bash
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload
reasoning/setup-ssh-alias.sh <handoff.ps1 -Format args 输出的参数>
reasoning/setup-claude.sh    # 全局安装 chrome-devtools-mcp（不下载浏览器）并注册到 Claude Code，安装 hook；然后重启 Claude Code
cd <推理端项目目录> && ~/.claude/skills/local-offload/reasoning/pair.sh --status   # 配对项目，见“多个项目”
~/.claude/skills/local-offload/reasoning/verify-bridge.sh   # 隧道端口 → ssh + run-task → CDP → Mutagen 往返 → 硬件 GPU
```

工作端尚未授权推理端公钥时，`setup-ssh-alias.sh` 会输出一条需在工作端管理员 PowerShell 中执行的命令，并等待确认。完成后重启 Claude Code，并用 `/mcp` 确认 `chrome-devtools` 已连接。

各步骤的参数见 [docs/setup-working-side.md](docs/setup-working-side.md) 和 [reasoning/README.md](reasoning/README.md)。

### 检查状态

两端各有一个只读探针，耗时数秒，每个失败项附带修复命令：

```bash
pwsh -NoProfile -File .\working\probe.ps1 -Reasoning   # 工作端：检查本机，并通过 SSH 检查推理端
reasoning/probe.sh                                       # 推理端
```

## 日常使用

### 启动与停止

开机或重新登录后，在工作端双击桌面上的 **local-offload bridge** 启动器（指向 `working\start-bridge.cmd`，部署时创建，也可用 `setup-host.ps1 -DesktopShortcut` 创建）。它启动同步和隧道；成功后窗口自动关闭，失败时保留窗口并显示原因。重复运行是安全的。停止桥接时双击 **local-offload bridge (stop)**（指向 `working\stop-bridge.cmd`，与启动器一同创建）。

桥接也可以在空闲时自动停止：在 `config.local.json` 中设置 `tunnelIdleHours`（或 `init-config.ps1 -TunnelIdleHours <小时>`），连续该时长没有推理端 SSH 会话和 CDP 连接时，隧道关闭、同步暂停。默认 `0` 表示不自动停止。原因记录在 `working/.state/watchdog.log`；双击启动器即可重新打开。详见 [docs/setup-working-side.md](docs/setup-working-side.md#4-启动与停止)。

只有工作端能建立隧道，隧道是推理端访问工作端的唯一通道。隧道建立后，其余维护（Chrome 启动与重启、Vite 启停、Mutagen 恢复）由推理端的 Claude Code 完成；隧道断开时，它会提示用户重新运行快捷方式。这些操作都在后台执行，不打开窗口、不抢占焦点；调试 Chrome 被其他窗口遮挡时仍正常渲染。

### 多个项目

每个项目由推理端和工作端各一个目录组成，每个项目有独立的 Mutagen 会话。

在未配对的项目中开始任务时，Claude 根据 skill 先运行 `reasoning/pair.sh --status`，再按结果处理：

| 情况 | 处理方式 |
| --- | --- |
| 工作端开发目录下已有同名且非空的目录 | 询问用户：配对该目录、改用其他目录，或暂不配对 |
| 没有同名目录，或该目录为空 | 在工作端开发目录下创建空目录并配对，首次同步从推理端填充文件 |

配对不会删除数据。工作端目录原有的文件整体移到同级的 `<目录>.local-offload-bak-<yyyyMMdd-HHmmss>`，配对输出会给出该路径。推理端目录不必是 git 仓库。

`$WORK` 任务在当前目录所属的项目中执行。同一时间只运行一个项目的 Vite 开发服务器。详见 [references/projects.md](references/projects.md)。

### 同步范围

Mutagen 双向同步每个项目目录，排除 `node_modules`、`.git`、`dist` 和 `.claude`。依赖在工作端安装：`reasoning/work-task.sh --cmd 'npm install'`。

### Git

项目的 git 仓库只在推理端。工作端目录是构建镜像，没有 `.git`（Mutagen 不同步 `.git`）。提交、切换分支和推送都在推理端进行；用户可通过 VS Code Remote-SSH 直接查看和编辑推理端的文件。

- 工作端目录中遗留的 `.git` 由 `probe.sh` 以 `working-git` 警告报告；`work-task.sh --project <name> project-detach-git` 把它移到 `%USERPROFILE%\.local-offload\git-backups\`，不删除任何内容。
- 构建时读取 git 的工具（husky、`git describe`）在工作端找不到仓库：husky 用 `HUSKY=0` 跳过，版本号通过环境变量传入。

### 常用命令（推理端）

```bash
reasoning/verify-bridge.sh                   # 出现问题时首先运行
reasoning/work-task.sh dev-start             # 后台启动 Vite（脱离 SSH 会话）
reasoning/work-task.sh typecheck             # config.local.json 中定义的任务
reasoning/work-task.sh --cmd 'npm install'   # 临时 PowerShell 命令，以 Base64 传输
reasoning/work-task.sh --cmd - <<'PS'        # 含单引号或多行的命令从 stdin 传入
Get-Content 'a b.txt' | Select-String "x"
PS
reasoning/work-task.sh sync-flush            # 立即同步最新改动（typecheck、build、--cmd 会自动执行）
reasoning/work-task.sh chrome-restart        # WebGL 上下文丢失后恢复
reasoning/work-task.sh chrome-gpu            # WebGL 使用硬件 GPU 时退出码为 0
reasoning/pair.sh --status                   # 当前项目是否已配对（--clone / --with <路径> 进行配对）
reasoning/work-task.sh projects              # 列出已配对项目；--project <name> 在指定项目中运行任务
```

全部任务与退出码见 [references/quoting-and-tasks.md](references/quoting-and-tasks.md)。

### 扩展

其他工具（如 Blender MCP）通过扩展接入。每个工具的 `extension.json` 应放在工作端的扩展目录中（默认 `%USERPROFILE%\.local-offload\extensions`，可用 `config.local.json` 的 `extensionsPath` 修改），声明要转发的端口；然后在推理端运行 `reasoning/work-task.sh ext-reload`。扩展使用独立隧道，主隧道不受影响。本地扩展不受 skill 更新影响。格式、校验规则和 Blender 示例见 [docs/extending.md](docs/extending.md)。

### 更新

```bash
git -C ~/.claude/skills/local-offload pull --ff-only   # 推理端
reasoning/work-task.sh self-update                     # 工作端副本（有未提交改动时拒绝执行）
```

两端必须使用相同的协议版本，即 `PROTOCOL` 文件中的整数；推理端脚本与 `run-task.ps1` 之间的接口变化时递增。两端的探针都会比对协议版本，提交可以不同。不一致时探针会给出修复命令（通常是 `self-update`）。重要变化和升级步骤见 [CHANGELOG.md](CHANGELOG.md)。

### 移动工作副本

计划任务、桌面快捷方式和推理端 `reasoning.env` 中的 `WORK_RUN_TASK` 都指向运行桥接的工作端副本，该副本应为 `%USERPROFILE%\.claude\skills\local-offload`。桥接从其他目录运行时，在工作端按以下步骤迁移：

```powershell
$skill = "$env:USERPROFILE\.claude\skills\local-offload"
git clone <仓库地址> $skill                                          # 已安装则跳过
Copy-Item <旧副本>\working\config.local.json $skill\working\
<旧副本>\working\stop-bridge.cmd                                     # 停止隧道、扩展隧道，暂停同步
pwsh -NoProfile -File $skill\working\run-task.ps1 -Task host-repair   # 计划任务和桌面快捷方式（启动、停止）指向新副本
pwsh -NoProfile -File $skill\working\handoff.ps1 -Format env          # 输出新的 WORK_RUN_TASK
```

然后双击桌面快捷方式启动桥接，并在推理端 `~/.config/local-offload/reasoning.env` 中更新 `WORK_RUN_TASK`。扩展、本机笔记和 Mutagen 会话不在副本中，无需迁移。旧副本此后不再运行桥接，可删除或仅作开发用途。

项目目录可以移动：先 `project-remove`，再在推理端运行 `pair.sh --with <新路径>`。

## 用户文件

skill 仓库只包含对所有安装都成立的内容：行为、默认值和模板。属于某台机器或某个用户的内容保存在用户文件中，不纳入仓库，也不受 skill 更新影响：

| 内容 | 工作端 | 推理端 | 仓库中的模板 |
| --- | --- | --- | --- |
| 配置 | `working/config.local.json`（git 忽略） | `~/.config/local-offload/reasoning.env` | `working/config.example.json`；`reasoning.env` 由 `setup-ssh-alias.sh` 生成 |
| 扩展 | `%USERPROFILE%\.local-offload\extensions\` | 无 | `examples/extensions/` |
| 本机笔记 | `%USERPROFILE%\.local-offload\notes.md` | `~/.config/local-offload/notes.md` | `examples/notes.md` |
| 开发者笔记 | `%USERPROFILE%\.local-offload\dev-notes.md` | `~/.config/local-offload/dev-notes.md` | 无 |

- **本机笔记**：仅对该机器成立的信息，包括工具安装位置、安全软件及其允许列表、已知问题与解决方法、用户的决定。Claude 在排查该机器前读取，获得新信息后补充并告知用户；用户也可直接编辑。
- **开发者笔记**：仅在修改 skill 本身时使用，记录约定、测试方法和备忘。Claude 修改 skill 前读取。
- 这些文件中不得存放密码、私钥或令牌。

## 文档索引

| 文件 | 读者 | 内容 |
| --- | --- | --- |
| `README.md` / `README.en.md` | 用户 | 概述、安装、日常使用（中文 / 英文） |
| `docs/setup-working-side.md` | 用户 | 工作端各步骤的细节与参数 |
| `docs/troubleshooting.md` | 用户 | 故障排查 |
| `docs/architecture.md` | 用户 | 设计说明 |
| `docs/extending.md` | 用户 | 扩展：为其他工具（如 Blender MCP）转发端口；示例见 `examples/extensions/` |
| `examples/notes.md` | 用户与 Claude | 本机笔记模板 |
| `reasoning/README.md` | 用户 | 推理端脚本一览 |
| `CHANGELOG.md` | 用户 | 重要变化与升级步骤 |
| `SKILL.md` | Claude | 术语、角色判断、推理端规则、编辑→同步→验证流程、任务列表、配对、git、扩展 |
| `references/deploy-working.md` | Claude（工作端） | 从工作端部署的完整流程 |
| `references/deploy-reasoning.md` | Claude（推理端） | 推理端收尾、MCP 冒烟测试、推理端先行时的交接 |
| `references/quoting-and-tasks.md` | Claude、用户 | `run-task.ps1` 任务、参数、退出码、Base64 |
| `references/webgl-verification.md` | Claude | Three.js / WebGL 硬件 GPU 验证 |
| `references/projects.md` | Claude、用户 | 多项目与配对（`pair.sh`） |
| `references/recovery.md` | Claude | 恢复手册：推理端的故障现象与处理 |
| `references/user-files.md` | Claude | 用户文件：设置、扩展、本机笔记、开发者笔记 |

## 安全

- 隧道只绑定推理端的 `127.0.0.1`，不暴露公网端口；工作端默认不开放 22 端口入站。
- 调试 Chrome 使用独立的 `--user-data-dir`；`chrome-restart` 和 `-StopChrome` 只结束该 profile 的进程。
- 机器相关信息不纳入仓库：配置、扩展和笔记见[用户文件](#用户文件)；运行状态和日志（`working/.state/`、`working/*.log`）已被 git 忽略。
- 推理端通过 SSH 以用户的 Windows 账户执行命令；该账户是管理员时，会话同样具有管理员权限。能登录推理端并读取其 SSH 私钥的人即可控制工作端。请保护推理端账户，不使用时运行 `stop-bridge.cmd` 断开隧道，或设置 `tunnelIdleHours` 让桥接在空闲时自动停止。
- 工作端授权推理端公钥时加上 `restrict`：该密钥不能转发端口或 agent，也不能分配 pty。

## 卸载

工作端（管理员 PowerShell）：

```powershell
.\working\stop-bridge.ps1 -StopChrome -TerminateMutagen           # 断开隧道、删除同步会话、关闭调试 Chrome
Unregister-ScheduledTask LocalOffload-ChromeCDP -Confirm:$false
Remove-Item "$env:USERPROFILE\Desktop\local-offload bridge.lnk" -ErrorAction SilentlyContinue
```

然后从 `C:\ProgramData\ssh\administrators_authorized_keys`（管理员账户）或 `~\.ssh\authorized_keys` 中删除推理端的公钥。扩展和本机笔记位于 `%USERPROFILE%\.local-offload`，不再需要时删除。OpenSSH Server、Mutagen 和 Chrome 可按需卸载。

推理端：

```bash
claude mcp remove -s user chrome-devtools
# 删除 ~/.ssh/config 中 "# >>> local-offload working-side >>>" 与 "# <<< local-offload working-side <<<" 之间的内容
rm -rf ~/.config/local-offload ~/.claude/skills/local-offload   # 同时删除推理端的本机笔记，如需保留请先备份
```
