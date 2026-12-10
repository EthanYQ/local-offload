# Recovery playbook (reasoning side)

Read this when something in the bridge fails: a refused port, a `$WORK` exit code you do not
expect, a blank or black page, a stale sync, or a `probe.sh` warning. `$WORK` is
`~/.claude/skills/local-offload/reasoning/work-task.sh`.

## Diagnose before guessing

`reasoning/probe.sh` (read-only, ~5 s) names the failing piece and its fix;
`reasoning/verify-bridge.sh` (~20 s) also proves a Mutagen round trip and the hardware GPU.
Check the machine notes for known issues ([user-files.md](user-files.md)).

## Symptoms

| Symptom | Do this |
| --- | --- |
| `ssh: connect to host 127.0.0.1 port 2222: Connection refused`, or 9222 dead | The tunnel is down (reboot, logoff, network, or the idle close: with `tunnelIdleHours` above 0 the working side stops the bridge after that many hours without an SSH session or CDP client, and logs why in `working\.state\watchdog.log`). Only the working side can reopen it: ask the user to double-click **local-offload bridge** on the Windows desktop (`working\start-bridge.cmd`). Once they say it is up, run `reasoning/probe.sh` and carry on; fix anything else it reports yourself. |
| Page blank, Vite overlay, or `dev-start` says the process exited | `$WORK dev-logs -Lines 200`, fix the error, then `$WORK dev-stop; $WORK dev-start`. |
| `dev-start` says the port is busy but the page will not load | `$WORK dev-stop` then `$WORK dev-start`. |
| Console shows `WebGL: CONTEXT_LOST_WEBGL`, `THREE.WebGLRenderer: Context Lost`, or the canvas goes black / MCP calls hang | `$WORK chrome-restart`, then reopen the page with `new_page`. Old `pageId`s are gone after a restart. |
| Renderer is SwiftShader / `software: true` | Chrome was started outside the desktop session. `$WORK chrome-restart`; if it persists, tell the user (they must be logged in at the Windows desktop). |
| `chrome-start` times out | The Windows user is not logged in interactively, or the `LocalOffload-ChromeCDP` scheduled task is missing: `$WORK host-repair`, retry, then tell the user. |
| User reports windows losing focus | `$WORK host-repair` (an outdated scheduled task flashes a console). Never use `bringToFront`. |
| `probe.sh` reports `protocol` (the two sides run different protocol numbers, or the working side predates the check) | Follow the `fix:` line. Working side lower or unknown: `$WORK self-update` (fast-forward only; exit 2 = the working side has uncommitted changes: tell the user, never overwrite them). Working side higher: `~/.claude/skills/local-offload/reasoning/self-update.sh` here (same exit codes). Different versions with equal protocol are fine. |
| Edited file not visible on the working side after `$WORK sync-flush` | `$WORK sync-status`. Exit 1 (paused/erroring): `$WORK sync-resume`. Exit 2 (conflicts): show the user the conflicting paths and ask which side wins. No session at all: `$WORK sync-create -SyncMode two-way-safe` first, so files that differ on both sides are reported instead of overwritten (as `pair.sh` does); if it reports conflicts, ask the user which side wins; once it is `watching`, switch with `$WORK sync-create` (two-way-resolved). |
| `probe.sh` warns `hooks` (the guard and status hooks are not installed) | `~/.claude/skills/local-offload/reasoning/setup-claude.sh`, then ask the user to restart Claude Code. Until then enforce the hooks' rules yourself: no vite, tsc, builds, test runners or browsers here; run `chrome-ready.sh` before the first browser call; never pass `bringToFront: true`; run `pair.sh --status` in a new project folder. |
| `probe.sh` warns `working-skill` (the working side runs the bridge from a folder other than `%USERPROFILE%\.claude\skills\local-offload`) | Tell the user; the move needs them to restart the bridge. Steps: README "Moving the working-side checkout". Never treat another clone (a development checkout) as the install. |
| `$WORK` exits 4 and prints `UNPAIRED=<folder>` | This folder is in no paired project: `pair.sh --status` there and follow "Projects" in SKILL.md, or `--project <name>`. |
| An MCP tool of an extension fails to connect | `$WORK ext-list`. Tunnel stopped or the port missing in `ss -ltn` here: `$WORK ext-reload`. Tool `down`: `$WORK ext-start -Extension <name>`; exit 2 means it has a window (Blender), so ask the user to start it. Never start GUI tools yourself: they would take the user's focus. |
| A task dies at once with nothing in its log, `$WORK` returns 255 while `probe.sh` finds the tunnel up, or the user reports a security-software alert | Security software on the working side may be blocking the bridge. Check the working side's machine notes, then give the user the allowlist in [docs/setup-working-side.md](../docs/setup-working-side.md#7-安全软件) (section 7) and record the outcome in those notes. Never disable the product or change its settings yourself. |
| `Error: remote port forwarding failed for listen port <N>` (in `working\ssh-tunnel.err.log` or `working\ext-tunnel.log`), or the start reports port `<N>` held on the reasoning side | An old sshd session here still listens on `127.0.0.1:<N>`: its working side went away without closing TCP. Before each tunnel start the working side runs `reasoning/clear-stale-listeners.sh` here over its own login, which ends such sessions (and retries once). If the port stays busy, run `~/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh <N>` here and read the `KEPT=` line: a listener that is not a stale sshd session of this user from the working side's IP is left alone; show it to the user. Never kill the 2222/9222 listener while the bridge works. Then ask the user to start the bridge again. To shorten the wait in general, suggest the sshd settings in [deploy-reasoning.md](deploy-reasoning.md#r1-configure). |
| The working-side `probe.ps1` warns `untracked` (a tunnel, extension tunnel or watchdog runs without a state file), or `start-bridge` stops with a log "being used by another process" | Ask the user to run `working\stop-bridge.cmd` (it stops untracked bridge processes too), then the start shortcut. A process started over SSH runs elevated, and only an elevated session can stop it: if `stop-bridge` reports a process it could not end, ask the user to run it from a PowerShell opened with "Run as administrator", or stop the extension tunnel from here with `$WORK ext-reload` when only that one is left. Never tell the user to `Stop-Process` it: from a normal desktop PowerShell it reports success and ends nothing. |
| `exit 255` from `$WORK` | SSH failed (tunnel or key). Run `verify-bridge.sh`. |
