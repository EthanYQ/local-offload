# 项目与配对

本文说明配对、项目选择和项目同步的工作方式，供维护和排查桥接的人阅读。agent 读取精简版 [references/projects.md](../references/projects.md)。

桥接可服务任意数量的项目。一个项目是推理端的一个目录与工作端的一个目录**配对**而成，每对目录有独立的 Mutagen 会话（`local-offload-<工作端路径的哈希>`）。git 仓库只在推理端；工作端目录是不含 `.git` 的构建镜像（见 [SKILL.md](../SKILL.md) 和 [architecture.md](architecture.md#git只在推理端)）。

## 项目列表

工作端的 `working/config.local.json` 保存项目列表：

```json
{
  "reasoningHost": "my-server",
  "workingDevRoot": "D:\\Develop\\Projects",
  "reasoningDevRoot": "/home/ubuntu/projects",
  "mirrorRoot": "",
  "projects": [
    { "name": "my-app", "workingPath": "D:\\Develop\\Projects\\local-offload-mirror\\my-app", "reasoningPath": "/home/ubuntu/projects/my-app" },
    { "name": "site", "workingPath": "D:\\Develop\\Projects\\local-offload-mirror\\site", "reasoningPath": "/home/ubuntu/projects/site",
      "devServerPort": 5174, "tasks": { "typecheck": "npx vue-tsc --noEmit" } }
  ],
  "tasks": { "typecheck": "npm run typecheck", "build": "npm run build" }
}
```

- `workingDevRoot` / `reasoningDevRoot`：部署时选定的两端开发目录。`workingDevRoot\<目录名>` 是用户自己的检出，`pair.sh --copy` 从中复制依赖，但不会与它配对。
- `mirrorRoot`（可选）：镜像根目录。local-offload 在工作端创建或配对的每个目录都放在这里，目录名即项目名：`<mirrorRoot>\<name>`，与用户自己的仓库分开。未设置时为 `<workingDevRoot>\local-offload-mirror`。可以使用环境变量（`%USERPROFILE%\...`）。
- 每个项目的 `devServerPort`、`tasks` 和 `services` 均为可选；项目内的 `tasks`、`services` 覆盖顶层的同名条目。`pair.sh`（经 `project-add`）为新项目分配一个其他项目和服务都未使用的 `devServerPort`。
- `base`（可选）：该项目是另一个项目的工作空间（git worktree），按“顶层 → 基础项目 → 自身”的顺序合并 `tasks` 和 `services`。
- `ports`（工作端维护）：服务名 → 端口，记录为避免与其他项目冲突而另配的端口（见 [tasks.md](tasks.md#服务)）。
- `syncOnStart`：v1.15.0 起不再使用。需要保持同步的项目写入扩展的 `syncProjects`，见[同步会话](#同步会话)。配置中仍有该字段时，`start-bridge.ps1` 和 `probe.ps1` 给出警告；改写项目列表时原样保留，由用户删除。
- `syncIgnores`（`pair.sh` 维护）：项目同步不包含的子目录，即仓库之内的 worktree。
- `maxServices`（顶层，可选）：同时运行的服务数上限；未设置或为 0 时不限制。服务见 [tasks.md](tasks.md#服务)。
- 项目列表由 `pair.sh`（经 `project-add`）维护，无需手动编辑。解除配对：`work-task.sh project-remove -Project <name>`（结束其同步会话，两端目录保留）。

## 任务在哪个项目中运行

`work-task.sh` 发送当前目录的 git 顶层目录（不是 git 仓库时发送当前目录）。工作端在包含该目录的已配对项目中运行项目任务（`--cmd`、配置任务、`svc-*`、`dev-*`、`sync-*`）。`--project <name>`（或 `LOCAL_OFFLOAD_PROJECT=<name>`）按名称指定项目。目录不属于任何已配对项目时，退出码为 4 并输出 `UNPAIRED=<目录>`；此时 `--cmd` 改在用户主目录中运行，避免文件落入错误的项目。

所有项目的服务可以同时运行（`svc-list -All`）。每个项目的服务都有自己的端口，一个项目的 `svc-*` 不会停止或复用其他项目的服务。

## 工作空间：git worktree

每个工作空间（主检出，或 `git worktree add` 建立的 worktree）是一个独立项目：有自己的项目名、镜像目录、Mutagen 会话、服务和端口。

- 在尚未配对的 linked worktree 中运行 `pair.sh --init`，或第一次运行项目任务（`work-task.sh` 自动调用 `pair.sh --init`），且主检出已配对时，自动配对：
  - 项目名：worktree 的目录名；不以主项目名开头时为 `<主项目>-<目录名>`（`A-Z a-z 0-9 . _ -` 以外的字符换成 `-`）。`--name` 可指定。
  - 工作端目录：`<mirrorRoot>\<项目名>`；从主项目的工作端目录复制 `node_modules` 和 `dist`（同 `--copy`，超过 1 GiB 时退出码 14）。
  - 登记 `base=<主项目>`：沿用主项目的 `tasks` 和 `services`，每个服务另配端口，`pair.sh` 输出这些端口。
- 主检出未配对时，worktree 与普通目录一样配对（退出码 10 / 11）。
- worktree 一律建在仓库同级的 `<父目录>/<仓库名>-<名字>`，不建在仓库之内（包括 `.claude/worktrees/…`），不论由谁创建：
  - Claude Code：`setup-claude.sh` 注册的 WorktreeCreate hook 让 `EnterWorktree`、`claude --worktree` 建在同级目录；WorktreeRemove hook 删除时同时清理配对。会话的 worktree 由插件 `local-offload-worktrees`（`reasoning/claude-plugin`）调用同样的脚本创建和删除，并向 Claude Code 报告其中未提交的文件和未发布的提交：`ExitWorktree` 直接删除干净的 worktree，否则列出内容并拒绝。会话恢复（`--resume`）后，Claude Code 不再查询插件，只能保留 worktree，再用 `git worktree remove` 删除。
  - agent 的命令：`guard-bash` hook 拒绝把 worktree 建到或移到仓库之内。
  - 用户在终端中创建的：git 无法拦截。`pair.sh` 拒绝配对位于仓库之内的 worktree（退出码 2），并给出 `git worktree move` 命令；SessionStart 的状态行同样提示。
- 仓库之内仍有 worktree 时（规则之前建立的，或用户手动建立的），外层项目的同步不包含它：`.claude/` 本来就不同步；其他位置由外层项目每次 `pair.sh --init` 时按 `git worktree list` 写入 `syncIgnores`，并重建外层项目的会话。
- `work-task.sh` 在 linked worktree 中按名称（已配对项目缓存中与该目录完全相同的项目）调用，不会落到包含它的外层项目。
- 构建输出目录写成 `%TEMP%\{{project}}-public` 这样的形式，各工作空间的产物互不覆盖。
- 收尾：删除 worktree（`git worktree remove`）后，在任意目录运行 `pair.sh --prune`：停止推理端目录已不存在的工作空间的服务，结束其同步，从配置中删除，并删除其工作端目录（仅限镜像根目录之内）。推理端目录仍在时，在其中运行 `pair.sh --unpair --delete-mirror`。`pair.sh --init` 和 `--status` 会提示目录已不存在的工作空间。

## 配对：`reasoning/pair.sh`

在推理端的项目目录中运行。

| 命令 | 作用 |
| --- | --- |
| `pair.sh --init` | 项目初始化，skill 开始在该项目中工作时运行。已配对：恢复项目的 Mutagen 会话，没有会话时创建（首次同步方式同下）；会话进入 watching 后退出码 0，冲突 13，错误 1。未配对：与 `--status` 相同。启动桥接不会启动任何项目的会话 |
| `pair.sh --status` | 0 已配对 / 10 未配对，`workingDevRoot` 下有同名的非空目录（用户自己的检出；此时默认 `pair.sh --copy`）/ 11 未配对，没有同名目录或为空。同时输出该目录的内容概况（是否为 git 仓库、有无未提交改动）。已配对但工作端目录仍有 `.git` 时，输出 `project-detach-git` 命令；已配对但目录在镜像根目录之外时，提示 `pair.sh --relocate` |
| `pair.sh --clone` | 与 `<mirrorRoot>\<name>` 配对 |
| `pair.sh --with '<path>'` | 与指定的工作端目录配对；该目录须位于镜像根目录之内，否则退出码 2 |
| `pair.sh --copy` | 与 `<mirrorRoot>\<name>` 配对，并从 `workingDevRoot\<name>` 复制 `node_modules` 和 `dist`（见下文）；`--large-ok` 允许复制超过 1 GiB |
| `pair.sh --relocate` | 已配对、目录在镜像根目录之外的项目：把整个目录移到 `<mirrorRoot>\<name>`，再重建同步会话（见下文） |
| `pair.sh --unpair [--delete-mirror]` | 解除当前目录的配对：停止服务，结束同步，从配置删除；`--delete-mirror` 同时删除工作端目录（仅限镜像根目录之内） |
| `pair.sh --prune` | 在任意目录运行：解除推理端目录已不存在的 worktree 工作空间的配对，并删除其工作端目录。其他项目只列出，不处理 |
| `--name <name>` | 目录名已被占用，或含 `A-Z a-z 0-9 . _ -` 以外的字符时，指定项目名 |

`--keep` 已移除，使用时退出码为 2。推理端目录不必是 git 仓库，也不必有提交。

agent 对各退出码的处理见 [references/projects.md](../references/projects.md)：退出码 10 和 11 由 agent 告知用户后直接配对（`--copy`、`--clone`）；退出码 14 由用户决定。

### 配对的步骤

1. 工作端执行 `project-prepare`。目录不存在时创建。目录中有任何内容（文件、`.git`）时，整个目录移到同级的 `<path>.local-offload-bak-<yyyyMMdd-HHmmss>`，原位置换成空目录；`pair.sh` 输出备份路径：“moved the folder's old contents to <folder> (nothing deleted)”，配对随后失败时输出 “the folder's old contents are in <folder>”。先停止在该目录中运行的服务。不删除任何内容：须告知用户旧文件的位置。
2. `project-add` 在 `config.local.json` 中登记这对目录。
3. 首次同步（见下文），之后会话以 `two-way-resolved` 模式运行。
4. 项目有 `package.json` 时提示运行 `npm install`（使用 `--copy` 时，只在没有复制 `node_modules` 时提示）。

### 复制配对（`--copy`）

适用于用户仍在使用的工作端检出（有自己的 `.git` 和 `node_modules`）：`pair.sh --copy` 与新目录 `<mirrorRoot>\<name>`（或 `--with '<path>'` 指定的镜像根目录内的目录）配对；`--copy-from '<path>'` 指定另一个复制来源。不移动任何内容：新目录必须不存在或为空（否则输出 `REFUSED=`）。`project-prepare -CopyFromB64` 创建该目录，并用 `robocopy` 把检出中任意深度（`.git` 内除外）的 `node_modules` 和 `dist` 复制到相同位置；链接（pnpm、workspaces）保持为链接。目标位于检出内部的绝对链接（pnpm 的 junction）改为指向新目录中的相同位置；其他链接仍指向原目标。无法修改的链接计入 `COPY_WARNING=`。输出 `COPIED=`（复制的目录，以 `;` 分隔）和 `COPY_WARNING=`（只复制了一部分的目录；配对继续，`pair.sh` 提示运行 `npm install`）。

创建任何内容之前，`project-prepare` 先统计这些目录的大小（`COPY_BYTES=`；不跟随链接）。`pair.sh` 传入 `-CopyLimitBytes` 1 GiB：超过时，`project-prepare` 输出 `COPY_TOO_LARGE=`（相关目录）并以退出码 3 退出，`pair.sh` 输出大小并以退出码 14 退出，不创建任何内容。`pair.sh --copy --large-ok` 照常复制。其余内容（包括源代码）在首次同步时从推理端传入，因此过时的检出不会把文件同步回推理端。检出本身只被读取，仍是普通的 git 仓库。

退出码：0 已配对；2 拒绝（目标是文件、不在镜像根目录之内、与已配对项目的目录重叠、该推理端目录已配对，或名称已占用）；14 复制量超过 1 GiB（`--large-ok`）；13 首次同步有冲突；1 错误，例如旧目录中的文件被编辑器或开发服务器占用（`project-prepare` 输出 `ERROR=…`；关闭该程序后重新运行）。

### 迁入镜像根目录（`--relocate`）

在早期版本中配对的项目，或目录在镜像根目录之外的项目，`pair.sh --status`、`--init` 和 `probe.sh`（`working-mirror`）都会给出警告。在推理端的项目目录中运行 `pair.sh --relocate`，步骤如下：

1. 工作端执行 `project-relocate`：停止项目的服务，结束其 Mutagen 会话，把整个目录移到 `<mirrorRoot>\<name>`（同一个卷上的一次改名，要么完成，要么完全不动），并改写 `workingPath`。项目的其他设置（`devServerPort`、`tasks`、`services`）保持不变。
2. 按首次同步的方式重建会话（见下文）。

目标目录已有内容、目录与镜像根目录不在同一个卷上时，拒绝迁移（退出码 2），不移动任何内容。移动失败时（例如文件被占用），目录保持原样；会话此时已经结束，运行 `pair.sh --init` 可以恢复。不删除任何内容。

### 首次同步

会话先以 Mutagen `two-way-safe` 模式创建并刷新一次。工作端目录起初为空，冲突很少；两端都存在且内容不同的文件会被报告，而不是由工作端覆盖。此时 `pair.sh` 以退出码 13 退出并列出冲突：`(alpha)` 是工作端的副本，`(beta)` 是推理端的副本。由用户决定保留哪一份，删除另一份，再运行 `work-task.sh --project <name> sync-create`。没有冲突时，`pair.sh` 把会话重建为 `two-way-resolved`（所有项目的运行模式）。

### 旧版本遗留的工作端 `.git`

单仓库配对之前配对的项目，工作端目录中可能仍有 `.git`。`probe.sh` 对当前项目发出 `working-git` 警告。先确认工作端仓库中没有推理端缺少的内容（未推送到任何地方的提交），有则先推送。然后运行 `work-task.sh --project <name> project-detach-git`，它把该 `.git` 移到 `%USERPROFILE%\.local-offload\git-backups\<name>-<yyyyMMdd-HHmmss>\.git` 并输出路径（`MOVED_TO`）。

`node_modules` 和 `dist` 不同步：配对后在工作端安装依赖（`work-task.sh --project <name> --cmd 'npm install'`）。

## 同步会话

- 桥接是全局的：`start-bridge.ps1`（桌面双击）只启动 Mutagen 守护进程（在桌面会话中启动，使经 SSH 创建的会话可用），自身不启动任何项目的会话。`stop-bridge.ps1`（以及空闲自动关闭）暂停所有项目的会话。
- 在项目目录中运行 `pair.sh --init`（项目初始化）恢复该项目的会话，没有会话时创建（此时 `sync-resume` 输出 `SESSION=missing`）。
- 扩展（例如在工作端写入文件的工具）需要某个项目保持同步时，在它的 `extension.json` 中用 `syncProjects` 列出该项目：启动或重启桥接、看门狗重连、`ext-start` 和 `ext-reload` 时恢复它的会话，见 [extending.md](extending.md#保持项目同步)。只恢复，不创建。桥接停止期间会话仍然暂停。
- 推理端可用的命令：`sync-status`、`sync-resume`、`sync-flush`、`sync-pause`、`sync-create`（重建；谨慎重新同步时加 `-SyncMode two-way-safe`）。
- `probe.ps1` 为每个项目显示一项 `sync:<name>` 检查；会话暂停或不存在时为 `info`（在该项目下次初始化之前属于正常），扩展的 `syncProjects` 列出的项目为 `warn`。
