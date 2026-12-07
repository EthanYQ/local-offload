# remote/

远程 Linux 端脚本。机器相关的值（Windows 用户名、`pwsh.exe` / `run-task.ps1` 路径、项目目录）由 `setup-ssh-alias.sh` 写入 `~/.config/local-offload/remote.env`，不进仓库。

| 脚本 | 作用 |
| --- | --- |
| `setup-ssh-alias.sh` | 幂等写入 `~/.ssh/config` 的 `Host win-local` 托管块和 `remote.env`；验证免密登录；未授权时打印一条调用 Windows `setup-host.ps1 -AuthorizedKeyPath … -FixAuthorizedKeysAcl` 的命令并暂停（`--yes` 时直接失败） |
| `setup-mcp.sh` | 全局安装 `chrome-devtools-mcp`（跳过浏览器下载），以 `--browserUrl http://127.0.0.1:9222` 注册为 Claude Code MCP；配置相同则不动 |
| `verify-bridge.sh` | 四步健康检查：隧道端口、`run-task.ps1 chrome-status`（必要时 `chrome-start`）、CDP 版本、Mutagen 双向往返；任一步失败即非零退出 |
| `win-task.sh` | 调用 Windows `run-task.ps1`：`win-task.sh <task> [-Lines N] [-WaitSec N]`、`--cmd '<PowerShell>'`（自动 Base64）、`--list` |
| `common.sh` | 上述脚本共用的函数，只供 `source` |

环境变量覆盖：`LOCAL_OFFLOAD_ENV`（env 文件路径）、`SSH_CONFIG`（ssh 配置路径）、`NO_COLOR`。
