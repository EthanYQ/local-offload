# reasoning/

推理端（运行 agent 的 Linux 主机）的脚本。机器相关的值（Windows 用户名、`pwsh.exe` 与 `run-task.ps1` 的路径、默认项目目录）由 `setup-ssh-alias.sh` 写入 `~/.config/local-offload/reasoning.env`，不纳入仓库。

| 脚本 | 作用 |
| --- | --- |
| `setup-ssh-alias.sh` | 幂等写入 `~/.ssh/config` 中的 `Host working-side` 托管块和 `reasoning.env`，并验证免密登录。公钥未授权时，输出调用工作端 `setup-host.ps1 -AuthorizedKeyPath … -FixAuthorizedKeysAcl` 的命令并暂停（指定 `--yes` 时直接失败）。省略的参数从已有的 `reasoning.env` 读取，因此工作端可先将 `handoff.ps1 -Format env` 的输出写入 `reasoning.env`，再无参数运行本脚本。`--print-pubkey` 仅输出（必要时生成）连接工作端所用的公钥。`--reasoning-dev-root` 写入推理端开发目录 `REASONING_DEV_ROOT`（SessionStart hook 使用） |
| `setup-claude.sh` | 全局安装 `chrome-devtools-mcp`（跳过浏览器下载），以 `--browserUrl http://127.0.0.1:9222` 注册为 Claude Code 的 MCP 服务器；并在 `~/.claude/settings.json` 中注册 `hooks/` 下的 hook（命令指向已安装的 skill，末尾带 `#local-offload` 标记，重复运行只替换这些条目，其他 hook 保留；修改前备份原文件）。同时安装 `claude-plugin/` 中的插件（用户禁用后保持禁用）。配置一致时不做修改。`--remove`（卸载用）只删除带 `#local-offload` 标记的 hook 条目（先备份）和该插件，不删除 MCP 服务器。旧名 `setup-mcp.sh` 仍可用 |
| `probe.sh` | 只读探针（约 5 秒）：skill 安装与版本、工具、Claude Code、`reasoning.env`、`Host working-side`、隧道端口、`ssh working-side` → `run-task.ps1`、两端协议版本（`protocol`）、当前项目是否已配对（`paired`）、工作端项目目录中是否遗留 `.git`（`working-git`）、CDP、浏览器 MCP、hook 是否已注册（`hooks`）。失败项附带修复命令；`--json` 输出机器可读结果 |
| `chrome-ready.sh` | 按需启动调试 Chrome：CDP 已可用时立即返回；否则运行 `work-task.sh chrome-start` 并等待 `/json/version` 响应，`--timeout`（默认 30 秒）同时涵盖两者（退出码 0 就绪 / 1 超时 / 3 隧道断开）。在首次调用浏览器 MCP 前运行 |
| `verify-bridge.sh` | 五步检查：隧道端口、`run-task.ps1 chrome-status`（必要时 `chrome-start`）、CDP 版本、Mutagen 双向往返（当前目录所属的已配对项目，否则 `REASONING_PROJECT`）、`chrome-gpu` 确认硬件 GPU。任一步失败即以非零码退出；`--no-gpu` 跳过第 5 步 |
| `work-task.sh` | 调用工作端的 `run-task.ps1`：`work-task.sh <task> [-Lines N] [-WaitSec N]`、`--cmd '<PowerShell>'` 或 `--cmd -`（从 stdin 读取，以 Base64 传输）、`--list`。项目任务在当前目录（git 顶层）所属的已配对项目中运行，`--project <name>` 指定其他项目；目录未配对时退出码为 4。`--timeout <秒>` 到时结束本次运行及其启动的所有进程，退出码 124；`work-task.sh` 提前退出或被结束时，工作端同样结束这些进程 |
| `pair.sh` | 项目初始化与配对：`--init`（已配对时恢复或创建本项目的 Mutagen 会话，0 watching / 13 冲突；未配对时同 `--status`）、`--status`（0 已配对 / 10 工作端开发目录下有同名的非空目录 / 11 没有或为空）、`--clone`（配对到镜像根目录下的同名目录 `<mirrorRoot>\<name>`）、`--copy`（同上，并从工作端开发目录下的同名检出复制依赖）、`--with <path>`（镜像根目录内的目录）、`--relocate`（把镜像根目录之外的已配对项目迁入）、`--unpair [--delete-mirror]`（解除配对）、`--prune`（清理推理端目录已不存在的 worktree 工作空间）。在 git worktree 中，`--init` 按主项目自动配成独立的工作空间（自己的镜像、同步和端口）。工作端目录原有内容整体移到同级的 `<path>.local-offload-bak-<yyyyMMdd-HHmmss>`，输出给出该路径，不删除任何内容；随后登记项目并创建 Mutagen 会话，首次同步使用 two-way-safe，有冲突时（退出码 13）只报告不覆盖。git 仓库只在推理端，推理端目录不必是 git 仓库。退出码 2 表示拒绝（目录与其他项目重叠、名称已占用等）。见 `docs/projects.md` |
| `migrate-names.sh` | 一次性迁移：将使用旧名称（local/remote）的安装升级到新名称，见 `CHANGELOG.md` |
| `hooks/guard-bash.sh` | Claude Code PreToolUse hook（Bash）：拒绝在本机运行 vite、tsc、构建、测试运行器和浏览器等重负载命令，提示改用 `work-task.sh`。误判时，以 `LOCAL_OFFLOAD_ALLOW_HEAVY=1 ` 开头的命令一律放行（agent 须先征得用户同意）。另外拒绝把 worktree 建到或移到仓库之内（`git worktree add` / `move`）；拒绝 `$WORK --cmd` 发往工作端的 PowerShell 中与内置别名同名的函数（如 `function rd`），以及 `Remove-Item` 的别名（`rd`、`rm`、`del`、`ri`、`erase`、`rmdir`），用于防止误删；写全名 `Remove-Item` 不受限制（由 `hooks/powershell-scan.sh` 读取脚本；范围与盲区见 `references/quoting-and-tasks.md`）。这两条不受 `LOCAL_OFFLOAD_ALLOW_HEAVY` 影响 |
| `hooks/worktree-create.sh`、`hooks/worktree-remove.sh` | Claude Code WorktreeCreate / WorktreeRemove hook：`EnterWorktree`、`claude --worktree` 和隔离的子 agent 把 worktree 建在仓库同级的 `<父目录>/<仓库名>-<名字>`（分支 `worktree-<名字>`，有 `origin/HEAD` 时从它创建，否则从 `HEAD`），不建在 `.claude/worktrees/`。删除时运行 `git worktree remove`（有改动时不删除），再用 `git branch -d` 删除分支（有未合并的提交时保留分支并提示），最后在后台运行 `pair.sh --prune` |
| `claude-plugin/`、`hooks/worktree-status.sh` | Claude Code 插件 `local-offload-worktrees`，由 `setup-claude.sh` 安装，直接从已安装的 skill 目录加载。处理会话的 worktree（`EnterWorktree`、`claude --worktree`）：用上面两个脚本创建和删除，用 `worktree-status.sh` 报告未提交的文件，以及其他本地分支和远端分支都没有的提交。Claude Code 无法检查由 WorktreeCreate hook 创建的 worktree，`ExitWorktree` 会一律拒绝；有插件时，干净的 worktree 直接删除。子 agent 的 worktree 仍由 hook 创建 |
| `hooks/guard-chrome.sh` | Claude Code PreToolUse hook（`chrome-devtools` MCP）：拒绝 `bringToFront`；每个会话首次调用浏览器前运行 `chrome-ready.sh` |
| `hooks/session-start.sh` | Claude Code SessionStart hook：当前目录位于推理端开发目录（`REASONING_DEV_ROOT`，未设置时取 `REASONING_PROJECT` 的上级目录）下时，在上下文中加入一行状态：隧道与 CDP 端口是否监听、目录是否已配对（读取 `pair.sh` 写入的 `~/.cache/local-offload/paired-projects`）。不使用 SSH，1 秒内完成 |
| `clear-stale-listeners.sh` | 由工作端经自己的 SSH 登录调用（`ssh <reasoningHost> ~/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh <端口>...`），在建立 `ssh -R` 前结束仍占用这些端口的残留 sshd 会话。只结束同一用户、监听 `127.0.0.1:<端口>`、SSH 对端 IP 等于调用方（`SSH_CLIENT`）、且不是调用方自身会话或其上级的 sshd 会话进程。输出 `KEY=value` 行：`CALLER=`、`FREE=`、`CLEARED=`、`KEPT=`（未处理及原因）、`BUSY=`；退出码 0 全部空闲 / 1 仍有端口被占用 / 2 用法错误、没有 `SSH_CLIENT` 或 `ss` 不可用（`ERROR=`） |
| `proxy.sh` | 推理端网络代理：`status`（只输出 `PROXY=direct`、`set` 或 `invalid`）、`check`（代理端口能否连通，3 秒：`PROXY=direct`、`reachable`、`unreachable` 或 `invalid`）、`set [URL]`（不带 URL 时不回显读取）、`clear`。保存在 `~/.config/local-offload/proxy.url`（权限 600），默认直连；见 [README.md 的“网络代理”](../README.md#网络代理) |
| `hooks/guard-private.sh` | Claude Code PreToolUse hook（Bash、Read、Grep、Edit、Write）：拒绝读取或修改 `proxy.url`、输出代理变量或 git、npm 代理设置的命令；用户同意后，以 `LOCAL_OFFLOAD_ALLOW_PROXY_READ=1 ` 开头的 Bash 命令放行 |
| `agent-session.sh` | 在 tmux 中运行 agent，由工作端的 `agent-terminal.ps1` 经 SSH 调用。依次接入：同一 `--client` 之前的会话；目录相同、没有终端的最近会话（`--new` 时跳过）；新会话（`--command`；默认继续该目录最近的对话，已在别处打开时开始新对话）。使用独立的 tmux 服务器（socket `local-offload`，配置 `shell/agent-tmux.conf`），不影响用户自己的 tmux。`--list` 列出会话，`--kill <会话>` 结束会话 |
| `agent-titles.sh` | 由 `agent-session.sh` 在 tmux 服务器中启动，每个服务器一个，随服务器结束。每秒读取 Claude Code 的会话记录（`~/.claude/sessions/<pid>.json`），标出正在工作的会话，窗口标题据此显示 `◐` 或 `✳` |
| `pasta-netns.sh` | 在 pasta 网络命名空间中运行命令（`-- <命令>`），由 `agent-session.sh` 和 `claude` 包装函数调用。会话内看不到主机的连接表，环境变量中没有 `SSH_CLIENT` 和 `SSH_CONNECTION`；用户和 uid 不变；PID 属于独立的命名空间。`--check` 检查本机能否这样运行。`LOCAL_OFFLOAD_NO_PASTA=1` 时调用方不使用它 |
| `setup-pasta.sh` | 以 root 运行一次：安装 passt；在限制非特权用户命名空间的 Ubuntu 24.04+ 上写入并加载 AppArmor 配置。可重复运行 |
| `bridge-users.sh` | 其他会话是否正在使用桥接：有 `work-task.sh` 调用正在运行，或 10 分钟内有过调用或浏览器操作。输出 `USER=` 和 `IN_USE=`；退出码 0 无人使用 / 3 使用中。`self-update.sh` 和 `tools/release.sh` 更新前检查 |
| `common.sh` | 以上脚本共用的函数，仅供 `source` |

环境变量：

| 变量 | 作用 |
| --- | --- |
| `LOCAL_OFFLOAD_ENV` | env 文件路径 |
| `SSH_CONFIG` | ssh 配置文件路径 |
| `NO_COLOR` | 关闭彩色输出 |
| `WORK_SSH_MUX=0` | 关闭 SSH 连接复用 |
| `LOCAL_OFFLOAD_PROJECT` / `LOCAL_OFFLOAD_PROJECT_DIR` | 按项目名或推理端项目目录选择项目，代替当前目录 |
| `LOCAL_OFFLOAD_WORK_TASK` | `pair.sh` 用它代替 `work-task.sh`（测试用） |

`work-task.sh` 首次调用时在后台建立到 `working-side` 的 SSH 主连接（`ControlPersist` 30 分钟），后续调用复用该连接，省去每次的 TCP 连接、密钥交换和工作端的 Windows 登录。主连接与调用方的标准输入输出完全分离，不会阻塞 `$(...)`。
