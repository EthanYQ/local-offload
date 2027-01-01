# 扩展：为其他工具转发端口

除 Vite 和 Chrome 外，许多工具（Blender MCP、数据库、本地推理服务）的结构是：**工具运行在工作端**（需要 GPU 或桌面），**其 MCP 服务器或客户端运行在推理端**，两者通过一个 TCP 端口通信。扩展负责经隧道转发该端口。

## 原理

```
推理端 127.0.0.1:<reasoningPort>  ──第二条 SSH 反向隧道──▶  工作端 <workingHost>:<workingPort>
        ▲                                                         ▲
   MCP 服务器（推理端）                                   工具（工作端，如 Blender 插件的 socket 服务）
```

- 每个扩展是扩展目录下的一个文件夹，其中包含一个 `extension.json`。扩展目录默认为 `%USERPROFILE%\.local-offload\extensions`，可用 `config.local.json` 的 `extensionsPath` 修改。
- 扩展端口由**第二条隧道**转发，不加入主隧道（2222 / 9222）。增删扩展或重载扩展隧道（`ext-reload`）不会断开主隧道，因此可由推理端独立完成。
- `start-bridge`（“local-offload bridge”）同时建立两条隧道，`stop-bridge` 同时停止。

## 扩展属于用户文件

- 扩展目录位于 skill 工作副本之外，本地扩展不受 skill 更新影响，`self-update` 也不会将其视为未提交的改动。
- 需要版本管理时，将扩展目录初始化为独立的 git 仓库（`git init %USERPROFILE%\.local-offload\extensions`）。
- 不要将扩展放入 skill 仓库（包括 git submodule）：这会使工作副本出现未提交的改动，导致 `self-update` 拒绝更新。

`extension.json` 的 `schema` 字段标识格式版本，当前版本读取 `schema: 1`。格式发生不兼容变化时版本号递增，旧版 skill 会报告“不支持”而不是错误解析；迁移方法见 `CHANGELOG.md`。

## extension.json（schema 1）

```json
{
  "schema": 1,
  "name": "blender",
  "description": "一句话说明：这是什么工具、由谁启动",
  "enabled": true,
  "forwards": [
    { "port": 9876 },
    { "reasoningPort": 18080, "workingHost": "127.0.0.1", "workingPort": 8080 }
  ],
  "health": { "port": 9876 },
  "start": { "command": "PowerShell 命令", "cwd": "相对扩展文件夹的路径或绝对路径", "waitSec": 30 },
  "stop": { "command": "PowerShell 命令" },
  "syncProjects": ["my-app"]
}
```

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `schema` | 是 | 固定为 `1` |
| `name` | 否 | 默认为文件夹名；只允许字母、数字、`.`、`_`、`-` |
| `description` | 否 | 显示在推理端的 `ext-list` 中，供用户和 agent 阅读；应说明工具由谁启动 |
| `enabled` | 否 | 为 `false` 时不转发、不能启动；默认 `true` |
| `forwards` | 否 | 端口转发列表。`port` 是两端端口相同时的简写；否则使用 `reasoningPort`（推理端监听端口，1024-65535）、`workingPort` 和 `workingHost`（默认 `127.0.0.1`） |
| `health` | 否 | `port`：工作端用于判断工具是否运行的端口；默认为第一个转发的 `workingPort` |
| `start` | 否 | 在后台启动工具的 PowerShell 命令（字符串，或带 `cwd`、`waitSec` 的对象）。经 WMI 启动：**不显示窗口、不抢占焦点**，SSH 会话结束后继续运行，输出写入 `working/ext-<name>.log` |
| `stop` | 否 | 停止命令；未定义时，`ext-stop` 结束 `ext-start` 启动的进程树 |
| `syncProjects` | 否 | 需要保持同步的项目名数组，见[保持项目同步](#保持项目同步) |

校验规则（未通过的扩展会被跳过，`ext-list` 和 `probe.ps1` 会给出原因）：

- 推理端端口不能与主隧道的 `sshReversePort`（2222）或 `cdpPort`（9222）相同。
- 两个扩展不能使用同一个推理端端口：按文件夹名排序，后出现的扩展报错。
- 推理端端口须在 1024 以上，且未被推理端的其他程序占用；否则扩展隧道启动失败（`ExitOnForwardFailure`），原因见 `working/ext-tunnel.log`，主隧道不受影响。之前的扩展隧道断开后残留在推理端的 sshd 监听，在启动前自动清理（见 [setup-working-side.md 第 3 节](setup-working-side.md#3-工作端到推理端的免密登录)）。
- 扩展隧道启动后，从推理端确认每个转发端口可连接（不要求工具正在运行）。未通过时，`start-bridge` 把它列为该扩展的问题，`ext-reload` 和 `ext-start` 返回 1；扩展隧道继续运行。
- 工作端端口通常只需监听 `127.0.0.1`，无需在 Windows 防火墙中开放：隧道在工作端本机连接该端口。

`start` 仅适用于**无界面**程序（服务、CLI、`node` 脚本）。有界面的工具（Blender、Unity）由用户手动打开：后台启动的窗口会出现在错误的会话中，或抢占用户焦点。此类扩展不定义 `start`，`ext-start` 会提示 agent 请用户启动。

## 保持项目同步

桥接停止时暂停所有项目的同步，启动时不恢复。工具在没有 agent 工作时也会在项目目录中写入需要传到推理端的文件时，用 `syncProjects` 列出这些项目（`config.local.json` 中 `projects` 的 `name`）：

```json
{ "schema": 1, "name": "recorder", "syncProjects": ["my-app"] }
```

- 扩展启用且有效时，以下操作恢复这些项目已暂停的会话：启动或重启桥接、看门狗重连、`ext-start`（该扩展）、`ext-reload`（全部扩展）。
- 只恢复，不创建。没有会话时，在推理端的项目目录运行 `pair.sh --init`。
- 每个会话最多等 30 秒。项目未配对、没有会话或恢复失败时只给出警告。
- 只需要同步的扩展可以省略 `forwards` 和 `start`。

## 在推理端使用

```bash
WORK=~/.claude/skills/local-offload/reasoning/work-task.sh
$WORK ext-list                      # 扩展、转发、工作端端口是否监听、扩展隧道状态
$WORK ext-reload                    # 修改 extension.json 后按新配置重启扩展隧道，并恢复 syncProjects 的同步
$WORK ext-start -Extension <name>   # 确保转发存在；有 start 时在后台启动并等待端口；无 start 且工具未运行时退出码为 2
$WORK ext-stop -Extension <name>
ss -ltn | grep :<reasoningPort>     # 推理端：转发端口是否在监听
```

MCP 服务器注册在推理端，连接 `127.0.0.1:<reasoningPort>` 即可：

```bash
claude mcp add --scope user <name> -- <command> [args]     # 例如 uvx mcp-for-blender
```

推理端内存有限，只运行轻量的 MCP 客户端或桥接进程；渲染、构建和浏览器等负载留在工作端。MCP 依赖 Playwright 时，设置 `PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1`，不要在推理端下载 Chromium。

## 示例：Blender MCP

[MCP for Blender](https://pypi.org/project/mcp-for-blender/)（`uvx mcp-for-blender`）由两部分组成：Blender 插件开启 socket 服务（默认端口 `9876`），MCP 服务器连接 `localhost:9876`（可用环境变量 `BLENDER_HOST` / `BLENDER_PORT` 修改）。

1. **工作端**：安装 Blender 插件（`uvx mcp-for-blender install-addon`），打开 Blender，在插件面板中点击 Start MCP Server。
2. **工作端**：创建扩展（也可由推理端的 agent 通过 `$WORK --cmd` 完成）：
   ```powershell
   $dir = "$env:USERPROFILE\.local-offload\extensions\blender"
   New-Item -ItemType Directory -Force $dir | Out-Null
   Copy-Item <skill 工作副本>\examples\extensions\blender\extension.json $dir
   ```
3. **推理端**：运行 `$WORK ext-reload`；`ss -ltn | grep :9876` 应显示监听。
4. **推理端**：注册 MCP（仅需一次）：`claude mcp add --scope user blender -- uvx mcp-for-blender`，然后重启 Claude Code。
5. 让推理端的 agent 调用 `get_addon_status`，应返回 Blender 版本。

排错：

| `get_addon_status` 的错误 | 含义 | 处理 |
| --- | --- | --- |
| `Connection refused` | 推理端 9876 未监听：扩展隧道未运行 | `$WORK ext-list`，然后 `$WORK ext-reload` |
| `Connection closed before receiving any data` | 转发正常，但工作端 9876 无程序监听 | 请用户打开 Blender 并启动 MCP Server（`ext-list` 显示 `down`） |
| `up_to_date: false` 且返回了 Blender 版本 | 插件与 MCP 服务器版本不一致 | 在工作端运行 `uvx mcp-for-blender install-addon`，并在 Blender 中重新启用插件 |

另一个示例 `examples/extensions/echo-test` 用 `start` 在后台运行一个 node HTTP 服务（工作端 8080 → 推理端 18080）：复制到扩展目录，运行 `$WORK ext-start -Extension echo-test`，在推理端执行 `curl 127.0.0.1:18080`。测试完成后运行 `ext-stop`，删除该文件夹，再运行 `ext-reload`。
