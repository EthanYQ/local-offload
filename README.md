# local-offload

简体中文 | [English](README.en.md)

让小内存 Linux 服务器（**推理端**）上的 agent（Claude Code）使用 Windows 工作站（**工作端**）的 GPU 与内存：Vite、`tsc` 和构建在工作端执行，页面与 WebGL 在工作端的 GPU Chrome 中验证，推理端只负责推理和编辑代码。工作端仅支持 Windows。

本仓库同时是：

- **部署工具**：`working/`（工作端脚本，PowerShell 7）与 `reasoning/`（推理端脚本，bash）。
- **Claude Code skill**：仓库根目录即 skill 目录，克隆到 `~/.claude/skills/local-offload` 即完成安装。推理端的 agent 依据 `SKILL.md` 把重负载交给工作端；工作端的 Claude Code 用它部署和修复桥接。

仅使用现有组件，不引入自定义代理：Windows OpenSSH Server、SSH 反向隧道、Mutagen、Chrome DevTools Protocol、Windows 计划任务和 [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp)。

### 术语

“本地”和“远程”对用户和对 agent 指向相反的机器，因此本项目按角色命名两台机器：

| 名称 | 说明 | 平台 | 仓库目录 | 脚本中的名称 |
| --- | --- | --- | --- | --- |
| **工作端**（working side，简称 W side） | 工作站：运行构建、开发服务器、GPU Chrome 等工具，并建立隧道 | Windows | `working/` | `$WORK`、`WORK_*`、`workingDevRoot`、`workingPath` |
| **推理端**（reasoning side，简称 R side） | agent 编写代码和命令的主机 | Linux（小服务器） | `reasoning/` | `REASONING_*`、`reasoningHost`、`reasoningDevRoot`、`reasoningPath` |

仅在描述平台本身（PowerShell、Windows 桌面、cmd.exe）时使用 Windows / Linux。

## 工作原理

<p align="center"><img src="docs/assets/architecture.zh.svg" alt="local-offload 工作原理：工作端通过 SSH 反向隧道把 OpenSSH 与 GPU Chrome 暴露给推理端，Mutagen 双向同步项目目录" width="100%"></p>

设计细节（Session 0 与 GPU、进程边界、引号策略、幂等性）见 [docs/architecture.md](docs/architecture.md)。

## 快速开始

### 方式一：由工作端的 agent 部署（推荐）

前提：

- 工作端已安装 Git 和 Claude Code。
- 工作端可以通过 SSH 登录推理端（密码或密钥均可）。

```powershell
git clone https://github.com/EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File $env:USERPROFILE\.claude\skills\local-offload\working\run-task.ps1 -Task self-update   # 切换到最新的发布版本
```

在工作端的 Claude Code 中输入：**“用 local-offload skill 部署桥接”**。部署按 [references/deploy-working.md](references/deploy-working.md) 分阶段进行：先探测两台机器，一次性询问所需信息和安装许可，然后：

1. 记录两端的**开发目录**，生成 `working/config.local.json`。
2. 配置工作端到推理端的免密 SSH。
3. 检查推理端的 git、jq、node 和 Claude Code，并在推理端安装本 skill。
4. 以管理员权限（一次 UAC 确认）安装 OpenSSH Server、Mutagen 和 Chrome，注册计划任务，授权推理端公钥。
5. 启动桥接，确认 Chrome 使用硬件 GPU。
6. 通过 SSH 配置推理端（`reasoning.env`、`Host working-side`、浏览器 MCP）并完成验证。
7. 输出交接消息。在推理端的项目目录中运行 `claude` 并粘贴该消息，推理端的 agent 会检查浏览器 MCP 并配对项目。

需要用户完成的操作：确认 UAC；没有密钥时输入一次推理端密码；首次在推理端登录 Claude Code。

工作端的 skill 必须安装在 `%USERPROFILE%\.claude\skills\local-offload`，原因与检查方法见 [docs/setup-working-side.md](docs/setup-working-side.md#6-skill-的安装位置)。

### 方式二：手动部署

推理端的脚本要经由工作端建立的隧道验证，因此先配置工作端。

工作端（PowerShell 7 的 MSI 版或便携版，不支持 Microsoft Store 版）：

```powershell
cd $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File .\working\setup-host.ps1 -Install -DesktopShortcut -Elevate   # OpenSSH Server、Mutagen、Chrome、计划任务、桌面快捷方式
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost <别名> -WorkingDevRoot <Windows 开发目录> -ReasoningDevRoot <Linux 开发目录>
ssh <reasoningHost> echo ok                                        # 必须免密：Mutagen 和隧道依赖它
pwsh -NoProfile -File .\working\start-bridge.ps1
pwsh -NoProfile -File .\working\handoff.ps1 -Format args            # 输出 setup-ssh-alias.sh 的参数
```

推理端：

```bash
git clone https://github.com/EthanYQ/local-offload.git ~/.claude/skills/local-offload
~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning   # 切换到最新的发布版本
cd ~/.claude/skills/local-offload
reasoning/setup-ssh-alias.sh <handoff.ps1 -Format args 输出的参数>
reasoning/setup-claude.sh    # 全局安装 chrome-devtools-mcp（不下载浏览器）并注册到 Claude Code，安装 hook；然后重启 Claude Code
cd <推理端项目目录> && ~/.claude/skills/local-offload/reasoning/pair.sh --init   # 项目初始化：配对、启动该项目的同步，见“多个项目”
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

开机或重新登录后，在工作端双击桌面上的 **local-offload bridge** 启动器（指向 `working\start-bridge.cmd`，部署时创建，也可用 `setup-host.ps1 -DesktopShortcut` 创建）。它启动同步和隧道，结尾显示两端代理的状态和一条色带：绿色 `OK` 表示已从推理端验证隧道可用，窗口 10 秒后关闭；有警告或失败时保留窗口并显示原因。没有网络时显示红色，网络恢复后自动重连。重复运行是安全的。停止桥接时双击 **local-offload bridge (stop)**（指向 `working\stop-bridge.cmd`，与启动器一同创建）。

连接意外断开（网络中断、睡眠后唤醒）时，看门狗自动重新建立隧道。停止桥接或空闲关闭后不会重连。

设置 `tunnelIdleHours` 后，桥接在空闲该时长后自动停止（默认关闭），判断方法与限制见 [docs/setup-working-side.md](docs/setup-working-side.md#4-启动与停止)。

只有工作端能建立隧道，隧道是推理端访问工作端的唯一通道。桥接是全局环境，不涉及任何项目。隧道建立后，其余维护（Chrome 启动与重启、Vite 等服务的启停、各项目 Mutagen 会话的创建与恢复）由推理端的 agent 完成；隧道没有自动恢复时，它会提示用户重新运行快捷方式。这些操作都在后台执行，不打开窗口、不抢占焦点；调试 Chrome 被其他窗口遮挡时仍正常渲染。

### agent 终端

双击桌面上的 **local-offload agent**（指向 `working\agent-terminal.cmd`）打开 agent 终端。agent 在推理端的 tmux 会话中运行，工作端只显示终端：

- 连接断开时 agent 继续工作，终端自动重连并回到同一个会话。
- 关闭窗口不会结束 agent。再次打开时回到最近使用的、没有窗口的会话，没有则新建，继续该目录最近的对话；这个对话已在别处打开时开始新对话，并提示它在哪里。
- 窗口标题以 `tmux ·` 开头，与普通 SSH 终端区分。其后的 `◐` 表示 Claude Code 正在工作，`✳` 表示空闲或等待用户。
- 结束会话：退出 Claude Code，再在 shell 中运行 `exit`。
- 滚轮翻看输出；拖动鼠标选中即复制；按住 Shift 拖动使用终端自身的选择。

总是新建会话：`pwsh -NoProfile -File <skill>\working\agent-terminal.ps1 -New`（`-Dir`、`-Command` 指定推理端的目录和命令）。没有窗口的会话仍占用推理端内存，用 `reasoning/agent-session.sh --list` 查看，`--kill <会话>` 结束。推理端需要安装 tmux；推理端重启后会话不保留，对话用 `claude --resume` 继续。

agent 终端不经过桥接的隧道，两者各自重连。隧道断开时正在运行的 `$WORK` 命令会失败，恢复后需要重新运行。

### 多个项目

每个项目由推理端和工作端各一个目录组成，每个项目有独立的 Mutagen 会话。

在推理端的 git 仓库中调用 `/local-offload` 时，agent 先做项目初始化：运行 `reasoning/pair.sh --init`。已配对的项目由它恢复（或创建）该项目的 Mutagen 会话；未配对时按结果处理：

| 情况 | 处理方式 |
| --- | --- |
| 工作端开发目录下已有同名且非空的目录 | 询问用户：配对该目录、改用其他目录，或暂不配对 |
| 没有同名目录，或该目录为空 | 在工作端开发目录下创建空目录并配对，首次同步从推理端填充文件 |

配对不会删除数据。工作端目录原有的文件整体移到同级的 `<目录>.local-offload-bak-<yyyyMMdd-HHmmss>`，配对输出会给出该路径。推理端目录不必是 git 仓库。

`$WORK` 任务在当前目录所属的项目中执行。各项目的服务（Vite 开发服务器、API、watcher 等）可以同时运行，可用 `maxServices` 限制数量；浏览器打开某个服务的端口时自动启动它。详见 [docs/projects.md](docs/projects.md)。

### 同步范围

Mutagen 双向同步每个项目目录，排除 `node_modules`、`.git`、`dist` 和 `.claude`。依赖在工作端安装：`reasoning/work-task.sh --cmd 'npm install'`。

### Git

项目的 git 仓库只在推理端。工作端目录是构建镜像，没有 `.git`（Mutagen 不同步 `.git`）。提交、切换分支和推送都在推理端进行；用户可通过 VS Code Remote-SSH 直接查看和编辑推理端的文件。

- 工作端目录中遗留的 `.git` 由 `probe.sh` 以 `working-git` 警告报告；`work-task.sh --project <name> project-detach-git` 把它移到 `%USERPROFILE%\.local-offload\git-backups\`，不删除任何内容。
- 构建时读取 git 的工具（husky、`git describe`）在工作端找不到仓库：husky 用 `HUSKY=0` 跳过，版本号通过环境变量传入。

### 常用命令（推理端）

推理端通过 `reasoning/work-task.sh <任务>` 调用工作端，临时 PowerShell 命令用 `--cmd`；出现问题时先运行 `reasoning/verify-bridge.sh`。全部任务、参数和退出码见 [docs/tasks.md](docs/tasks.md)。

### 把文件交给用户

推理端生成、需要用户马上查看的静态文件（图片、SVG、视频等），由 agent 运行 `reasoning/deliver.sh <文件>...` 复制到工作端的交付目录，并告知用户输出的 `DELIVERED=` 路径。交付目录由推理端 `reasoning.env` 的 `WORK_DELIVER_DIR` 指定（Windows 路径），未设置时为工作端的 `%USERPROFILE%\Downloads`；目录不存在时自动创建。目录中已有同名文件时，新文件改名为 `名称 (1).扩展名`，不覆盖原文件。

### 扩展

其他工具（如 Blender MCP）通过扩展接入。每个工具的 `extension.json` 应放在工作端的扩展目录中（默认 `%USERPROFILE%\.local-offload\extensions`，可用 `config.local.json` 的 `extensionsPath` 修改），声明要转发的端口；然后在推理端运行 `reasoning/work-task.sh ext-reload`。扩展使用独立隧道，主隧道不受影响。本地扩展不受 skill 更新影响。格式、校验规则和 Blender 示例见 [docs/extending.md](docs/extending.md)。

### 网络代理

两端可分别设置网络代理，默认直连。代理地址保存在各自的用户文件 `proxy.url` 中，格式为 `scheme://host:port`（`http`、`socks5` 或 `socks5h`，不含用户名和密码）。

| 端 | 经代理的连接 | 命令 |
| --- | --- | --- |
| 工作端 | 全部连接：任务、`--cmd`、`self-update` 和下载（`HTTP(S)_PROXY`、`ALL_PROXY`）；隧道、Mutagen 和到推理端的所有 SSH 连接（`~/.ssh/config` 顶部的 `ProxyCommand` 托管块，经 Git for Windows 自带的 `connect.exe`） | `pwsh -File working\proxy.ps1 set`、`clear`、`status`、`apply`；设置或清除后重启桥接 |
| 推理端 | 本端发起的外网连接：`self-update.sh`、`release.sh` 和 SessionStart 检查中的 `git fetch`，`setup-claude.sh` 中的 `npm install -g`。不包括 Claude Code 自身的连接和到工作端的调用（经 127.0.0.1 上的隧道） | `reasoning/proxy.sh set`、`clear`、`status` |

- 代理信息属于高一级的隐私信息。agent 未经用户明确同意，不读取、不显示、不修改代理设置，也不把代理或其他网络信息（主机、IP 地址、端口）写入笔记、任务系统、提交或回复。`guard-private` hook 拒绝读取 `proxy.url` 和输出代理变量的命令。
- `status` 命令和两端探针只显示 `direct`、`set` 或 `invalid`，不显示地址。
- 代理端口不响应时，经代理的调用失败，不会改为直连。`reasoning/proxy.sh check` 检查推理端代理端口能否连通（输出 `PROXY=direct`、`reachable`、`unreachable` 或 `invalid`）；`start-bridge` 启动时显示两端代理是否设置、能否连通。
- 代理由用户本人设置：不带 URL 参数运行 `set` 时以不回显方式读取地址。
- `proxy.url` 内容无效时，使用代理的调用直接失败（退出码 1，提示中不含文件内容），不会改为直连。
- npm 不支持 `socks5` 代理；需要 npm 经代理时使用 `http`。

### 更新

对 agent 说“更新 local-offload”即可。agent 运行一条命令，完成两端的更新与检查：

```bash
~/.claude/skills/local-offload/reasoning/self-update.sh   # --channel main：跟踪 main 的最新提交（用于测试）
```

其他会话正在使用桥接时不更新任何一端（`REASONING=busy`，退出码 3），等它们用完再运行；`--force` 立即更新。判断方法见 `reasoning/bridge-users.sh`。

按顺序执行：

1. 推理端副本更新到最新的发布版本；之后的步骤都由更新后的脚本执行。
2. 工作端副本更新到同一版本（`work-task.sh self-update`）。
3. 重新运行 `setup-claude.sh`（hook、浏览器 MCP、`claude` 的 shell 包装函数）。
4. 桥接代码有变化时重启桥接：工作端在桌面会话中先开一条救援隧道（只转发 SSH，10 分钟后自动关闭），再停止并重新启动隧道、看门狗和扩展隧道。项目同步和调试 Chrome 不中断，不出现窗口。重启失败时，agent 通过救援隧道读取日志并处理。
5. 运行 `probe.sh`。

最后几行是 `KEY=value` 结果（`REASONING=`、`WORKING=`、`CLAUDE_RESTART=`、`BRIDGE=`、`PROBE=` 等），含义见脚本开头的说明。hook 或浏览器 MCP 有变化时（`CLAUDE_RESTART=needed`），agent 在当前终端里重启 Claude Code 并继续同一对话：需要通过 `setup-claude.sh` 加入 `~/.bashrc` 的 `claude` 包装函数启动；未通过它启动时，由用户重启一次。只有需要提权的升级步骤（UAC 确认）需要用户操作，见 [CHANGELOG.md](CHANGELOG.md) 中对应版本的 Upgrade。

会话开始时，hook 每天最多在后台取回一次标签；安装落后于最新发布版本时，会话开始的状态行会注明，由 agent 询问用户是否更新。

每一端的更新规则：

- 取回标签，把分支 `release` 快进到最新的 `vX.Y.Z` 标签。分支不存在时从标签创建；副本在 `main` 上时切换到 `release`。
- `main` 上尚未打标签的提交不会进入安装。
- 还没有发布标签时，按分支 `main` 快进（`git pull --ff-only`），并给出提示。
- 有未提交的改动时拒绝执行，退出 2。
- 以下情况不更新、不切换分支，退出 1：副本在其他分支上；本地分支 `release` 含有不在标签中的提交（已分叉）；还没有发布标签时副本处于游离 HEAD。
- 只更新一端：`self-update.sh --only reasoning` 或 `--only working`（不执行其余步骤）。
- 没有 `self-update.sh` 的旧安装，先在推理端运行一次 `git -C ~/.claude/skills/local-offload pull --ff-only`。v1.2.0 及更早版本的 `self-update.sh` 只更新推理端：升级到 v1.3.0 时运行两次。

两端必须使用相同的协议版本，即 `PROTOCOL` 文件中的整数；推理端脚本与 `run-task.ps1` 之间的接口变化时递增。协议变化在 1.x 中递增次版本号（如 `v1.1.0`），并在 CHANGELOG 中注明。两端的探针都会比对协议版本，并显示两端的发布版本（`git describe`，如 `v1.0.0`）；版本可以不同。不一致时探针会给出修复命令（通常是 `self-update`）。重要变化和升级步骤见 [CHANGELOG.md](CHANGELOG.md)。

### 移动工作副本

计划任务、桌面快捷方式和推理端 `reasoning.env` 中的 `WORK_RUN_TASK` 都指向运行桥接的工作端副本，该副本应为 `%USERPROFILE%\.claude\skills\local-offload`。桥接从其他目录运行时，在工作端按以下步骤迁移：

```powershell
$skill = "$env:USERPROFILE\.claude\skills\local-offload"
git clone <仓库地址> $skill                                          # 已安装则跳过
pwsh -NoProfile -File $skill\working\run-task.ps1 -Task self-update   # 切换到最新的发布版本
Copy-Item <旧副本>\working\config.local.json $skill\working\
<旧副本>\working\stop-bridge.cmd                                     # 停止隧道、扩展隧道，暂停同步
pwsh -NoProfile -File $skill\working\run-task.ps1 -Task host-repair   # 计划任务和桌面快捷方式（启动、停止）指向新副本
pwsh -NoProfile -File $skill\working\handoff.ps1 -Format env          # 输出新的 WORK_RUN_TASK
```

然后双击桌面快捷方式启动桥接，并在推理端 `~/.config/local-offload/reasoning.env` 中更新 `WORK_RUN_TASK`。扩展、本机笔记和 Mutagen 会话不在副本中，无需迁移。旧副本此后不再运行桥接，可删除或仅作开发用途。

工作端的项目目录都在镜像根目录（`mirrorRoot`，默认 `<workingDevRoot>\local-offload-mirror`）中，与用户自己的仓库分开。目录在镜像根目录之外的项目，在推理端的项目目录中运行 `pair.sh --relocate` 迁入。

每个工作空间（主检出和每个 git worktree）是一个独立项目，有自己的镜像目录、同步会话、服务和端口。在 worktree 中运行 `pair.sh --init`（或第一次调用 `work-task.sh`）即按主项目自动配对；删除 worktree 后运行 `pair.sh --prune` 清理。见 [docs/projects.md](docs/projects.md#工作空间git-worktree)。

## 用户文件

Skill 仓库只包含预装内容：行为、默认值和模板。属于某台机器或某个用户的内容保存在用户文件中，不纳入仓库，也不受 skill 更新影响：

| 内容 | 工作端 | 推理端 | 仓库中的模板 |
| --- | --- | --- | --- |
| 配置 | `working/config.local.json`（git 忽略） | `~/.config/local-offload/reasoning.env` | `working/config.example.json`；`reasoning.env` 由 `setup-ssh-alias.sh` 生成 |
| 扩展 | `%USERPROFILE%\.local-offload\extensions\` | 无 | `examples/extensions/` |
| 本机笔记 | `%USERPROFILE%\.local-offload\notes.md` | `~/.config/local-offload/notes.md` | `examples/notes.md` |
| 开发者笔记 | `%USERPROFILE%\.local-offload\dev-notes.md` | `~/.config/local-offload/dev-notes.md` | 无 |
| git 备份 | `%USERPROFILE%\.local-offload\git-backups\`（`project-detach-git` 移出的工作端 `.git`） | 无 | 无 |
| 配对前的旧文件 | 项目目录旁的 `<目录>.local-offload-bak-<时间>`（配对时移出的原有内容） | 无 | 无 |
| 网络代理（隐私） | `%USERPROFILE%\.local-offload\proxy.url` | `~/.config/local-offload/proxy.url` | 无；由 `working\proxy.ps1`、`reasoning/proxy.sh` 写入，见[网络代理](#网络代理) |

- **本机笔记**：skill 在该机器上工作所需的信息，包括工具安装位置、安全软件及其允许列表、已知问题与解决方法、用户的决定。Agent 在排查该机器前读取，获得新信息后补充并告知用户；用户也可直接编辑。
- **开发者笔记**：仅在修改 skill 本身时使用，记录约定、测试方法和备忘。Agent 修改 skill 前读取。
- **Git 备份与配对前的旧文件**：桥接从不删除它们。其中可能有在其他地方都不存在的提交或文件；删除前先确认需要的内容已推送或复制到别处。
- 这些文件中不得存放密码、私钥或令牌。
- 代理信息只保存在 `proxy.url` 中，不写入其他文件。

## 文档索引

| 文件 | 读者 | 内容 |
| --- | --- | --- |
| `README.md` | 用户 | 概述、安装、日常使用 |
| `README.en.md` | 用户 | 英文简介 |
| `docs/setup-working-side.md` | 用户 | 工作端各步骤的细节与参数 |
| `docs/troubleshooting.md` | 用户 | 故障排查 |
| `docs/architecture.md` | 用户 | 设计说明 |
| `docs/tasks.md` | 用户 | `run-task.ps1` 的全部任务、参数、输出与退出码 |
| `docs/projects.md` | 用户 | 多项目与配对的工作方式 |
| `docs/extending.md` | 用户 | 扩展：为其他工具（如 Blender MCP）转发端口；示例见 `examples/extensions/` |
| `examples/notes.md` | 用户与 agent | 本机笔记模板 |
| `reasoning/README.md` | 用户 | 推理端脚本一览 |
| `CHANGELOG.md` | 用户 | 重要变化与升级步骤 |
| `SKILL.md` | agent | 每次使用 skill 都读：角色判断、推理端规则、常用任务、编辑→验证流程、项目初始化 |
| `references/deploy-working.md` | agent（工作端） | 从工作端部署的完整流程 |
| `references/deploy-reasoning.md` | agent（推理端） | 推理端收尾、MCP 冒烟测试、推理端先行时的交接 |
| `references/quoting-and-tasks.md` | agent | 任务退出码与 `--cmd` 写法（完整版见 `docs/tasks.md`） |
| `references/webgl-verification.md` | agent | Three.js / WebGL 硬件 GPU 验证 |
| `references/projects.md` | agent | 配对命令与冲突处理（完整版见 `docs/projects.md`） |
| `references/updating.md` | agent | 更新 skill 的结果处理 |
| `references/recovery.md` | agent | 恢复手册：推理端的故障现象与处理 |
| `references/user-files.md` | agent | 用户文件：设置、扩展、本机笔记、开发者笔记 |

## 安全

能控制推理端的人即可控制工作端。信任边界、数据流、降低影响的方法以及桥接不做的事见 [docs/architecture.md 的“威胁模型”](docs/architecture.md#威胁模型)。

- 机器相关信息不纳入仓库：配置、扩展和笔记见[用户文件](#用户文件)；运行状态和日志（`working/.state/`、`working/*.log`）已被 git 忽略。

## 卸载

工作端（管理员 PowerShell）：

```powershell
.\working\stop-bridge.ps1 -StopChrome -TerminateMutagen           # 断开隧道、删除同步会话、关闭调试 Chrome
Unregister-ScheduledTask LocalOffload-ChromeCDP -Confirm:$false
$desktop = [Environment]::GetFolderPath('Desktop')
Remove-Item "$desktop\local-offload bridge.lnk", "$desktop\local-offload bridge (stop).lnk" -ErrorAction SilentlyContinue
```

然后从 `C:\ProgramData\ssh\administrators_authorized_keys`（管理员账户）或 `~\.ssh\authorized_keys` 中删除推理端的公钥。OpenSSH Server、Mutagen 和 Chrome 可按需卸载。

`%USERPROFILE%\.local-offload` 保存扩展、本机笔记和 `git-backups\`；项目目录旁的 `<目录>.local-offload-bak-*` 保存配对前的旧文件。`git-backups\` 和这些备份目录中可能有在其他地方都不存在的提交或文件：删除前先检查（例如在备份的 `.git` 中运行 `git log --branches --not --remotes --oneline` 和 `git stash list`），确认需要的内容已推送或复制到别处。

推理端：

```bash
~/.claude/skills/local-offload/reasoning/setup-claude.sh --remove   # 从 ~/.claude/settings.json 删除 local-offload hooks（先备份该文件），并卸载 worktree 插件
claude mcp remove -s user chrome-devtools
# 删除 ~/.ssh/config 中 "# >>> local-offload working-side >>>" 与 "# <<< local-offload working-side <<<" 之间的内容
rm -rf ~/.config/local-offload ~/.claude/skills/local-offload   # 同时删除推理端的本机笔记，如需保留请先备份
```

## 许可证

[MIT](LICENSE)
