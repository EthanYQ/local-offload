# reasoning/

推理端（Claude Code 运行的 Linux 主机）的脚本。机器相关的值（Windows 用户名、`pwsh.exe` / `run-task.ps1` 路径、默认项目目录）由 `setup-ssh-alias.sh` 写入 `~/.config/local-offload/reasoning.env`，不进仓库。

| 脚本 | 作用 |
| --- | --- |
| `setup-ssh-alias.sh` | 幂等写入 `~/.ssh/config` 的 `Host working-side` 托管块和 `reasoning.env`；验证免密登录；未授权时打印一条调用工作端 `setup-host.ps1 -AuthorizedKeyPath … -FixAuthorizedKeysAcl` 的命令并暂停（`--yes` 时直接失败）。参数缺省时从已有的 `reasoning.env` 读取，所以工作端可以先把 `handoff.ps1 -Format env` 的输出写成 `reasoning.env`，再无参数运行它。`--print-pubkey` 只打印（必要时生成）连工作端用的公钥，不做其他改动 |
| `setup-mcp.sh` | 全局安装 `chrome-devtools-mcp`（跳过浏览器下载），以 `--browserUrl http://127.0.0.1:9222` 注册为 Claude Code MCP；配置相同则不动 |
| `probe.sh` | 只读探针（约 5 秒）：skill 安装与版本、工具、Claude Code、`reasoning.env`、`Host working-side`、隧道端口、`ssh working-side` → `run-task.ps1`、两端 skill 版本是否一致、两端项目仓库是否在同一提交（`git`）及换行设置（`git-eol`）、CDP、浏览器 MCP；失败项给出修复命令，`--json` 机器可读 |
| `chrome-ready.sh` | 按需拉起调试 Chrome：CDP 已通则毫秒级返回；否则 `work-task.sh chrome-start` 并等待 `/json/version` 应答（退出码 0 就绪 / 1 超时 / 3 隧道断开）。浏览器 MCP 首次调用前运行 |
| `verify-bridge.sh` | 五步健康检查：隧道端口、`run-task.ps1 chrome-status`（必要时 `chrome-start`）、CDP 版本、Mutagen 双向往返（当前目录所在的已配对项目，否则 `REASONING_PROJECT`）、`chrome-gpu` 确认独显；任一步失败即非零退出（`--no-gpu` 跳过第 5 步） |
| `work-task.sh` | 调用工作端的 `run-task.ps1`：`work-task.sh <task> [-Lines N] [-WaitSec N]`、`--cmd '<PowerShell>'` 或 `--cmd -`（从 stdin 读，自动 Base64）、`--list`。项目任务在当前目录（git 顶层）所在的已配对项目里运行，`--project <name>` 指定别的项目；目录没有配对时退出 4 |
| `pair.sh` | 把当前目录的项目与工作端的一个目录配对：`--status`（0 已配对 / 10 工作端开发目录下有同名目录 / 11 没有）、`--clone`（克隆到工作端开发目录）、`--with <path>`、两边文件不同时 `--keep reasoning\|working`。另一端未提交的改动先 stash，会丢的分支留 `local-offload-backup/*` 备份分支；首次同步用 two-way-safe，有冲突（退出 13）只报告不覆盖。见 `references/projects.md` |
| `git-align.sh` | 两端各有自己的 `.git`（Mutagen 只同步文件）：把落后一端的分支、HEAD 和暂存区移到另一端的提交，不动文件。历史分叉、落后一端最近刚移动过 HEAD（像是有意的 reset）或要移动的一端有暂存改动时停下（退出 2）。`--check` 只报告；`--eol` 给两端仓库设 `core.autocrlf=input` |
| `migrate-names.sh` | 一次性：把改名（working/reasoning）之前的安装升级到新名称，见 `CHANGELOG.md` |
| `common.sh` | 上述脚本共用的函数，只供 `source` |

环境变量覆盖：`LOCAL_OFFLOAD_ENV`（env 文件路径）、`SSH_CONFIG`（ssh 配置路径）、`NO_COLOR`、`WORK_SSH_MUX=0`（关闭 SSH 连接复用）、`LOCAL_OFFLOAD_PROJECT`（项目名）或 `LOCAL_OFFLOAD_PROJECT_DIR`（推理端项目目录），代替当前目录选项目。

`work-task.sh` 第一次调用时在后台建立一条到 `working-side` 的 SSH 主连接（`ControlPersist` 30 分钟），之后的调用复用它，省掉每次的 TCP、密钥交换和工作端的 Windows 登录。主连接与调用方的输入输出完全分离，不会让 `$(...)` 卡住。
