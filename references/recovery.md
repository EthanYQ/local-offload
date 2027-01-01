# Recovery (reasoning side)

`$WORK` is `~/.claude/skills/local-offload/reasoning/work-task.sh`; scripts are under `~/.claude/skills/local-offload/reasoning/`.

Diagnose first: `probe.sh` (read-only, ~5 s) names the failing piece and its fix; `verify-bridge.sh` (~20 s) also checks a sync round trip and the GPU. Read the machine notes for known issues ([user-files.md](user-files.md)). Explanations for people: [docs/troubleshooting.md](../docs/troubleshooting.md).

## Tunnel and SSH

| Symptom | Do this |
| --- | --- |
| `port 2222: Connection refused`, 9222 dead, or `deliver.sh` / `self-update.sh` cannot reach the working side | The tunnel is down (reboot, logoff, network, or the idle close). After a lost connection the working side reconnects by itself, normally within 2 minutes: wait once with `sleep 90`, then run `probe.sh`. Still down: do not look for another way to connect ([SKILL.md](../SKILL.md#when-the-bridge-is-down)); only the working side can reopen it: ask the user to double-click **local-offload bridge** on the Windows desktop. When they say it is up, run `probe.sh` and fix the rest yourself. |
| `$WORK` exits 255 | SSH failed; a command that was running may have been cut off. Run `verify-bridge.sh`; once it passes, check what the command left behind and run it again. |
| `$WORK` exits 255 while `probe.sh` finds the tunnel up, a task dies at once with an empty log, or the user reports a security-software alert | Security software may be blocking the bridge. Read the working side's machine notes, then give the user the allowlist in [docs/setup-working-side.md](../docs/setup-working-side.md#7-安全软件) and record the outcome in those notes. Never disable or reconfigure the product yourself. |
| `remote port forwarding failed for listen port <N>`, or the bridge start reports port `<N>` held here | A stale sshd session still listens on `<N>`. Run `clear-stale-listeners.sh <N>` here and read `KEPT=`: a listener it keeps is not a stale session of the working side; show it to the user. Never end a listener by hand: the script ends only stale sessions. Then ask the user to start the bridge again. |
| `verify-bridge.sh` warns that the working side lets this key forward ports | The bridge works. Tell the user to run the two commands `setup-host.ps1` prints under `key restrict` (UAC). Afterwards `verify-bridge.sh` must print `key restricted`. |
| The bridge start shows a red bar | It prints the cause. No connection to the reasoning side: the user checks the network or proxy; the working side reconnects by itself once it is back. Port not forwarded here: the row above on `<N>`. The local sshd does not answer: ask the user to start the OpenSSH Server service. |
| Working-side `probe.ps1` warns `sync-on-start` | The project field `syncOnStart` is no longer used. List the project in `syncProjects` of the extension that needs it ([docs/extending.md](../docs/extending.md#保持项目同步)), delete the field from `working/config.local.json`, then `$WORK ext-reload`. |
| Working-side `probe.ps1` warns `untracked`, or `start-bridge` logs "being used by another process" | Ask the user to run `working\stop-bridge.cmd`, then the start shortcut. If `stop-bridge` reports a process it could not end, ask them to run it from a PowerShell opened with "Run as administrator" (or `$WORK ext-reload` when only the extension tunnel is left). Never suggest `Stop-Process`: it reports success and ends nothing. |

## Services and pages

| Symptom | Do this |
| --- | --- |
| Page blank, Vite overlay, or `svc-start` says the process exited | `$WORK svc-logs -Lines 200` (`-Service <n>` for another), fix the error, `$WORK svc-stop; $WORK svc-start`. |
| `svc-start` says the port is busy but the page does not load | `$WORK svc-stop`, then `$WORK svc-start`. |
| `PORT_BUSY=<port>⇥<project/service>` | Another workspace's service holds that port: never stop it. `$WORK projects` (the ports must differ; the working side reassigns them on the next call), then retry; if it persists, tell the user. |
| `SERVICES_FULL=` | `$WORK svc-list -All`, stop one of yours no longer needed (`--project <n> svc-stop -Service <n>`), retry; or raise `maxServices`. |
| `CONTEXT_LOST_WEBGL`, `Context Lost`, black canvas, or MCP calls hang | `$WORK chrome-restart`, then `new_page` again (old `pageId`s are gone). |
| Renderer is SwiftShader / `software: true` | `$WORK chrome-restart`; if it persists, tell the user they must be logged in at the Windows desktop. |
| `chrome-start` times out | `$WORK host-repair`, retry; then tell the user (not logged in at the desktop?). |
| The user reports windows losing focus | `$WORK host-repair`. Never use `bringToFront`. |
| An extension's MCP tool fails to connect | `$WORK ext-list`. Tunnel stopped or the port missing in `ss -ltn`: `$WORK ext-reload`. Tool `down`: `$WORK ext-start -Extension <n>`; exit 2: ask the user to start it. |

## Sync and projects

| Symptom | Do this |
| --- | --- |
| `$WORK` exits 4 (`UNPAIRED=`), or a task warns `Mutagen flush 失败` | `pair.sh --init` in the project folder ([projects.md](projects.md)), or `--project <name>`. |
| An edit does not reach the working side after `$WORK sync-flush` | `$WORK sync-status`. 1: `$WORK sync-resume`. 2: show the conflicting paths, ask which side wins. No session: `$WORK sync-create -SyncMode two-way-safe`; on conflicts ask the user; once `watching`, `$WORK sync-create`. |
| `probe.sh` warns `working-git` | [projects.md](projects.md#a-working-side-git-probe-warns-working-git). |

## Install and versions

| Symptom | Do this |
| --- | --- |
| `probe.sh` reports `protocol` | Follow its `fix:` line. Working side lower or unknown: `$WORK self-update`. This side lower: `self-update.sh`. Exit 2 from either: uncommitted changes there; tell the user, never overwrite. Different versions with equal protocol are fine. |
| `probe.sh` warns `worktree-plugin` | `setup-claude.sh`, then ask the user to restart Claude Code. Until then `ExitWorktree` cannot check a worktree ([projects.md](projects.md#workspaces-one-pairing-and-one-set-of-ports-each)) |
| `probe.sh` warns `hooks` | `setup-claude.sh`, then ask the user to restart Claude Code. Until then follow the hooks' rules yourself: no heavy commands here, `chrome-ready.sh` before the first browser call, no `bringToFront`, `pair.sh --init` in a new project folder. |
| `probe.sh` warns `working-skill` | The bridge runs from a folder other than the installed skill. Tell the user; moving it needs them to restart the bridge (README "移动工作副本"). Never treat another clone as the install. |
| `relaunch-claude.sh` exits 3 | Ask the user to restart Claude Code once; later restarts work by themselves. |

## Bridge restart (`BRIDGE=` from `self-update.sh` or `bridge-restart.sh`)

| Result | Do this |
| --- | --- |
| `BRIDGE=stale` | The old bridge still runs and works. `$WORK bridge-restart-status -Lines 80` shows why (often `remote port forwarding failed` for the rescue port: see Tunnel above), then `bridge-restart.sh --if-stale`. |
| `BRIDGE=failed` with `RESCUE_PORT=<port>` (check this row first) | The rescue tunnel stays open 10 minutes. `LOCAL_OFFLOAD_SSH_PORT=<port> $WORK bridge-restart-status -Lines 80`, fix the cause with `LOCAL_OFFLOAD_SSH_PORT=<port> $WORK --cmd …`, then `bridge-restart.sh --via <port>`. If the status log shows the new code itself fails (an error in its scripts, not a busy port), first return the working side to the previous release: `LOCAL_OFFLOAD_SSH_PORT=<port> $WORK --cmd 'git -C "$env:USERPROFILE\.claude\skills\local-offload" switch --detach <WORKING_FROM value>' -NoFlush`. If the rescue port does not answer, or the previous release is older than v1.3.0, ask the user to double-click **local-offload bridge**. |
| `BRIDGE=failed` without `RESCUE_PORT`, the log says the old code still runs | The old tunnel runs elevated: ask the user to run `working\stop-bridge.cmd` from a PowerShell opened with "Run as administrator", then double-click **local-offload bridge**. |
