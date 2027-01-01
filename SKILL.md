---
name: local-offload
description: Offload heavy frontend work from this small Linux host (the reasoning side, "R side") to the user's Windows workstation (the working side, "W side") over an SSH reverse tunnel. Use whenever a task would run vite, npm run build/dev, tsc, webpack, a bundler, tests that need a browser, or Chromium; to start, stop or read logs of the Vite dev server; to look at a page, take a screenshot, check console errors, or verify Three.js / WebGL rendering on a real GPU. Also use it when starting work in a project folder (to pair it with the working side), to connect other working-side tools such as a Blender MCP (extensions), and, on either side, to deploy, set up, check or repair the local-offload bridge. Also use it whenever a request assumes the user's own computer, even if it names neither Windows nor the bridge (a Windows path, "my computer", 本机, a desktop app, Downloads, a screenshot, PowerShell, installing or fixing something there); the user sits at the working side, this host is a headless server.
---

# local-offload

## Sides

- **Working side**: the user's Windows workstation. Runs builds, dev servers, the GPU Chrome and other tools; opens the tunnel. The user's "local".
- **Reasoning side**: this Linux host, where you run and edit code. The user's "remote" or "server".
- Short forms: **W side** = working side, **R side** = reasoning side. The user may say only these.
- Say "working side" / "reasoning side" (or W side / R side), never "local" / "remote", in replies too.
- The user sits at the working side. A request that only makes sense on a Windows desktop means the working side: do not look for it on this host or ask which machine; go through the bridge. Pairing is only for project work, not for reading a file or checking a setting there.
- Exceptions: a path inside a paired project's mirror means the reasoning-side copy; edit that one. Writing Windows code or answering a general Windows question needs no bridge.

Decide the side from the OS, never from memory:

- **Windows** (`uname` says MINGW/MSYS): working side. The rules below do not apply; use this skill only to deploy or repair the bridge: [references/deploy-working.md](references/deploy-working.md).
- **Linux**: reasoning side; everything below applies. To set up, finish or repair the bridge, or when `reasoning/probe.sh` shows failures [references/recovery.md](references/recovery.md) does not fix: [references/deploy-reasoning.md](references/deploy-reasoning.md).

Bridge health is never stored: probe it (`reasoning/probe.sh`, read-only, ~5 s).

## When the bridge is down

Both sides: **never reach the other host another way without the user's consent.** The bridge is the only route: no other address, port, account or ssh alias, no LAN, VPN, remote desktop, cloud relay or new tunnel, and no searching for one, not even for a quick read-only check. An urgent task is not consent; consent covers only the route and the task the user named. A `RESCUE_PORT` that `bridge-restart.sh` prints is part of the bridge.

If the work needs the bridge: wait for it to reconnect by itself (normally within 2 minutes; on the reasoning side `sleep 90` once, then `reasoning/probe.sh`). Still down: tell the user what is blocked, ask them to double-click **local-offload bridge** on the Windows desktop, and wait. Meanwhile do only work that does not need the other host.

## Rules

1. **No heavy work here** (vite, tsc, builds, test runners, browsers: 2 GB host). Run them with `$WORK`; the `guard-bash` hook refuses them here. Editing, `git`, `grep`, `jq` and small scripts are fine. `node_modules` is not synced: `$WORK --cmd 'npm install'`.
2. **All access to the working side goes through `$WORK`**: a named task when one exists, else `--cmd` (PowerShell). Never run `ssh`, `scp`, `sftp` or any other direct connection to the working side; the `guard-bash` hook refuses it. A command with `'` or several lines goes on stdin: `$WORK --cmd - <<'PS'` … `PS`. The `guard-bash` hook also refuses PowerShell that deletes files or names a function like an alias (`rd`): [references/quoting-and-tasks.md](references/quoting-and-tasks.md#deletions-and-function-names).
3. **Pages only through the `chrome-devtools` MCP** (the working side's GPU Chrome). Never install or launch a browser here. The `guard-chrome` hook starts Chrome before the first browser call. Never pass `bringToFront`; `new_page` is fine (it does not take the user's window). If an MCP call still cannot connect (`ECONNREFUSED`, `fetch failed`), run `~/.claude/skills/local-offload/reasoning/chrome-ready.sh` and retry.
4. **A dev server is `http://127.0.0.1:<port>` on the working side** (this workspace's ports: `$WORK svc-list`). Open it in the MCP browser, never `curl` it here. `new_page` / `navigate_page` to that URL starts the service; `reload` does not: on `net::ERR_CONNECTION_REFUSED` run `$WORK svc-start`, then retry. Service ports are not forwarded here: call an API with `$WORK --cmd 'Invoke-RestMethod http://127.0.0.1:<port>/…'`.
5. **Browser tabs: only your workspace's.** Other sessions share the debug Chrome. Touch (navigate, reload, emulate, close) only tabs on your own workspace's ports; open a new tab rather than reuse another's.
6. **The network proxy is private.** The state (direct / set / invalid) is always fine: `reasoning/proxy.sh status`, `$WORK --cmd 'pwsh -NoProfile -File "$HOME\.claude\skills\local-offload\working\proxy.ps1" status' -NoFlush`. Read or show the details (`proxy.url`, proxy variables, git/npm proxy settings) only when the user explicitly asks; then start the Bash command with `LOCAL_OFFLOAD_ALLOW_PROXY_READ=1`. Never write proxy or other network details (hosts, IPs, ports) into trackers, notes, commits or docs. Only the user sets a proxy: ask them to run `reasoning/proxy.sh set` or `working\proxy.ps1 set`.

## Tasks

```bash
WORK=~/.claude/skills/local-offload/reasoning/work-task.sh   # returns the task's exit code; 255 = SSH failed
$WORK --cmd 'npm run lint -- --fix'      # ad hoc PowerShell in the project root
$WORK typecheck / build                  # config tasks; --list shows every task
$WORK svc-start [-Service api]           # start a service (default dev = Vite); returns once its port listens
$WORK svc-stop [-Service api] [-All] · svc-logs [-Lines 200] · svc-list [-All]   # this workspace's services and ports
$WORK chrome-start · chrome-restart · chrome-gpu   # chrome-gpu: 0 hardware, 2 SwiftShader
$WORK sync-flush · sync-status · sync-resume       # Mutagen for this project
$WORK projects                           # paired projects, ports, base project
$WORK --project <name> <task>            # another project than the current folder's
$WORK --timeout <s> <task>               # stop after s seconds (exit 124)
```

Config tasks and `--cmd` flush Mutagen first (`-NoFlush` skips it when the command reads no project files). Every task, parameter and exit code, and `--cmd` quoting: [references/quoting-and-tasks.md](references/quoting-and-tasks.md).

## Edit → verify loop

A browser MCP call costs ~0.3 s, a `$WORK` call ~1.5 s: iterate through the browser.

1. Edit files here, in the paired project folder. Mutagen carries an edit over in ~1-8 s; if the page still shows the old version, `$WORK sync-flush` and reload.
2. `list_pages` → reuse the tab on the dev server (`navigate_page`, `type: "reload"`), or `new_page` with `timeout: 60000` (a cold Vite load exceeds the 10 s default). Page tools take the numeric `pageId`.
3. `list_console_messages`: no `[error]`, no Vite overlay. `take_screenshot` with `filePath` under `/tmp`, then Read the file if you need to look.
4. At checkpoints (after a batch of edits, not every edit): `$WORK typecheck`, `$WORK build`.
5. Report exit codes, console errors and what the screenshot shows.

Batch steps into one `--cmd` (`;`). Never poll with `$WORK` in a loop: put the loop inside one `--cmd`.
3D scenes: confirm the hardware GPU before judging visuals: [references/webgl-verification.md](references/webgl-verification.md).

## Projects: init before you work

Each project here is paired with a working-side folder and has its own sync. The bridge starts no project's sync (except projects an extension lists in `syncProjects`). Run `~/.claude/skills/local-offload/reasoning/pair.sh --init` in the project folder before the first `$WORK` work there this session, and whenever `$WORK` exits 4 (`UNPAIRED=`) or a flush warns that the sync is not running.

| Exit | Do this |
| --- | --- |
| 0 | carry on |
| 10 | Tell the user you are pairing with the printed folder in the mirror root (their own checkout of the same name stays as it is; its `node_modules` and `dist` are copied), then `pair.sh --copy`. |
| 11 | Tell the user you are pairing with the printed path, then `pair.sh --clone`. |
| 13 | Files differ on both sides: [references/projects.md](references/projects.md#first-sync-conflicts-exit-13). |
| 14 | The copy is over 1 GB: tell the user the size, ask: `pair.sh --copy --large-ok`, or another way ([references/projects.md](references/projects.md)). |
| 2, 1 | Refused / error: show the message. |

**Each workspace is a project**: the main checkout and every git worktree have their own mirror, sync, services and ports. Worktrees live next to the repository (`<parent>/<repo>-<name>`), never inside it. In a worktree, `pair.sh --init` (or the first `$WORK` call) pairs it from its base project without asking; tell the user the name and ports it prints. After `git worktree remove`: `pair.sh --prune`. Details: [references/projects.md](references/projects.md#workspaces-one-pairing-and-one-set-of-ports-each).

A successful `--copy` / `--clone` leaves the sync running; no second `--init` is needed. If `pair.sh` warns that the folder is outside the mirror root, run `pair.sh --relocate` and tell the user where the folder went. When `pair.sh` prints "moved the folder's old contents to <folder>", tell the user that path. Then run the `npm install` it suggests.

Git lives only here; the working-side folder is a build mirror without `.git`. Never run git commands that change anything there. Build tools that read git find no repository there: `HUSKY=0`, pass versions in through an environment variable.

## Showing files to the user

A static file the user should look at (image, SVG, video, PDF): copy it to the working side as soon as it is written, without being asked, and give the user the printed path:

```bash
~/.claude/skills/local-offload/reasoning/deliver.sh <file>...   # prints DELIVERED=<working-side path>
```

Not for screenshots you take only to check a page. Exit 255 or 1: give the user the path here instead and see [references/recovery.md](references/recovery.md).

## Extensions

Other working-side tools (Blender MCP, a local service) reach this host through an `extension.json` per tool. `$WORK ext-list` · `$WORK ext-reload` (after editing one) · `$WORK ext-start -Extension <name>` (exit 2: ask the user to start it; never start GUI tools yourself). To add one: [docs/extending.md](docs/extending.md).

## Read more when

- Something fails (refused port, unexpected exit code, black page, stale sync, a probe warning): [references/recovery.md](references/recovery.md).
- The user asks to update local-offload, or agrees after the session-start line names a new release: [references/updating.md](references/updating.md).
- Before troubleshooting a machine, when you learn a fact about one, or before editing a checkout of this skill: [references/user-files.md](references/user-files.md).
- Pairing beyond the table above (another folder, conflicts, a working-side `.git`): [references/projects.md](references/projects.md).
