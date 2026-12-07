# Windows 工作站配置

README 的[快速开始](../README.md#快速开始)是最短路径；本文是每一步的细节和可选参数。

## 0. 前置条件

- **PowerShell 7，MSI 版或便携版。** 不要用 Microsoft Store 版：它的 `pwsh.exe` 是 App Execution Alias，`sshd` 所在的 Session 0 执行它会报 `Access is denied`。把安装目录放到**机器级 PATH 前部**，改完 PATH 后重启 `sshd`。所有 `local/*.ps1` 都要求 PowerShell 7（`#Requires -Version 7.0`）。
- Windows 用户已交互式登录桌面（GPU Chrome 只能在桌面会话里启动）。
- 能用密钥免密登录远程 Linux（见第 3 步）。

## 1. 初始化宿主：`setup-host.ps1`

```powershell
git clone git@github.com:EthanYQ/local-offload.git
cd local-offload
pwsh -NoProfile -File .\local\setup-host.ps1            # 只检测：pwsh / OpenSSH Server / Mutagen / Chrome，并注册计划任务
pwsh -NoProfile -File .\local\setup-host.ps1 -Install   # 缺什么装什么（管理员 PowerShell）
```

它会注册计划任务 `LocalOffload-ChromeCDP`（Interactive 登录类型、无触发器，只由 `schtasks /run` 按需触发），这样远程唤醒的 Chrome 运行在桌面会话里，能用独显。原因见 [architecture.md](architecture.md#session-0-与显卡隔离)。

可选参数：

| 参数 | 作用 |
| --- | --- |
| `-Install` | 安装缺失组件。OpenSSH Server 优先走 winget 官方 MSI（DISM 可选功能在部分机器上会长时间卡在 CBS）；`sshd` 服务注册丢失时用 `sc.exe create` 重建 |
| `-MutagenInstallDir 'C:\Tools\Mutagen'` | Mutagen 不在 winget 中，默认从 GitHub Releases 下载到 `%LOCALAPPDATA%\Mutagen\bin` 并加入用户 PATH；用它换位置 |
| `-AuthorizedKeyPath <file.pub>` | 把远程 Linux 的公钥加入 `sshd` 实际读取的文件（管理员账户是 `C:\ProgramData\ssh\administrators_authorized_keys`，否则 `%USERPROFILE%\.ssh\authorized_keys`） |
| `-FixAuthorizedKeysAcl` | 把 `administrators_authorized_keys` 的 ACL 修成只允许 Administrators + SYSTEM |
| `-OpenFirewall` | 开放 22 入站。反向隧道只走回环地址，默认不需要；只有局域网 SSH 才加 |
| `-StopSshAgentService` | 停止并改为手动启动系统级 `ssh-agent`。winget 的 OpenSSH MSI 会把它注册为自动启动的 LocalSystem 服务，和 SourceTree 等 GUI 工具的用户级 agent 冲突（`Access is denied`） |
| `-SkipScheduledTask` | 不注册计划任务 |

脚本可重复运行。

## 2. 配置：`local/config.local.json`

```powershell
Copy-Item .\local\config.example.json .\local\config.local.json
notepad .\local\config.local.json
```

该文件已被 git 忽略。也可以跳过这一步：`start-bridge.ps1` 发现文件不存在时，会在交互式终端里询问三个必填项并用模板生成。

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `remoteHost` | 是 | Windows `~/.ssh/config` 里的远程别名，或 `user@ip` |
| `remoteProjectPath` | 是 | 远程 Linux 项目目录（不存在会自动创建） |
| `localProjectPath` | 是 | 本地 Windows 项目目录（绝对路径） |
| `sshReversePort` | 否 | 远程 `127.0.0.1` 上回连本机 22 的端口，默认 `2222` |
| `cdpPort` | 否 | Chrome CDP 端口（本机与远程相同），默认 `9222` |
| `devServerPort` | 否 | Vite 端口，默认 `5173` |
| `chromePath` | 否 | 留空自动查找 Chrome |
| `chromeProfileDir` | 否 | 调试 Chrome 的独立数据目录，默认 `C:\Temp\chrome-remote-dev` |
| `tasks` | 否 | 远程可调用的任务表：`"name": "command"` 或 `"name": { "command": "…", "cwd": "…" }` |

`tasks` 命令可用占位符 `{{devServerPort}}`、`{{localProjectPath}}`、`{{remoteProjectPath}}`。`cwd` 默认是 `localProjectPath`。名为 `dev-start` 的任务会替换内置 Vite 启动命令。

端口改了以后，远程 `~/.config/local-offload/remote.env` 要同步修改，见 [architecture.md](architecture.md#配置的两处来源)。

## 3. Windows → 远程 Linux 的免密登录

Mutagen 和反向隧道都由 Windows 主动 `ssh <remoteHost>`，必须能免密登录：

```powershell
ssh-keygen -t ed25519                     # 已有密钥可跳过
type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <user>@<ip> -p <port> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"
ssh <remoteHost> echo ok                  # 不应再要求密码
```

建议在 Windows 的 `~/.ssh/config` 里给远程主机起别名，并把别名填进 `remoteHost`。

（反方向，远程 Linux → Windows 的密钥由远程端 `remote/setup-ssh-alias.sh` 处理。）

## 4. 启动与停止

```powershell
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
```

1. 创建或恢复 Mutagen 会话（`two-way-resolved`，忽略 `node_modules` / `.git` / `dist` / `.claude`），等待进入 watching；
2. 启动保活 SSH 反向隧道：远程 `127.0.0.1:<sshReversePort>` → 本机 22，远程 `127.0.0.1:<cdpPort>` → 本机 `<cdpPort>`；
3. `-WithChrome`：通过计划任务唤醒调试 Chrome；
4. 从远程侧探测端口监听。

其他参数：`-SkipMutagen`、`-SkipTunnel`、`-ConfigPath`。重复运行不会叠加进程。

```powershell
pwsh -NoProfile -File .\local\stop-bridge.ps1                    # 停隧道、暂停 Mutagen
pwsh -NoProfile -File .\local\stop-bridge.ps1 -StopChrome        # 同时停调试 Chrome（日常 Chrome 不受影响）
pwsh -NoProfile -File .\local\stop-bridge.ps1 -TerminateMutagen  # 删除 Mutagen 会话而不是暂停
```

隧道、Mutagen、调试 Chrome 都是长期进程；重启电脑或注销后需要重新 `start-bridge.ps1 -WithChrome`。

## 日志与状态

都在仓库的 `local/` 下，已被 git 忽略：

| 文件 | 内容 |
| --- | --- |
| `local/ssh-tunnel.log`、`local/ssh-tunnel.err.log` | 反向隧道输出 |
| `local/chrome-cdp.log` | 调试 Chrome 启停 |
| `local/vite.log` | `dev-start` 启动的 Vite（远程用 `win-task.sh dev-logs` 查看） |
| `local/.state/*.json` | 隧道、Vite 的 PID 与启动时间 |
