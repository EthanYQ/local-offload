---
name: local-offload
description: Offload heavy frontend work from this small 2C2G Linux host to the user's Windows workstation over an SSH reverse tunnel. Use whenever a task would run vite, npm run build/dev, tsc, webpack, a bundler, tests that need a browser, or Chromium; whenever you need to start, stop or read logs of the Vite dev server; and whenever you must look at a page, take a screenshot, check console errors, or verify Three.js / WebGL rendering on a real GPU. Also use it, on either machine, to deploy, set up, check or repair the local-offload bridge (Windows workstation or Linux server).
---

# local-offload

## First: which side are you on?

Decide from the OS, never from memory or a cached note:

- **Windows** (`uname` says MINGW/MSYS, or `$IsWindows`): you are the **local**
  workstation. The offload rules below do not apply here; this machine runs builds
  itself. Use this skill only to deploy or repair the bridge: follow
  [references/deploy-local.md](references/deploy-local.md).
- **Linux**: you are the **remote** host. Everything below applies. If the user asks to
  set up, finish or repair the bridge, or `remote/probe.sh` shows failures you cannot fix
  with the playbook, follow [references/deploy-remote.md](references/deploy-remote.md).

Bridge health is never stored: probe it (`probe.ps1` / `probe.sh`, read-only, seconds).
The only persistent state is the inputs: `local/config.local.json` on Windows and
`~/.config/local-offload/remote.env` here.

## On the remote host (Linux)

This host has 2 CPUs and 2 GB RAM. The user's Windows workstation (discrete GPU,
plenty of RAM) is reachable through a reverse tunnel that the workstation opens:

| On this host | Goes to (Windows) | Use |
| --- | --- | --- |
| `ssh win-local` (`127.0.0.1:2222`) | OpenSSH Server | run `local/run-task.ps1` tasks |
| `http://127.0.0.1:9222` | GPU Chrome, CDP | browser MCP `chrome-devtools` |
| project directory | same project on Windows | Mutagen two-way sync, ~1-2 s |

`$WIN` below is `~/.claude/skills/local-offload/remote/win-task.sh` (or `remote/win-task.sh`
inside this repo). It wraps `ssh win-local … run-task.ps1` with the right quoting and
returns the task's exit code (255 means SSH itself failed).

## Rules

1. **Never run heavy Node work on this host.** No `vite`, `npm run dev|build|preview`,
   `tsc`, `webpack`, `esbuild`/`rollup` builds, `vitest`/`jest`/`playwright test`,
   `npx playwright install`, or any local Chromium. They OOM this machine and can take
   the session down with them. `node_modules` is not synced, so dependency changes are
   installed on Windows too: `$WIN --cmd 'npm install'`. Editing files, `git`, `grep`, `jq` and small scripts are fine here.
2. **All compute goes through `$WIN`.** Use a named task when one exists; use `--cmd` for
   anything ad hoc. Never hand-write `ssh win-local '…pwsh… "…"'` with nested quotes:
   `--cmd` sends the command as Base64, so nothing gets re-quoted by bash, cmd.exe or pwsh.
3. **Look at pages only through the `chrome-devtools` MCP.** It drives the Windows Chrome
   over CDP. Do not install or launch a browser here.
4. The dev server URL is `http://127.0.0.1:5173` **as seen from Windows**. Open it in the
   MCP browser; do not `curl` it from this host (the tunnel does not forward 5173).

## Tasks

```bash
WIN=~/.claude/skills/local-offload/remote/win-task.sh
$WIN chrome-status            # is the debug Chrome up? (always exits 0; read "CDP : healthy")
$WIN chrome-start             # start GPU Chrome in the desktop session (no-op if up)
$WIN chrome-restart           # kill + restart the debug Chrome only (WebGL context lost)
$WIN chrome-gpu               # exit 0 if WebGL uses the hardware GPU, 2 if SwiftShader
$WIN dev-start [-WaitSec 60]  # start Vite detached; returns once 5173 listens
$WIN dev-stop                 # stop that Vite
$WIN dev-logs [-Lines 200]    # tail local/vite.log
$WIN typecheck                # project tasks from config.local.json (also: build)
$WIN --list                   # every task name Windows knows
$WIN --cmd 'npm run lint -- --fix'   # ad hoc PowerShell, runs in the project root
```

Each call costs ~3 s of SSH + PowerShell start-up, so batch ad-hoc steps into one `--cmd`
(separate with `;`). Full task contract and exit codes:
[references/quoting-and-tasks.md](references/quoting-and-tasks.md).

## Edit → sync → verify loop

1. Edit files in the project directory on this host.
2. Wait for Mutagen: `sleep 2` is enough for a few files. After a large change (branch
   switch, many files) check that the last file you touched has arrived:
   `$WIN --cmd "Get-Item 'src/App.tsx' | Select-Object LastWriteTime"`.
3. Verify on Windows:
   - types: `$WIN typecheck`; production build: `$WIN build`.
   - running app: make sure Vite is up (`$WIN dev-start`, idempotent), then with the MCP:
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

## Recovery playbook

| Symptom | Do this |
| --- | --- |
| `ssh: connect to host 127.0.0.1 port 2222: Connection refused`, or 9222 dead | The tunnel is down; only the user can fix it. Ask them to run `start-bridge.ps1 -WithChrome` on Windows. Run `~/.claude/skills/local-offload/remote/verify-bridge.sh` once they say it is up. |
| Page blank, Vite overlay, or `dev-start` says the process exited | `$WIN dev-logs -Lines 200`, fix the error, then `$WIN dev-stop; $WIN dev-start`. |
| `dev-start` says the port is busy but the page will not load | `$WIN dev-stop` then `$WIN dev-start`. |
| Console shows `WebGL: CONTEXT_LOST_WEBGL`, `THREE.WebGLRenderer: Context Lost`, or the canvas goes black / MCP calls hang | `$WIN chrome-restart`, then reopen the page with `new_page`. Old `pageId`s are gone after a restart. |
| Renderer is SwiftShader / `software: true` | Chrome was started outside the desktop session. `$WIN chrome-restart`; if it persists, tell the user (they must be logged in at the Windows desktop). |
| `chrome-start` times out | The Windows user is not logged in interactively, or the `LocalOffload-ChromeCDP` scheduled task is missing; tell the user. |
| Edited file not visible on Windows after ~10 s | Mutagen is paused or in conflict. Ask the user to run `mutagen sync list` on Windows. |
| `exit 255` from `WIN` | SSH failed (tunnel or key). Run `verify-bridge.sh`. |

When something looks wrong, look before guessing: `remote/probe.sh` (read-only, ~5 s)
says which piece is down and how to fix it; `remote/verify-bridge.sh` (~20 s) also
proves a Mutagen round trip and the hardware GPU.
