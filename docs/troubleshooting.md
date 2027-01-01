# 故障排查

1. 运行只读探针，查看失败项及其 `fix:` 提示：工作端 `working/probe.ps1 -Reasoning`，推理端 `reasoning/probe.sh`。
2. 需要确认同步和 GPU 时，在推理端运行 `reasoning/verify-bridge.sh`。它按“隧道端口 → ssh + run-task → CDP → Mutagen 往返 → 硬件 GPU”的顺序检查，并在第一个失败处停止。
3. 查看该机器的本机笔记（位置见 README 的[用户文件](../README.md#用户文件)），其中记录了已知问题和解决方法。问题解决后补充记录。

## 隧道与 SSH

| 现象 | 处理 |
| --- | --- |
| 推理端 `127.0.0.1:2222` / `9222` 未监听 | 在工作端运行 `working\start-bridge.cmd`（桌面 “local-offload bridge”）：它从推理端验证隧道，失败时显示原因。查看 `working/ssh-tunnel.err.log`：推理端端口被占用时，`ExitOnForwardFailure` 会使 ssh 立即退出 |
| `start-bridge` 显示红色“桥接未连通” | 按色带下的原因处理：连不上推理端（网络、代理、主机）、端口没有转发到本机（见下一行），或本机 sshd 没有应答（`Start-Service sshd`）。提示会自动重连时不需要再次启动 |
| `start-bridge` 报“另一个 start-bridge.ps1 正在启动桥接” | 看门狗或 `bridge-restart` 正在启动隧道。等它结束后再运行 |
| `remote port forwarding failed for listen port <N>` | 推理端仍有旧的 sshd 会话监听 `127.0.0.1:<N>`（工作端断开时未关闭 TCP 连接）。`start-bridge` 启动隧道前会请推理端清理，失败时再清理一次并重试一次。仍失败时在推理端运行 `~/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh <N>` 查看占用者（`KEPT=` 行），或等推理端 sshd 的保活时限过后重新运行 `start-bridge`；缩短该时限见 [setup-working-side.md 第 3 节](setup-working-side.md#3-工作端到推理端的免密登录) |
| `start-bridge` 报 `ext-tunnel.log` “being used by another process”，或 `probe.ps1` 警告 `untracked` | 有本工具启动的隧道、扩展隧道或看门狗没有状态文件。运行 `working\stop-bridge.cmd`，再运行 `start-bridge.cmd`。`stop-bridge` 报告无法结束的进程时，在“以管理员身份运行”的 PowerShell 中运行 `stop-bridge.ps1`；不要手动 `Stop-Process`：桥接账户是管理员时，未提升的会话无法结束经 SSH 启动的进程 |
| `work-task.sh` 退出码 255 | SSH 失败：隧道断开或公钥未授权。运行 `reasoning/verify-bridge.sh` |
| `setup-ssh-alias.sh` 提示公钥未授权 | 在工作端管理员 PowerShell 中执行它输出的命令（调用 `setup-host.ps1 -AuthorizedKeyPath … -FixAuthorizedKeysAcl`） |
| 执行 `pwsh.exe` 报 `Access is denied` 或 `The system cannot execute the specified program` | 工作端安装的是 Store 版 PowerShell，Session 0 无法执行。安装 MSI 版或便携版，将目录加到机器级 PATH 前部，重启 `sshd`，并用 `setup-ssh-alias.sh --pwsh` 指定其绝对路径 |
| `sshd` 服务不存在，但 `System32\OpenSSH\sshd.exe` 存在 | `sc.exe create sshd binPath= "C:\Windows\System32\OpenSSH\sshd.exe" start= auto`，然后 `Start-Service sshd`（`setup-host.ps1 -Install` 会自动处理） |
| SourceTree 报 `'ssh-agent' failed ... Access is denied` | 系统级 `ssh-agent`（LocalSystem）正在运行，与 SourceTree 的用户级 agent 冲突。在管理员 PowerShell 中运行 `setup-host.ps1 -StopSshAgentService` 停止并禁用它，然后重新打开 SourceTree。桥接不使用该服务 |
| 中文输出乱码 | 所有入口均已设置 UTF-8；确认调用端终端也使用 UTF-8 解码 |
| 经 `ssh working-side` 登录工作端后，再从工作端 `ssh` 推理端时无输出且不退出 | Win32-OpenSSH 客户端在服务会话（Session 0）中的已知行为。`probe.ps1 -Reasoning` 和部署流程须在 Windows 桌面会话中运行（工作端桌面上的 agent 或终端），不要通过 `work-task.sh --cmd` 运行。`work-task.sh` 退出或被结束后，工作端会结束该调用启动的进程（记录在 `working/run-task.log`） |

## agent 终端

| 现象 | 处理 |
| --- | --- |
| 反复显示“与推理端的连接已断开” | 推理端无法连接或公钥未授权：在工作端运行 `ssh <reasoningHost> echo ok` 查看原因。按 Ctrl+C 停止重连 |
| 提示推理端没有 `agent-session.sh` 或 tmux | 更新推理端；安装 tmux（Debian/Ubuntu：`apt install tmux`，需要 root） |
| 新窗口回到了旧会话 | 旧会话没有窗口，被接回。需要新会话时用 `agent-terminal.ps1 -New` |

## Chrome / WebGL

| 现象 | 处理 |
| --- | --- |
| `chrome-start` 超时 | Windows 用户未交互式登录，或计划任务 `LocalOffload-ChromeCDP` 不存在（重新运行 `setup-host.ps1`）。查看 `working/chrome-cdp.log` |
| `chrome-start` 或 `bridge-restart` 报告 `schtasks.exe` 没有正常运行 | 可能被安全软件拦截：查看其日志，确认是误报后按该软件的方式放行。不需要重新运行 `setup-host.ps1` |
| WebGL 上下文丢失、画面变黑、MCP 调用无响应 | `reasoning/work-task.sh chrome-restart`，然后重新打开页面（旧 `pageId` 失效） |
| 渲染器为 SwiftShader（软件渲染）；`chrome-gpu` 退出码 2 | Chrome 不是从桌面会话启动的，或桌面已锁定或注销：`chrome-restart`。判断方法见 [webgl-verification.md](../references/webgl-verification.md) |
| MCP `new_page` 报 `Navigation timeout of 10000 ms exceeded` | Vite 首次启动需要编译依赖，传入 `timeout: 60000` |
| `/mcp` 中没有 `chrome-devtools` | 重新运行 `reasoning/setup-claude.sh`，然后重启 Claude Code |

## Vite 与其他服务

| 现象 | 处理 |
| --- | --- |
| 页面空白、出现 Vite 错误层，或 `svc-start` 报告进程已退出 | `reasoning/work-task.sh svc-logs -Lines 200`（其他服务加 `-Service <服务>`） |
| `svc-start` 报告端口已占用，但页面无法打开 | `reasoning/work-task.sh svc-stop`，然后 `svc-start` |
| `svc-start` 输出 `SERVICES_FULL=` | 已达到 `maxServices`：`svc-list` 查看，停止不再需要的服务，或调大 `maxServices` |
| 两个项目的 dev server 互相替换 | 它们使用同一个端口（v1.5.0 之前配对的项目共用顶层 `devServerPort`）：在 `config.local.json` 里为其中一个项目设置 `devServerPort` |
| `svc-stop` 报告端口被未知进程占用 | 该进程的命令行既不含项目路径也不含 `vite`，脚本不会结束它；需在工作端手动处理 |
| SSH 断开后服务退出 | `svc-start` 通过 WMI `Win32_Process.Create` 脱离 SSH 会话；若被安全软件拦截，查看返回的 `ReturnValue`。不要用 `--cmd` 启动长期运行的进程 |

## Mutagen

| 现象 | 处理 |
| --- | --- |
| 推理端的改动约 10 秒后仍未出现在工作端 | 推理端运行 `reasoning/work-task.sh sync-status`（0 正常 / 1 暂停或出错 / 2 有冲突）。暂停时运行 `sync-resume`；有冲突时在工作端运行 `mutagen sync list` 查看冲突路径 |
| 会话无法进入 watching | 确认工作端可以免密 `ssh <reasoningHost>`（Mutagen 会在推理端自动部署 agent），且项目的 `reasoningPath` 可写 |

## Git

| 现象 | 处理 |
| --- | --- |
| `probe.sh` 报告 `working-git` | 早期版本配对的项目在工作端目录中仍有 `.git`。确认其中没有只存在于工作端的提交后，运行 `reasoning/work-task.sh --project <name> project-detach-git`，`.git` 移到 `%USERPROFILE%\.local-offload\git-backups\`，不删除任何内容 |
| 工作端构建报告找不到 git 仓库（husky、`git describe`） | 工作端目录没有 `.git`。husky 用环境变量 `HUSKY=0` 跳过；版本号在推理端读取，通过环境变量传给构建。见 [architecture.md](architecture.md#构建时读取-git-的工具) |

## 安全软件

| 现象 | 处理 |
| --- | --- |
| 隧道正常，但 `work-task.sh` 返回 255 或无输出；任务启动后立即退出且日志中没有错误；或推理端操作时安全软件告警 | 安全软件可能在拦截桥接。按 [setup-working-side.md 第 7 节](setup-working-side.md#7-安全软件) 将相关程序加入允许列表，并在其日志中允许被拦截的行为；结果记入工作端的本机笔记 |

## 窗口与焦点

| 现象 | 处理 |
| --- | --- |
| 推理端操作时，工作端的窗口偶尔失去焦点 | 工作端 `working\probe.ps1` 的 `schtask` 检查为 warn 时，在推理端运行 `reasoning/work-task.sh host-repair`（无需管理员权限）：计划任务改为经 `conhost --headless` 启动，不再显示控制台窗口 |
| 运行 “local-offload bridge” 后出现标题为 `pwsh.exe` 的 PowerShell 或 Windows Terminal 窗口，关闭后扩展的端口转发断开 | 旧版本在桌面会话中以可见窗口启动扩展隧道。在推理端运行 `reasoning/work-task.sh self-update`，然后运行 `work-task.sh ext-reload` |
