# local-offload

[English](README.en.md) | 简体中文

让**推理端**（远程 Linux 服务器，Claude Code 在这里运行）借用**工作端**（你的 Windows 工作站）的独显与内存：Vite / `tsc` / 构建在工作端跑，页面与 WebGL 在工作端的 GPU Chrome 里验证，推理端只负责思考和编辑代码。

这个仓库有两种身份：

- **部署工具**：`working/`（工作端脚本，目前是 Windows PowerShell）和 `reasoning/`（推理端脚本，Linux bash），负责搭桥。
- **Claude Code Skill**：仓库根目录就是 skill 目录，克隆到 `~/.claude/skills/local-offload` 即完成安装。推理端的 Claude Code 按 `SKILL.md` 把重任务交给工作端；工作端的 Claude Code 用它部署和修复桥接。

只复用成熟组件，不自建代理：Windows OpenSSH Server、SSH 反向隧道、Mutagen、Chrome DevTools Protocol、Windows 计划任务、[chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp)。

### 术语

“本地”和“远程”对你和对 Claude 指的是相反的两台机器，所以本项目不用这两个词，而是按角色称呼：

| 名称 | 是什么 | 目前 | 仓库目录 | 脚本里的名字 |
| --- | --- | --- | --- | --- |
| **工作端**（working side） | 你的工作站：跑构建、开发服务器、GPU Chrome 等工具，并建立隧道 | Windows | `working/` | `$WORK`、`WORK_*`、`workingDevRoot`、`workingPath` |
| **推理端**（reasoning side） | Claude Code 运行、编辑代码、决定做什么的地方 | 小内存 Linux 服务器 | `reasoning/` | `REASONING_*`、`reasoningHost`、`reasoningDevRoot`、`reasoningPath` |

只有说平台本身的事（PowerShell、Windows 桌面、cmd.exe）时才写 Windows / Linux。从旧名称升级：见 [CHANGELOG.md](CHANGELOG.md)。

## 工作原理

<p align="center"><img src="docs/assets/architecture.zh.svg" alt="local-offload 工作原理：工作端通过 SSH 反向隧道把 OpenSSH 与 GPU Chrome 暴露给推理端，Mutagen 双向同步项目目录" width="100%"></p>

设计细节（Session 0 与显卡、进程边界、引号策略、幂等性）见 [docs/architecture.md](docs/architecture.md)。

## 快速开始

### 方式一：让工作端的 Claude Code 部署（推荐）

前提：工作端（Windows）已装 Git 和 Claude Code，你能用 SSH 登录推理端（有没有免密都行）。

```powershell
git clone git@github.com:EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
```

然后在工作端的 Claude Code 里说：**“用 local-offload skill 部署桥接”**。它按 [references/deploy-working.md](references/deploy-working.md) 分阶段执行：先探测两台机器的现状，一次性问齐缺少的信息和安装许可，每进入一个阶段告诉你一声，然后：

1. 问你两端各自的**开发目录**（项目放在哪里），写 `working/config.local.json`；
2. 确认工作端 → 推理端免密 SSH（没有密钥时给你一条命令，需要你在自己的终端输一次推理端的密码）；
3. 检查推理端的 git / jq / node / Claude Code，把本仓库装到推理端的 `~/.claude/skills/local-offload`；
4. 一次提权（弹一次 UAC）安装 OpenSSH Server / Mutagen / Chrome、注册计划任务、授权推理端的公钥；
5. 启动桥接，确认 Chrome 用的是独显；
6. 通过 SSH 配好推理端（`reasoning.env`、`Host working-side`、浏览器 MCP）并跑完整验证；
7. 输出一段交接消息。你在推理端的某个项目目录里运行 `claude` 并粘贴它，那边的 Claude Code 会检查浏览器 MCP，并把这个项目和工作端配对。

你只需要做三件 agent 做不了的事：点 UAC、必要时输一次推理端的密码、首次在推理端登录 Claude Code。

已有的工作端副本不必重新克隆，建一个目录联接即可（不需要管理员）：
`New-Item -ItemType Junction -Path $env:USERPROFILE\.claude\skills\local-offload -Target <工作副本>`。
这个联接只在让工作端的 Claude Code 部署或修复桥接时需要；日常运行直接用工作副本里的脚本。

### 方式二：手动

顺序很重要：推理端的脚本要通过工作端建立的隧道来验证，所以先配工作端。

工作端（PowerShell 7；MSI 或便携版，不要用 Store 版）：

```powershell
cd $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File .\working\setup-host.ps1 -Install -DesktopShortcut -Elevate   # OpenSSH Server / Mutagen / Chrome / 计划任务 / 桌面快捷方式
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost <别名> -WorkingDevRoot <Windows 开发目录> -ReasoningDevRoot <Linux 开发目录>
ssh <reasoningHost> echo ok                                        # 必须免密：Mutagen 和隧道都依赖它
pwsh -NoProfile -File .\working\start-bridge.ps1 -WithChrome
pwsh -NoProfile -File .\working\handoff.ps1 -Format args            # 推理端 setup-ssh-alias.sh 要用的参数
```

推理端：

```bash
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload
reasoning/setup-ssh-alias.sh <上一步 handoff.ps1 -Format args 输出的参数>
reasoning/setup-mcp.sh       # 全局安装 chrome-devtools-mcp（不下载浏览器）并注册到 Claude Code
cd <推理端的项目目录> && ~/.claude/skills/local-offload/reasoning/pair.sh --status   # 配对项目，见下文“多个项目”
~/.claude/skills/local-offload/reasoning/verify-bridge.sh   # 隧道端口 → ssh + run-task → CDP → Mutagen 往返 → 独显
```

如果工作端还没授权推理端的公钥，`setup-ssh-alias.sh` 会打印一条在工作端管理员 PowerShell 中执行的命令，然后等你确认。完成后重启 Claude Code，用 `/mcp` 确认 `chrome-devtools` 已连接。

每一步的参数与细节：[docs/setup-working-side.md](docs/setup-working-side.md)、[reasoning/README.md](reasoning/README.md)。

### 随时检查状态

两边各有一个只读探针，几秒钟，失败项下面给出修复命令：

```bash
pwsh -NoProfile -File .\working\probe.ps1 -Reasoning   # 工作端：本机 + 通过 SSH 检查推理端
reasoning/probe.sh                                       # 推理端
```

## 日常使用

工作端只有一件事：开机或重新登录后，**双击桌面上的 “local-offload bridge” 启动器**（指向 `working\start-bridge.cmd`；部署时会创建这个快捷方式，也可以用 `setup-host.ps1 -DesktopShortcut` 补建）。它启动同步和隧道（独显 Chrome 由推理端的 Claude Code 在需要看页面时自己拉起），成功后窗口自动关闭，失败时停住显示原因；重复双击是安全的。要停止就双击 `working\stop-bridge.cmd`。

只有工作端能启动桥接：它建立的隧道是推理端访问工作端的唯一通道。隧道通了以后，其余的维护（Chrome 启动与重启、Vite 启停、Mutagen 恢复）都由推理端的 Claude Code 通过 skill 自己完成；隧道断了它会请你再双击一次。这些操作都在后台进行，不会弹出窗口或抢走焦点；调试 Chrome 被其他窗口挡住时也照常渲染。

多个项目：每个项目是推理端的一个目录和工作端的一个目录配成的一对，各有自己的 Mutagen 会话。你在推理端克隆一个新项目、在那里让 Claude 开始干活时，它根据 skill 运行 `reasoning/pair.sh --status`：工作端开发目录下已有同名目录，就问你是配对它、换一个目录还是先不配对；没有，就告诉你一声，然后克隆到工作端的开发目录（优先从 origin 克隆，连推理端未提交的改动也带过去）。两边的文件不一样时，它会列出差异，问你保留哪一边；让步的一边，未提交的改动先 stash，会丢的分支留一个 `local-offload-backup/*` 备份分支，不删任何东西。`$WORK` 的任务都在当前目录所在的项目里运行；Vite 同一时间只跑一个项目的。细节见 [references/projects.md](references/projects.md)。

同步的范围：Mutagen 双向同步每个项目的目录，但不同步 `node_modules`、`.git`、`dist`、`.claude`。依赖装在工作端（`reasoning/work-task.sh --cmd 'npm install'`）。

git：两端各有自己的仓库，指向同一份（同步的）文件，所以哪一端都可以提交、切分支、推送，比如你在工作端用 SourceTree，Claude 在推理端提交。一端移动了 HEAD 之后，`reasoning/git-align.sh` 把另一端的分支和暂存区移到同一个提交，不改任何文件；历史分叉或像是有意的 reset 时它会停下来问你。两端仓库都设为 `core.autocrlf=input`（`git-align.sh --eol`），检出的换行完全相同，提交时 CRLF 转为 LF；你自己的项目也可以提交一个 `.gitattributes` 把规则固定下来。

手动操作时（在推理端）：

```bash
reasoning/verify-bridge.sh                   # 出问题先跑这个
reasoning/work-task.sh dev-start             # 后台启动 Vite（脱离 SSH 会话）
reasoning/work-task.sh typecheck             # config.local.json 里的任务
reasoning/work-task.sh --cmd 'npm install'   # 临时 PowerShell 命令，自动 Base64
reasoning/work-task.sh --cmd - <<'PS'        # 含单引号或多行的命令从 stdin 传，bash 不再转义
Get-Content 'a b.txt' | Select-String "x"
PS
reasoning/work-task.sh sync-flush            # 刚改的文件立刻同步到工作端（typecheck/build/--cmd 会自动先做）
reasoning/work-task.sh chrome-restart        # WebGL Context Lost 时恢复
reasoning/work-task.sh chrome-gpu            # WebGL 走独显时退出码 0
reasoning/git-align.sh                       # 两端项目仓库对齐到同一提交（--check 只看）
reasoning/pair.sh --status                   # 当前目录的项目有没有配对（--clone / --with <路径> 配对）
reasoning/work-task.sh projects              # 已配对的项目；--project <name> 在别的项目里运行任务
```

全部任务与退出码：[references/quoting-and-tasks.md](references/quoting-and-tasks.md)。

其他工具（比如 Blender MCP）：每个工具的 `extension.json` 应放在工作端的扩展目录里（默认 `%USERPROFILE%\.local-offload\extensions`，可用 `config.local.json` 的 `extensionsPath` 修改），写明要转发的端口，然后在推理端运行 `reasoning/work-task.sh ext-reload`，主隧道不受影响。本地扩展不受 skill 更新影响。格式、校验规则和 Blender 的完整例子见 [docs/extending.md](docs/extending.md)。

更新：在推理端的 skill 目录里 `git pull --ff-only`，再运行 `reasoning/work-task.sh self-update` 让工作端的副本跟上（工作端有未提交的改动时它会拒绝，不会覆盖）。两边必须是同一版本（推理端脚本调用的是工作端的 `run-task.ps1`），两个 probe 都会比对版本。版本之间的重要变化和升级步骤记在 [CHANGELOG.md](CHANGELOG.md)。

不要移动工作端的副本（项目目录可以移动：`project-remove` 后在推理端重新 `pair.sh --with <新路径>`）：计划任务、桌面快捷方式和推理端 `reasoning.env` 里的 `WORK_RUN_TASK` 都指向它。移动后运行 `run-task.ps1 -Task host-repair`（重新指向计划任务和快捷方式），并更新 `WORK_RUN_TASK`。

## 你自己的文件

skill 仓库只放对每个安装都成立的内容：行为、默认值、模板。只属于某一台机器或某一个人的内容放在你自己的文件里，不进仓库，skill 更新也不影响它们：

| 内容 | 工作端 | 推理端 | 仓库里的模板 |
| --- | --- | --- | --- |
| 配置 | `working/config.local.json`（被 git 忽略） | `~/.config/local-offload/reasoning.env` | `working/config.example.json`；`reasoning.env` 由 `setup-ssh-alias.sh` 生成 |
| 扩展 | `%USERPROFILE%\.local-offload\extensions\` | 无 | `examples/extensions/` |
| 本机笔记 | `%USERPROFILE%\.local-offload\notes.md` | `~/.config/local-offload/notes.md` | `examples/notes.md` |
| 开发者笔记 | `%USERPROFILE%\.local-offload\dev-notes.md` | `~/.config/local-offload/dev-notes.md` | 无 |

- **本机笔记**记录只对这台机器成立的事：工具装在哪里、装了什么安全软件、允许列表里加了什么、遇到过的问题和解决办法、你做过的决定。Claude 排查这台机器前先读它，学到新情况时补进去并告诉你；你也可以直接编辑。
- **开发者笔记**只在修改 skill 本身时需要：你的约定、测试方法、备忘。Claude 修改 skill 之前先读它。
- 这些文件里不要放密码、私钥或令牌。

## 文档地图

| 文件 | 读者 | 内容 |
| --- | --- | --- |
| `README.md` / `README.en.md` | 人 | 是什么、怎么装、日常命令（中文 / 英文） |
| `docs/setup-working-side.md` | 人 | 工作端每一步的细节与可选参数 |
| `docs/troubleshooting.md` | 人 | 故障排查 |
| `docs/architecture.md` | 人 | 设计说明 |
| `docs/extending.md` | 人 | 扩展：给其他工具（如 Blender MCP）开端口；`examples/extensions/` 是示例 |
| `examples/notes.md` | 人与 Claude | 本机笔记的模板（见上一节） |
| `reasoning/README.md` | 人 | 推理端脚本一览 |
| `CHANGELOG.md` | 人 | 重要变化与升级步骤 |
| `SKILL.md` | Claude | 术语；判断本机角色；你自己的文件在哪里；推理端规则、编辑→同步→验证循环、恢复手册 |
| `references/deploy-working.md` | Claude（工作端） | 从工作端部署全流程（分阶段、先探测后执行） |
| `references/deploy-reasoning.md` | Claude（推理端） | 推理端收尾、MCP 冒烟测试、推理端先行时如何交接 |
| `references/quoting-and-tasks.md` | Claude（人也可查） | `run-task.ps1` 任务、参数、退出码、Base64 |
| `references/webgl-verification.md` | Claude | Three.js / WebGL 真 GPU 验证步骤 |
| `references/projects.md` | Claude（人也可查） | 多项目与配对（`pair.sh`）的细节 |

## 安全

- 隧道只绑定推理端的 `127.0.0.1`，不暴露公网端口；工作端默认不开放 22 入站。
- 调试 Chrome 使用独立 `--user-data-dir`，`chrome-restart` / `-StopChrome` 只结束该 profile 的进程。
- 机器相关信息不进仓库：配置、扩展和笔记见[你自己的文件](#你自己的文件)；运行状态和日志（`working/.state/`、`working/*.log`）被 git 忽略。
- 推理端通过 SSH 以你的 Windows 账号执行命令；账号是管理员时，会话也是提权的。所以能登录推理端服务器、读到它 SSH 私钥的人，就能以你的身份控制工作端。保护好推理端服务器的账号，不用时双击 `stop-bridge.cmd` 断开隧道。

## 卸载

工作端（管理员 PowerShell）：

```powershell
.\working\stop-bridge.ps1 -StopChrome -TerminateMutagen           # 断开隧道、删除同步会话、关闭调试 Chrome
Unregister-ScheduledTask LocalOffload-ChromeCDP -Confirm:$false
Remove-Item "$env:USERPROFILE\Desktop\local-offload bridge.lnk" -ErrorAction SilentlyContinue
```

再从 `C:\ProgramData\ssh\administrators_authorized_keys`（管理员账号）或 `~\.ssh\authorized_keys` 删掉推理端的那行公钥。扩展和本机笔记在 `%USERPROFILE%\.local-offload`，不再需要时删除。OpenSSH Server、Mutagen、Chrome 是普通软件，按需自行卸载。

推理端：

```bash
claude mcp remove -s user chrome-devtools
# 删除 ~/.ssh/config 里 "# >>> local-offload working-side >>>" 到 "# <<< local-offload working-side <<<" 之间的内容
rm -rf ~/.config/local-offload ~/.claude/skills/local-offload   # 也会删除推理端的本机笔记，需要的话先备份
```
