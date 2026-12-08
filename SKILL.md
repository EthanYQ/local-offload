---
name: local-offload
description: Offload heavy frontend work from this small 2C2G Linux host (the reasoning side) to the user's Windows workstation (the working side) over an SSH reverse tunnel. Use whenever a task would run vite, npm run build/dev, tsc, webpack, a bundler, tests that need a browser, or Chromium; whenever you need to start, stop or read logs of the Vite dev server; and whenever you must look at a page, take a screenshot, check console errors, or verify Three.js / WebGL rendering on a real GPU. Also use it, on either side, to deploy, set up, check or repair the local-offload bridge.
---

# local-offload

## Names: working side and reasoning side

"Local" and "remote" mean opposite machines to the user and to you, so this skill never
uses them for the two machines. Use these names, in replies to the user too:

| Name | What it is | Today | Repo folder | Shell names |
| --- | --- | --- | --- | --- |
| **working side** | the user's workstation: runs builds, the dev server, GPU Chrome and other tools; opens the tunnel | Windows (PowerShell scripts) | `working/` | `$WORK`, `WORK_*`, `workingProjectPath` |
| **reasoning side** | where Claude Code runs, edits code and decides what to run | small Linux server | `reasoning/` | `REASONING_*`, `reasoningHost`, `reasoningProjectPath` |

When the user says "local" they mean the working side; "remote" or "server" means the
reasoning side. Name the platform (Windows, Linux) only for platform facts such as
PowerShell, the Windows desktop or `cmd.exe`.

## First: which side are you on?

Decide from the OS, never from memory or a cached note:

- **Windows** (`uname` says MINGW/MSYS, or `$IsWindows`): you are on the **working side**.
  The offload rules below do not apply here; this machine runs builds itself. Use this
  skill only to deploy or repair the bridge: follow
  [references/deploy-working.md](references/deploy-working.md).
- **Linux**: you are on the **reasoning side**. Everything below applies. If the user asks
  to set up, finish or repair the bridge, or `reasoning/probe.sh` shows failures you cannot
  fix with the playbook, follow [references/deploy-reasoning.md](references/deploy-reasoning.md).

Bridge health is never stored: probe it (`probe.ps1` / `probe.sh`, read-only, seconds).
The only persistent state is the inputs: `working/config.local.json` on the working side
and `~/.config/local-offload/reasoning.env` here.

## On the reasoning side

This host has 2 CPUs and 2 GB RAM. The working side (discrete GPU, plenty of RAM) is
reachable through a reverse tunnel that the working side opens:

| On this host | Goes to (working side) | Use |
| --- | --- | --- |
| `ssh working-side` (`127.0.0.1:2222`) | OpenSSH Server | run `working/run-task.ps1` tasks |
| `http://127.0.0.1:9222` | GPU Chrome, CDP | browser MCP `chrome-devtools` |
| project directory | same project on the working side | Mutagen two-way sync, ~1-2 s |

`$WORK` below is `~/.claude/skills/local-offload/reasoning/work-task.sh` (or `reasoning/work-task.sh`
inside this repo). It wraps `ssh working-side … run-task.ps1` with the right quoting and
returns the task's exit code (255 means SSH itself failed).

## Rules

1. **Never run heavy Node work on this host.** No `vite`, `npm run dev|build|preview`,
   `tsc`, `webpack`, `esbuild`/`rollup` builds, `vitest`/`jest`/`playwright test`,
   `npx playwright install`, or any Chromium on this host. They OOM this machine and can take
   the session down with them. `node_modules` is not synced, so dependency changes are
   installed on the working side too: `$WORK --cmd 'npm install'`. Editing files, `git`, `grep`, `jq` and small scripts are fine here.
2. **All compute goes through `$WORK`.** Use a named task when one exists; use `--cmd` for
   anything ad hoc. Never hand-write `ssh working-side '…pwsh… "…"'` with nested quotes:
   `--cmd` sends the command as Base64, so nothing gets re-quoted by bash, cmd.exe or pwsh.
   If the command contains `'` or spans lines, pass it on stdin so bash leaves it alone:
   `$WORK --cmd - <<'PS'` … `PS`.
3. **Look at pages only through the `chrome-devtools` MCP.** It drives the working side's Chrome
   over CDP. Do not install or launch a browser here. The bridge does not start Chrome;
   start it on demand: run `~/.claude/skills/local-offload/reasoning/chrome-ready.sh` before
   the first browser call of a task, and again whenever an MCP call fails to connect
   (`ECONNREFUSED`, `fetch failed`, "Could not connect"). It returns in milliseconds when
   Chrome is already up, so it is cheap to call.
   **Never take focus on the user's desktop:** do not pass `bringToFront: true` to
   `select_page`; the Chrome window keeps rendering behind their windows, so nothing needs
   it in front. Use `new_page` normally (it switches the tab, not the user's window).
4. The dev server URL is `http://127.0.0.1:5173` **as seen from the working side**. Open it in the
   MCP browser; do not `curl` it from this host (the tunnel does not forward 5173).
   Vite is also started on demand: just open or reload the page. Only when that fails with
   `net::ERR_CONNECTION_REFUSED` run `$WORK dev-start`, then retry.

## Tasks

```bash
WORK=~/.claude/skills/local-offload/reasoning/work-task.sh
$WORK chrome-status            # is the debug Chrome up? (always exits 0; read "CDP : healthy")
$WORK chrome-start             # start GPU Chrome in the desktop session (no-op if up)
$WORK chrome-restart           # kill + restart the debug Chrome only (WebGL context lost)
$WORK chrome-gpu               # exit 0 if WebGL uses the hardware GPU, 2 if SwiftShader
$WORK dev-start [-WaitSec 60]  # start Vite detached; returns once 5173 listens
$WORK dev-stop                 # stop that Vite
$WORK dev-logs [-Lines 200]    # tail working/vite.log
$WORK sync-status              # Mutagen: exit 0 watching, 2 conflicts, 1 paused/broken
$WORK sync-resume              # resume a paused session and flush once
$WORK sync-flush               # push edits made here to the working side now (else Mutagen takes up to ~10 s)
$WORK host-repair              # re-point the Chrome scheduled task (headless, takes no focus) and the desktop shortcut at this checkout
$WORK self-update              # git pull --ff-only the working side's skill checkout (refuses if it has uncommitted changes)
$WORK typecheck                # project tasks from config.local.json (also: build)
$WORK --list                   # every task name the working side knows
$WORK --cmd 'npm run lint -- --fix'   # ad hoc PowerShell, runs in the project root
```

Config tasks (`typecheck`, `build`, ...) and `--cmd` flush Mutagen first, so they always see
the edits you just made here; `--cmd '…' -NoFlush` skips that (~0.2 s) when the command
does not read project files. `-Isolated` runs `--cmd` in its own pwsh process.

Full task contract and exit codes:
[references/quoting-and-tasks.md](references/quoting-and-tasks.md).

## Keep the loop fast

There are two channels to the working side, with very different costs:

| Channel | Cost per call | Use it for |
| --- | --- | --- |
| Browser MCP (CDP straight through the tunnel) | ~0.1-0.5 s | everything you can see in the page: reload, console, `evaluate_script`, screenshots |
| `$WORK` (SSH + PowerShell on the working side) | ~1-1.5 s fixed (one reused SSH connection), before the command itself runs | starting things, type checks, builds, file operations |

So:

- **Iterate through the browser, not through `$WORK`.** Each try is: edit → Mutagen + HMR
  → `list_console_messages` / `evaluate_script` / `take_screenshot`. No `$WORK` call per
  iteration. Mutagen picks up an edit here within ~1-8 s (it rescans fully only every
  10 s); if the page still shows the old version, `$WORK sync-flush` and reload rather
  than waiting.
- **Run `$WORK typecheck` / `$WORK build` at checkpoints**, after a batch of related edits,
  not after every edit. Vite's overlay already shows syntax and import errors.
- **One `$WORK --cmd` for several steps** (separate with `;`), never one call per step.
- **Never poll with `$WORK` in a loop.** Put the loop inside a single `--cmd` (as
  `verify-bridge.sh` does for sync probes), or wait here for a file Mutagen brings back.

## Edit → sync → verify loop

1. Edit files in the project directory on this host.
2. Nothing to wait for before `$WORK` checks: they flush Mutagen first. Before looking at
   the page, give HMR a moment; if it still shows the old version, `$WORK sync-flush`.
3. Verify on the working side:
   - types: `$WORK typecheck`; production build: `$WORK build`.
   - running app: with the MCP (Chrome: `chrome-ready.sh` first; Vite: started on
     `ERR_CONNECTION_REFUSED` only, see rule 4):
     `list_pages` → reuse the tab on `127.0.0.1:5173` with `navigate_page` (`type: "reload"`)
     or open one with `new_page` (`url: "http://127.0.0.1:5173", timeout: 60000`; the
     first cold Vite load can exceed the 10 s default).
     Page tools need the numeric `pageId` that `list_pages` shows.
   - `list_console_messages` → no `[error]` entries and no Vite overlay;
     `take_screenshot` (pass `filePath` under `/tmp` to keep the image out of context,
     then Read it if you need to look) to confirm the visual change.
4. Report what you saw: exit codes, console errors, and what the screenshot shows.

For 3D scenes also confirm the page renders on the real GPU before judging visuals:
[references/webgl-verification.md](references/webgl-verification.md).

## Git: one working tree, two repositories

Each side has its own `.git`; Mutagen syncs the files but not `.git`. So a commit, branch
switch or reset on one side leaves the other side's repository behind, and that side then
shows the changes as uncommitted. `reasoning/git-align.sh` (in `~/.claude/skills/local-offload`)
moves the side that is behind to the same commit and branch without touching any file.

- Run git here, as usual (it is fast and native). Run `git-align.sh`:
  - **before you commit**: the user may have committed on the working side (an IDE,
    SourceTree); committing here first would record their changes a second time;
  - **after every git command that moves HEAD** here: commit, switch/checkout, pull, merge,
    rebase, reset, `stash pop`.
- A `$WORK` result starting with `[local-offload] 两端 git HEAD 不同` means the two
  repositories differ: run `git-align.sh` before trusting a check that depends on history.
- Exit 2 means a decision for the user: the histories diverged, the behind side moved
  more recently (a deliberate reset aligning would undo), or the side to move has staged
  changes. Show them its message; never force it.
- Both repositories use `core.autocrlf=input`, so checkouts have identical bytes and CRLF
  becomes LF on commit. `probe.sh` warns `git-eol` when that is missing: `git-align.sh --eol`.
- Push from either side; each side fetches `origin` itself.

## Recovery playbook

| Symptom | Do this |
| --- | --- |
| `ssh: connect to host 127.0.0.1 port 2222: Connection refused`, or 9222 dead | The tunnel is down (reboot, logoff, network). Only the working side can reopen it: ask the user to double-click **local-offload bridge** on the Windows desktop (`working\start-bridge.cmd`). Once they say it is up, run `reasoning/probe.sh` and carry on; fix anything else it reports yourself. |
| Page blank, Vite overlay, or `dev-start` says the process exited | `$WORK dev-logs -Lines 200`, fix the error, then `$WORK dev-stop; $WORK dev-start`. |
| `dev-start` says the port is busy but the page will not load | `$WORK dev-stop` then `$WORK dev-start`. |
| Console shows `WebGL: CONTEXT_LOST_WEBGL`, `THREE.WebGLRenderer: Context Lost`, or the canvas goes black / MCP calls hang | `$WORK chrome-restart`, then reopen the page with `new_page`. Old `pageId`s are gone after a restart. |
| Renderer is SwiftShader / `software: true` | Chrome was started outside the desktop session. `$WORK chrome-restart`; if it persists, tell the user (they must be logged in at the Windows desktop). |
| `chrome-start` times out | The Windows user is not logged in interactively, or the `LocalOffload-ChromeCDP` scheduled task is missing: `$WORK host-repair`, retry, then tell the user. |
| User says windows lose focus while you work | `$WORK host-repair` (an old task flashes a console). Never use `bringToFront`. |
| `probe.sh` warns `versions` (working-side checkout behind this one) | `$WORK self-update` (fast-forward only; exit 2 = the working side has uncommitted changes: tell the user, never overwrite them). If the working side is *ahead*, `git pull --ff-only` here instead. |
| Edited file not visible on the working side after `$WORK sync-flush` | `$WORK sync-status`. Exit 1 (paused/erroring): `$WORK sync-resume`. Exit 2 (conflicts): show the user the conflicting paths and ask which side wins. No session at all: ask for the desktop double-click. |
| `probe.sh` warns `git` (project repositories differ) | `reasoning/git-align.sh`. Exit 2: show the user its message and ask. |
| `exit 255` from `$WORK` | SSH failed (tunnel or key). Run `verify-bridge.sh`. |

When something looks wrong, look before guessing: `reasoning/probe.sh` (read-only, ~5 s)
says which piece is down and how to fix it; `reasoning/verify-bridge.sh` (~20 s) also
proves a Mutagen round trip and the hardware GPU.
