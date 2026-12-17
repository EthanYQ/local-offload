---
name: local-offload
description: Offload heavy frontend work from this small Linux host (the reasoning side) to the user's Windows workstation (the working side) over an SSH reverse tunnel. Use whenever a task would run vite, npm run build/dev, tsc, webpack, a bundler, tests that need a browser, or Chromium; to start, stop or read logs of the Vite dev server; to look at a page, take a screenshot, check console errors, or verify Three.js / WebGL rendering on a real GPU. Also use it when starting work in a project folder (to pair it with the working side), to connect other working-side tools such as a Blender MCP (extensions), and, on either side, to deploy, set up, check or repair the local-offload bridge.
---

# local-offload

## Names

- **working side**: the user's workstation (Windows only; `working/`, `$WORK`). It runs builds, the dev server, GPU Chrome and other tools, and opens the tunnel. The user's "local" means this.
- **reasoning side**: this host, where you (the agent) run and edit code (Linux; `reasoning/`). The user's "remote" or "server" means this.
- Never call the machines "local" or "remote", in replies too. Name the platform only for platform facts (PowerShell, the Windows desktop, `cmd.exe`).

## First: which side are you on?

Decide from the OS, never from memory or a cached note:

- **Windows** (`uname` says MINGW/MSYS, or `$IsWindows`): you are on the **working side**.
  The offload rules below do not apply here; this machine runs builds itself. Use this
  skill only to deploy or repair the bridge: follow
  [references/deploy-working.md](references/deploy-working.md).
- **Linux**: you are on the **reasoning side**. Everything below applies. If the user asks
  to set up, finish or repair the bridge, or `reasoning/probe.sh` shows failures you cannot
  fix with [references/recovery.md](references/recovery.md), follow [references/deploy-reasoning.md](references/deploy-reasoning.md).

Bridge health is never stored: probe it (`probe.ps1` / `probe.sh`, read-only, seconds).

## Rules (reasoning side)

1. **No heavy work here** (vite, tsc, builds, test runners, browsers: they run this 2 GB host out of memory). The `guard-bash` hook refuses them; run them with `$WORK`. Editing, `git`, `grep`, `jq` and small scripts are fine. `node_modules` is not synced: `$WORK --cmd 'npm install'`.
2. **All compute goes through `$WORK`**: a named task when one exists, else `--cmd` (sent as Base64; never hand-write `ssh working-side '…pwsh…'`). A command with `'` or several lines goes on stdin: `$WORK --cmd - <<'PS'` … `PS`.
3. **Look at pages only through the `chrome-devtools` MCP** (the working side's GPU Chrome over CDP, 127.0.0.1:9222); never install or launch a browser here. The `guard-chrome` hook starts Chrome before the first browser call and refuses `bringToFront`; when an MCP call fails to connect (`ECONNREFUSED`, `fetch failed`, "Could not connect"), run `~/.claude/skills/local-offload/reasoning/chrome-ready.sh`. Use `new_page` normally (it switches the tab, not the user's window).
4. **A project's dev server is `http://127.0.0.1:<port>` as seen from the working side** (its port: last column of `$WORK projects`; 5173 unless set). Open it in the MCP browser; never `curl` it here. `new_page` / `navigate_page` with that URL starts the service on the port (the `guard-chrome` hook runs `svc-start -Port`); `reload` does not: on `net::ERR_CONNECTION_REFUSED` run `$WORK svc-start` (or `-Service <name>`), then retry. Services of several projects, and several per project (config `services`: web, api, watcher), run side by side; `$WORK svc-list` shows them. Their ports are not forwarded here: call an API with `$WORK --cmd 'Invoke-RestMethod http://127.0.0.1:<port>/…'`.
5. **The network proxy is private, a higher tier than other machine facts.** Never read, print or change the proxy of either side (`proxy.url`, proxy variables, git or npm proxy settings) without the user's explicit permission, and never copy proxy details or other network details (proxy, hosts, IP addresses, ports) into issue trackers, notes, commits, docs or replies unless the user asked. The state alone (direct / set / invalid) is fine: `reasoning/proxy.sh status`, `working\proxy.ps1 status`, the probes. The `guard-private` hook refuses the rest; with the user's OK, start the Bash command with `LOCAL_OFFLOAD_ALLOW_PROXY_READ=1`. Only the user sets the proxy: ask them to run `reasoning/proxy.sh set` or `working\proxy.ps1 set` themselves (the URL is read without echo). Default: direct. [references/user-files.md](references/user-files.md#network-proxy).

## Showing files to the user

When you make a static file the user should look at right away (an image, an SVG, a video, a rendered page as PDF), copy it to the working side as soon as it is written, without being asked:

```bash
~/.claude/skills/local-offload/reasoning/deliver.sh <file>...   # prints DELIVERED=<working-side path> per file
```

Then give the user the `DELIVERED=` path. The folder is `WORK_DELIVER_DIR` in `reasoning.env` (default: the working side's `%USERPROFILE%\Downloads`); a file of the same name is never overwritten (`name (1).ext`). Screenshots taken only for you to check a page are not delivered. Exit 255 or 1: the tunnel is down or the copy failed, see [references/recovery.md](references/recovery.md); give the user the path here instead.

## Edit → sync → verify loop

Two channels, very different costs: the browser MCP takes ~0.1-0.5 s a call; `$WORK` (SSH + PowerShell) ~1-1.5 s before the command runs. **Iterate through the browser, not `$WORK`.**

1. Edit files in the paired project folder here.
2. `$WORK` checks flush Mutagen first: no waiting. Before looking at the page, give HMR a moment (Mutagen picks up an edit in ~1-8 s); if it still shows the old version, `$WORK sync-flush` and reload.
3. Verify on the working side:
   - Page: `list_pages` → reuse the tab on `127.0.0.1:5173` with `navigate_page` (`type: "reload"`), or `new_page` (`url: "http://127.0.0.1:5173", timeout: 60000`; a cold Vite load can exceed the 10 s default). Page tools need the numeric `pageId` from `list_pages`.
   - `list_console_messages` → no `[error]` entries and no Vite overlay; `take_screenshot` with `filePath` under `/tmp` (keeps the image out of context; Read it if you need to look).
   - At checkpoints, after a batch of related edits (not after every edit; Vite's overlay already shows syntax and import errors): `$WORK typecheck`, `$WORK build`.
4. Report what you saw: exit codes, console errors, and what the screenshot shows.

Batch several steps into one `$WORK --cmd` (separate with `;`). Never poll with `$WORK` in a loop: put the loop inside one `--cmd`, or wait here for a file Mutagen brings back.
For 3D scenes, confirm the real GPU before judging visuals: [references/webgl-verification.md](references/webgl-verification.md).

## Tasks

```bash
WORK=~/.claude/skills/local-offload/reasoning/work-task.sh   # ssh working-side (127.0.0.1:2222); returns the task's exit code, 255 = SSH failed
$WORK chrome-status            # is the debug Chrome up? (always exits 0; read "CDP : healthy")
$WORK chrome-start             # start GPU Chrome in the desktop session (no-op if up)
$WORK chrome-restart           # kill + restart the debug Chrome only (WebGL context lost)
$WORK chrome-gpu               # exit 0 if WebGL uses the hardware GPU, 2 if SwiftShader
$WORK svc-start [-Service api] [-WaitSec 60]  # start a service detached (default dev = Vite); returns once its port listens
$WORK svc-start -Port 5174     # the service on that port (the caller's project first)
$WORK svc-stop [-Service api]  # stop it; -All: every service of the project
$WORK svc-logs [-Service api] [-Lines 200]    # tail its log
$WORK svc-list                 # every project's services: running/stopped, ports, maxServices
$WORK dev-start / dev-stop / dev-logs         # the same for the dev service
$WORK sync-status              # Mutagen: exit 0 watching, 2 conflicts, 1 paused/broken
$WORK sync-resume              # resume a paused session and flush once
$WORK sync-flush               # push edits made here to the working side now (else Mutagen takes up to ~10 s)
$WORK sync-create              # (re)create this project's Mutagen session; sync-pause pauses it (pair.sh --init starts it)
$WORK projects                 # the paired projects and both dev folders
$WORK --project <name> <task>  # run in that project instead of the current folder's
$WORK host-repair              # re-point the Chrome scheduled task (headless, takes no focus) and the desktop shortcuts (start, stop) at this checkout
$WORK self-update              # the working side's checkout only; to update, run reasoning/self-update.sh (see "Updating")
$WORK typecheck                # project tasks from config.local.json (also: build)
$WORK --list                   # every task name the working side knows
$WORK --cmd 'npm run lint -- --fix'   # ad hoc PowerShell, runs in the project root
```

Config tasks (`typecheck`, `build`, ...) and `--cmd` flush Mutagen first; `--cmd '…' -NoFlush`
skips that (~0.2 s) when the command does not read project files. `-Isolated` runs `--cmd`
in its own pwsh process. `$WORK --timeout <s> …` stops the run and everything it started
after s seconds (exit 124); killing `$WORK` stops them too. Full contract and exit codes: [references/quoting-and-tasks.md](references/quoting-and-tasks.md).

## Projects: pair before you work

Each project is a folder here **paired** with a folder on the working side (normally the
same name, under each side's dev folder), with its own Mutagen session. Project tasks run in
the paired project that contains your current directory (its git top level);
`--project <name>` picks another.

The bridge is global: starting it on the working side touches no project and starts no
project's sync. **Project init** does that: when this skill is invoked in a git repository
here (the first `$WORK` work in that project this session, also whenever `$WORK` exits 4 and
prints `UNPAIRED=`, or a flush warns that the sync is not running), run
`~/.claude/skills/local-offload/reasoning/pair.sh --init` there. It pairs nothing by itself:
for a paired project it resumes (or creates) the project's Mutagen session and exits 0 once
it watches; otherwise it answers like `--status`. The `session-start` hook's
`local-offload:` line (tunnel, CDP, paired or not) is a reminder, not a substitute.

| Exit | Meaning | Do this |
| --- | --- | --- |
| 0 | paired, sync watching | carry on |
| 10 | not paired; the working side has a non-empty folder of the same name | pair with a copy, the default: tell the user you are pairing the project with a new folder `<path>-mirror` that gets that folder's `node_modules` and `dist` (the first sync fills the rest from here; the original stays as it is, `.git` included), then `pair.sh --copy`. Ask first only when the user wants another way: pair with that folder (`pair.sh --with '<path>'`; its contents move to the backup folder `<path>.local-offload-bak-<yyyyMMdd-HHmmss>`), another folder (`pair.sh --with '<other path>'`), or none |
| 11 | not paired; no such folder, or it is empty | tell the user you are pairing the project with the printed path, then `pair.sh --clone` |

Pairing also exits 14 (`--copy` would copy more than 1 GB of `node_modules` and `dist`; nothing
was created: tell the user the size `pair.sh` printed and ask whether to copy anyway, `pair.sh
--copy --large-ok`, or use another way from the row for 10), 13 (the first sync found files that differ on both sides: ask which copy
to keep; `--init` gives it too when the resumed session has conflicts), 2 (refused: show the message) or 1 (an error: show the message). When `pair.sh` prints
"moved the folder's old contents to <folder>", tell the user that backup path. After pairing, run the `npm install` it suggests.
Details: [references/projects.md](references/projects.md).

## Git: only on this side

The project's git repository lives here; the working-side folder is a build mirror with no
`.git` (Mutagen excludes `.git`). Run git here as usual. Never run git in the working-side
folder. If `probe.sh` warns `working-git`, run `$WORK --project <name> project-detach-git` (it moves that
`.git` to a backup folder, nothing is deleted). Tools that read git during a build (husky,
`git describe`) find no repository there: skip husky with `HUSKY=0`, and pass versions in
through an environment variable.

## Extensions: other working-side tools

Tools beyond Vite and Chrome (a Blender MCP, a local service) reach this host through an `extension.json` per tool in the working side's extensions folder; each forwards its ports over a second tunnel.
`$WORK ext-list` (extensions, forwards, tool up?) · `$WORK ext-reload` (after editing one) · `$WORK ext-start -Extension <name>` (exit 2: ask the user to start it; never start GUI tools yourself).
To add a tool for the user (write its `extension.json` with `$WORK --cmd -`, register its MCP here), follow [docs/extending.md](docs/extending.md).

## Updating the skill

When the user asks to update local-offload, or agrees after the `session-start` line named a
new release, run one command; it updates and checks everything:

```bash
~/.claude/skills/local-offload/reasoning/self-update.sh          # --channel main: follow the main tip (testing)
```

It updates this side's checkout, then the working side's, re-runs `setup-claude.sh`,
restarts the bridge when its code changed (through a rescue tunnel, in the working side's
desktop session) and runs `probe.sh`. Read the `KEY=value` lines at the end:

| Result | Do this |
| --- | --- |
| exit 0 | Read the CHANGELOG entries after `REASONING_FROM` up to `REASONING_TO`. Do their Upgrade steps the script does not do; ask the user only for what needs them (a UAC prompt). |
| `REASONING=dirty` / `WORKING=dirty` (exit 2) | That checkout has uncommitted changes, listed above. Tell the user; never overwrite them. |
| `WORKING=unreachable` | The tunnel is down: [references/recovery.md](references/recovery.md), first row; then run the update again. |
| `BRIDGE=failed` / `BRIDGE=stale` | [references/recovery.md](references/recovery.md): the `BRIDGE=` rows. |
| `CLAUDE_RESTART=needed` | The hooks or the browser MCP changed. Finish everything else first, then make `~/.claude/skills/local-offload/reasoning/relaunch-claude.sh "<what to do next>"` the last command of the turn and say Claude Code restarts in this terminal: it ends in 5 s and the same conversation resumes with that prompt. Exit 3: ask the user to restart Claude Code. |

## When to read more

- Something fails (refused port, unexpected exit code, black page, stale sync, a `probe.sh` warning): [references/recovery.md](references/recovery.md).
- Before troubleshooting a machine, when you learn a fact about one, or before editing a checkout of this skill: [references/user-files.md](references/user-files.md) (machine notes, developer notes; never put machine facts or secrets in the checkout).
- Deploying or repairing the bridge: [references/deploy-reasoning.md](references/deploy-reasoning.md) here, [references/deploy-working.md](references/deploy-working.md) on the working side.
- Quoting, task parameters and exit codes: [references/quoting-and-tasks.md](references/quoting-and-tasks.md).
- Three.js / WebGL on the real GPU: [references/webgl-verification.md](references/webgl-verification.md).
