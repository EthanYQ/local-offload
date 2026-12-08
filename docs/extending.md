# 扩展：给新工具开端口（以 Blender MCP 为例）

Vite、Chrome、WebGL 只是开始。很多工具（Blender MCP、某个数据库、一个本地推理服务）的形态是：**工具本身跑在工作端**（要 GPU、要桌面），**它的 MCP 服务器或客户端跑在推理端**，两者之间走一个 TCP 端口。扩展做的就是把这个端口安全地接过隧道，并且让你的定制在 skill 更新后依然有效。

## 原理

```
推理端 127.0.0.1:<reasoningPort>  ──第二条 SSH 反向隧道──▶  工作端 <workingHost>:<workingPort>
        ▲                                                         ▲
   MCP 服务器（推理端）                                   工具（工作端，如 Blender 插件的 socket 服务）
```

- 每个扩展是一个文件夹，里面一个 `extension.json`，放在**扩展目录**里：默认 `%USERPROFILE%\.local-offload\extensions`，可以用 `config.local.json` 的 `extensionsPath` 改。
- 扩展的端口不加进主隧道（2222 / 9222），而是由**第二条隧道**承载。增删扩展、重载扩展隧道（`ext-reload`）都不会断开主隧道，所以推理端可以自己完成，不用你去双击。
- 双击 **local-offload bridge**（`start-bridge`）时两条隧道一起建立；`stop-bridge` 一起停止。

## 为什么不用 git submodule

你的扩展和 skill 本身是两个更新节奏完全不同的东西。放进 skill 仓库（哪怕是 submodule）：

- 子模块指针是 skill 仓库里的一次提交，你每改一次扩展，工作端副本就变“脏”，`self-update`（只做 fast-forward，有改动就拒绝）会停下来；
- skill 的上游更新会和你的子模块指针冲突；
- 推理端和工作端的副本还要各自同步子模块。

所以扩展放在 skill 仓库**之外**。skill 只读它，从不写它。想给扩展做版本管理，就把扩展目录本身做成你自己的 git 仓库（`git init %USERPROFILE%\.local-offload\extensions`），推到你自己的远程。同理，项目和任务的定制在 `working/config.local.json`（被 git 忽略），也不受更新影响。

兼容性靠 `extension.json` 里的 `schema` 版本号：本版本读 `schema: 1`。以后格式有不兼容的变化，会升到 2，旧版的 skill 会明确报“不支持”，而不是悄悄读错；`CHANGELOG.md` 会写明怎么迁移。

## extension.json（schema 1）

```json
{
  "schema": 1,
  "name": "blender",
  "description": "给人和 agent 看的一句话：这是什么、要谁去启动",
  "enabled": true,
  "forwards": [
    { "port": 9876 },
    { "reasoningPort": 18080, "workingHost": "127.0.0.1", "workingPort": 8080 }
  ],
  "health": { "port": 9876 },
  "start": { "command": "PowerShell 命令", "cwd": "相对扩展文件夹或绝对路径", "waitSec": 30 },
  "stop": { "command": "PowerShell 命令" }
}
```

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `schema` | 是 | 固定为 `1` |
| `name` | 否 | 默认是文件夹名；只能用字母、数字、`.`、`_`、`-` |
| `description` | 否 | 推理端 `ext-list` 和 agent 会显示它；写清楚工具由谁启动 |
| `enabled` | 否 | `false` 时不转发、不能启动，默认 `true` |
| `forwards` | 否 | 端口转发列表。`port` 是两端相同端口的简写；否则 `reasoningPort`（推理端监听，1024-65535）、`workingPort`、`workingHost`（默认 `127.0.0.1`） |
| `health` | 否 | `port`：工作端用来判断工具是否在运行的端口；默认是第一个转发的 `workingPort` |
| `start` | 否 | 在后台启动工具的 PowerShell 命令（字符串，或带 `cwd`、`waitSec` 的对象）。通过 WMI 启动：**没有窗口、不抢焦点**，SSH 会话结束后继续运行，输出写到 `working/ext-<name>.log` |
| `stop` | 否 | 停止命令；没有时，`ext-stop` 结束 `ext-start` 启动的进程树 |

校验规则（不通过的扩展被跳过，`ext-list` 和 `probe.ps1` 会指出原因）：

- 推理端端口不能是主隧道的 `sshReversePort`（2222）和 `cdpPort`（9222）。
- 两个扩展不能用同一个推理端端口：按文件夹名排序，先到者得，后者报错。
- 推理端端口要在 1024 以上，且推理端上没有别的程序占用；否则扩展隧道启动失败（`ExitOnForwardFailure`），原因在 `working/ext-tunnel.log`，主隧道不受影响。
- 工作端的端口一般只监听 `127.0.0.1`，不必在 Windows 防火墙开放：隧道是在工作端本机连接它的。

`start` 只适合**无界面**的程序（服务、CLI、`node` 脚本）。有界面的工具（Blender、Unity）由你自己打开：从后台启动的窗口会出现在错误的会话里，或者抢走你的焦点。这类扩展不写 `start`，`ext-start` 会告诉 agent 请你来启动。

## 推理端怎么用

```bash
WORK=~/.claude/skills/local-offload/reasoning/work-task.sh
$WORK ext-list                      # 扩展、转发、工作端端口是否在监听、扩展隧道状态
$WORK ext-reload                    # 改了 extension.json 之后：按新配置重启扩展隧道
$WORK ext-start -Extension <name>   # 确保转发在；有 start 就后台启动并等端口；没有 start 且未运行时退出 2
$WORK ext-stop -Extension <name>
ss -ltn | grep :<reasoningPort>     # 推理端：转发端口是否在监听
```

MCP 服务器注册在推理端，和工具在工作端的端口无关，只要它连的是 `127.0.0.1:<reasoningPort>`：

```bash
claude mcp add --scope user <name> -- <command> [args]     # 例如 uvx mcp-for-blender
```

推理端是 2C2G：只在推理端运行轻量的 MCP 客户端/桥接进程，重活（渲染、构建、浏览器）都留在工作端。若 MCP 需要 Playwright，设置 `PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1`，不要在推理端下载 Chromium。

## 例子：Blender MCP

[MCP for Blender](https://pypi.org/project/mcp-for-blender/)（`uvx mcp-for-blender`）分两半：Blender 里的插件开一个 socket 服务（默认 `9876`），MCP 服务器连 `localhost:9876`（可用环境变量 `BLENDER_HOST` / `BLENDER_PORT` 改）。

1. **工作端**：安装 Blender 插件（`uvx mcp-for-blender install-addon`），打开 Blender，在插件面板里 Start MCP Server。
2. **工作端**：建扩展（推理端的 agent 可以用 `$WORK --cmd` 替你做）：
   ```powershell
   $dir = "$env:USERPROFILE\.local-offload\extensions\blender"
   New-Item -ItemType Directory -Force $dir | Out-Null
   Copy-Item <skill 副本>\examples\extensions\blender\extension.json $dir
   ```
3. **推理端**：`$WORK ext-reload`，然后 `ss -ltn | grep :9876` 应该看到监听。
4. **推理端**：注册 MCP（只需一次）：`claude mcp add --scope user blender -- uvx mcp-for-blender`，重启 Claude Code。
5. 在推理端的 Claude Code 里调用 `get_addon_status`，应该看到 Blender 版本。

排错：

| `get_addon_status` 的提示 | 意思 | 处理 |
| --- | --- | --- |
| `Connection refused` | 推理端 9876 没有监听：扩展隧道没开 | `$WORK ext-list`，然后 `$WORK ext-reload` |
| `Connection closed before receiving any data` | 转发是通的，但工作端 9876 没人监听 | 请用户打开 Blender 并 Start MCP Server（`ext-list` 显示 `down`） |
| `up_to_date: false` 且有 Blender 版本 | 插件版本和 MCP 服务器不一致 | 在工作端 `uvx mcp-for-blender install-addon`，Blender 里重新启用插件 |

仓库里的另一个例子 `examples/extensions/echo-test` 用 `start` 在后台起一个 node HTTP 服务（工作端 8080 → 推理端 18080），可以用来演示：复制进扩展目录，`$WORK ext-start -Extension echo-test`，推理端 `curl 127.0.0.1:18080`；试完 `ext-stop` 并删掉那个文件夹，再 `ext-reload`。
