# run-task.ps1 tasks and the Base64 pattern

`working/run-task.ps1` (PowerShell 7, on the working side) is the only entry point the reasoning side
calls. `reasoning/work-task.sh` builds the call for you:

```text
ssh working-side "<WORK_PWSH>" -NoProfile -NonInteractive -File "<WORK_RUN_TASK>" <args>
```

`WORK_PWSH` and `WORK_RUN_TASK` come from `~/.config/local-offload/reasoning.env`
(written by `reasoning/setup-ssh-alias.sh`). The default shell of Windows OpenSSH is
`cmd.exe`, so this is the only quoting layer: two quoted paths plus plain tokens.

## Parameters

| Parameter | Meaning |
| --- | --- |
| `-Task <name>` | A built-in task or a key of `tasks` in `working/config.local.json` |
| `-CommandBase64 <b64>` | UTF-8 PowerShell source, Base64-encoded; mutually exclusive with `-Task` |
| `-Lines <1-5000>` | Lines of log to show (`dev-logs`, and failure output of `dev-start`). Default 50 |
| `-WaitSec <1-120>` | How long `dev-start` waits for the port; `chrome-start` waits `max(30, WaitSec)`. Default 20 |
| `-ConfigPath <path>` | Alternative config file (rarely needed) |
| `-Project <name>` | Run a project task in that paired project (`work-task.sh --project <name>`) |
| `-ReasoningPathB64 <b64url>` | The reasoning-side folder the caller is in; picks the project. `work-task.sh` passes it |
| `-NoFlush`, `-Isolated` | Skip the Mutagen flush before config tasks and `-CommandBase64`; run the command in its own pwsh |
| `-WorkingPathB64` | `project-*` tasks (pairing, driven by `reasoning/pair.sh`) |
| `-SyncMode two-way-resolved\|two-way-safe` | `sync-create`. Default `two-way-resolved` |
| `-Extension <name>` | `ext-start`, `ext-stop` |
| `-Channel release\|main` | `self-update`: the newest release tag, or the `main` tip (for testing). Default `release` |
| `-IfStale` | `bridge-restart`: restart only when the running bridge holds older code than the checkout |

Paths travel as base64url without padding (`b64url` in `reasoning/common.sh`),
because `cmd.exe` passes `[-A-Za-z0-9_]` through untouched. `work-task.sh <task> [args…]`
only forwards extra arguments made of `[-A-Za-z0-9_.:/]`, so `-Lines 200` and
`-WaitSec 60` work; anything else must go through `--cmd`.

## Which project a task runs in

Project tasks are config tasks, `-CommandBase64`, `dev-*` and `sync-*`. They run
in `-Project <name>` if given, else in the paired project whose `reasoningPath` contains
`-ReasoningPathB64` (longest match), else (an older caller that passes neither) in the
first project of `projects`. `work-task.sh` passes `-Project` for `--project <name>` or
`$LOCAL_OFFLOAD_PROJECT`, otherwise the git top level of the current directory (or the
directory itself; `$LOCAL_OFFLOAD_PROJECT_DIR` overrides it).

When the folder is in no paired project, project tasks print `UNPAIRED=<folder>` and a
hint, and exit **4**; run `reasoning/pair.sh` there. `-CommandBase64` still runs, in the
user's home folder, after the same `UNPAIRED=` line. The other tasks (`chrome-*`,
`self-update`, `bridge-restart*`, `__version__`, `host-repair`, `projects`, `project-*`, `ext-*`) need no project.
`LOCAL_OFFLOAD_PROJECT` and `--project <name>` also apply to `project-*` tasks: `work-task.sh` passes the name as `-Project` unless the arguments already contain `-Project`.

## Built-in tasks

| Task | What it does | Exit code |
| --- | --- | --- |
| `chrome-start` | If CDP answers on `cdpPort`, prints its version and returns. Otherwise runs the `LocalOffload-ChromeCDP` scheduled task (interactive desktop session, so the GPU is used) and waits for CDP. | 0 ready / 1 task missing, `schtasks` failed, or timeout (prints `chrome-cdp.log` tail) |
| `chrome-restart` | Stops only the Chrome processes using the debug `chromeProfileDir`, then `chrome-start`. The user's everyday Chrome is untouched. | as `chrome-start`; 1 if stopping failed |
| `chrome-status` | Prints profile, executable, PIDs and `CDP : healthy` or `CDP : not available …`. | always 0: parse the text |
| `chrome-gpu` | Opens a background `about:blank` tab over CDP, reads `WEBGL_debug_renderer_info`, closes the tab. Prints `WebGL`, `Vendor`, `Renderer`, `GPU : hardware` or `GPU : software …`. | 0 hardware / 2 SwiftShader or no WebGL / 1 CDP unreachable |
| `dev-start` | One project's dev server at a time: one started for another project is stopped first. If the project's `devServerPort` already listens, does nothing. Otherwise launches the `dev-start` task command (default `npm run dev -- --port 5173 --host 127.0.0.1`) through WMI so it survives the SSH session, logging to `working/vite.log`, and waits up to `-WaitSec`. | 0 listening, or still compiling (process alive) / 1 process exited (prints log tail) |
| `dev-stop` | Stops the tracked process tree, then anything else on the port whose command line mentions the project path or `vite`. | 0 stopped or nothing to stop / 1 port held by an unknown process, or still listening |
| `dev-logs` | Prints the last `-Lines` lines of `working/vite.log`. | 0 |
| `sync-status` | `mutagen sync list` for this project's session; with conflicts, also the conflicting paths (`(alpha)` = working side, `(beta)` = reasoning side). | 0 watching / 2 conflicts / 1 paused, erroring, or no session |
| `sync-resume` | `mutagen sync resume` + `flush` for that session, then as `sync-status`. Without a session prints `SESSION=missing` (`pair.sh --init` then creates it). | as `sync-status`; 1 with `SESSION=missing` |
| `sync-create` | Creates the project's session (replacing an existing one) with `-SyncMode`, waits for it to watch, flushes; then as `sync-status`. Works over SSH: the Mutagen daemon that `start-bridge` starts in the desktop session makes the connection. | as `sync-status` |
| `sync-pause` | `mutagen sync pause` for that session. | 0 / 1 |
| `sync-flush` | `mutagen sync flush` for that session (20 s timeout): edits made on the reasoning side reach the working side now instead of at Mutagen's next 10 s rescan. | 0 synced / 1 paused, missing session, or timeout |
| `host-repair` | Re-registers `LocalOffload-ChromeCDP` for this checkout, started through `conhost --headless` so no console flashes or takes focus; re-creates the desktop shortcuts (start and stop); rewrites config keys from before the working/reasoning rename. Old name: `chrome-task-repair`. Needs no admin rights over SSH. | 0 / 1 registration failed |
| `self-update` | Updates the working-side checkout that holds `run-task.ps1` to the newest release: fetches the tags and fast-forwards the branch `release` to the newest `vX.Y.Z` tag, creating the branch or switching to it from `main`. Before the first tag exists, and with `-Channel main` (for testing), `git pull --ff-only` of `main`. Needs no config. `reasoning/self-update.sh` does the same for the reasoning-side install. | 0 updated or already current / 2 uncommitted changes there (lists them, touches nothing) / 1 git failed, the checkout is on another branch, the local `release` has diverged from the tag (stays on its branch), or a detached HEAD before the first tag |
| `bridge-restart` | Restarts the bridge (main tunnel, idle watchdog, extension tunnel) so it runs the checkout's code; project sync and the debug Chrome keep running. Re-registers the scheduled task `LocalOffload-BridgeRestart` and runs it: `bridge-restart.ps1` runs in the desktop session, waits 3 s, opens a rescue tunnel (`rescueReversePort`, default `sshReversePort` + 100, SSH only; it closes by itself after 10 minutes), then `stop-bridge.ps1 -KeepSync` and `start-bridge.ps1 -Headless` (retried once). Returns at once with `BRIDGE_CODE=current\|stale\|down`, `BRIDGE_RESTART=started` and `RESCUE_PORT=`; with `-IfStale` and a bridge that is not stale, `BRIDGE_RESTART=not-needed`. `reasoning/bridge-restart.sh` drives it and waits. | 0 started or not needed / 1 `BRIDGE_RESTART=busy` (a restart runs), or `failed` (`schtasks` failed: no interactive login) |
| `bridge-restart-status` | The last restart: `STATUS=requested\|running\|rescue-failed\|done`, `OK=True\|False`, `STOP_EXIT=`, `START_EXIT=`, `ERROR=`, `BRIDGE_CODE=`, then the last `-Lines` lines of `working\.state\bridge-restart.log`. Ask it through the rescue tunnel while the main one is down: `LOCAL_OFFLOAD_SSH_PORT=<port> $WORK bridge-restart-status`. | 0 |
| `__version__` | Prints `PROTOCOL=<n>` (the `PROTOCOL` file) and `REV=<git describe: v1.0.0, v1.0.0-2-gabc1234, or a short sha before the first release; unknown>`. Needs no project and no config. `probe.sh` calls it. | 0 |
| `projects` | Prints `WORKING_DEV_ROOT=`, `REASONING_DEV_ROOT=` and one `PROJECT=<name>⇥<reasoning path>⇥<working path>⇥<port>` line per project. | 0 |
| `project-lookup` | `-ReasoningPathB64 [-WorkingPathB64]`: `PAIRED=` (project containing that folder), the candidate working-side folder (`-WorkingPathB64`, else `workingDevRoot\<folder name>`) and what it holds: `EXISTS`, `EMPTY`, `IS_GIT`, `ORIGIN`, `HEAD`, `BRANCH`, `DIRTY`, `USED_BY`, `NAME_TAKEN`; `PAIRED_HAS_GIT=1\|0` says whether the paired project's working-side folder contains `.git`. | 0 |
| `project-prepare` | `-WorkingPathB64 -ReasoningPathB64`: makes the folder an empty one. A missing folder is created; a non-empty one is moved whole to `<path>.local-offload-bak-<yyyyMMdd-HHmmss>` (a Vite from `dev-start` in it is stopped first). With `-CopyFromB64 <checkout>` (`pair.sh --copy`) nothing is moved: the folder must be missing or empty, and the checkout's `node_modules` and `dist` folders are copied in (`COPIED=`, `COPY_WARNING=`; the checkout is unchanged). It prints their size first (`COPY_BYTES=`); with `-CopyLimitBytes <n>` and more than that, `COPY_TOO_LARGE=<folders>` and exit 3, nothing created. Prints `PREPARED=<path>`, `MOVED_TO=<backup or empty>`; refusals print `REFUSED=<reason>`, failures `ERROR=<message>`. | 0 / 2 refused (a file, overlaps a paired project's folder, the reasoning-side folder is already paired; with `-CopyFromB64`: a non-empty folder, a missing checkout, or the two overlap) / 3 copy over `-CopyLimitBytes` / 1 error (nothing half-moved) |
| `project-detach-git` | `-Project <name>` (`work-task.sh --project <name> project-detach-git`): moves `<workingPath>\.git` to `%USERPROFILE%\.local-offload\git-backups\<name>-<yyyyMMdd-HHmmss>\.git`. Prints `MOVED_TO=<path>` (empty when there was no `.git`). | 0 / 4 unknown project / 1 error |
| `project-add` | `-Project <name> -WorkingPathB64 -ReasoningPathB64`: adds the pair to `projects` in `config.local.json`. | 0 added or already there / 1 conflicts with another project |
| `project-remove` | `-Project <name>`: terminates its Mutagen session and removes it from the config; both folders stay. | 0 / 1 |
| `ext-list` | `EXTENSIONS_PATH=`, `EXT_TUNNEL=running pid …: <forwards>` or `stopped`, and one `EXT=<name>⇥<status>⇥forwards: …⇥start\|no start⇥<description>` line per extension (status: `enabled, up` / `enabled, down` / `disabled` / `invalid: <reason>`). See docs/extending.md. | 0 |
| `ext-reload` | Restarts the extension tunnel (a second SSH tunnel, through WMI so it outlives the call) with the forwards of every enabled, valid extension; the main tunnel is untouched. | 0 / 1 failed (prints `working/ext-tunnel.log`) |
| `ext-start` | `-Extension <name>`: makes sure the extension tunnel runs; if the tool's health port is not listening, runs its `start` command detached (no window) and waits `waitSec`. | 0 up / 2 not running and no `start` (the user starts it) / 1 failed |
| `ext-stop` | `-Extension <name>`: runs its `stop` command, else stops what `ext-start` started. | 0 / the stop command's code |

## Config tasks

Any other name is looked up in `tasks` in `working/config.local.json` on the working side
(the top-level table, overridden by the project's own `tasks`), either
`"name": "command"` or `"name": { "command": "…", "cwd": "relative/or/absolute" }`.
The default `cwd` is the project's working-side folder. Placeholders `{{devServerPort}}`,
`{{workingProjectPath}}` and `{{reasoningProjectPath}}` are expanded for the project.

The example config defines `typecheck`, `build` and `dev-start`. An unknown name prints
every known task and exits 1; `work-task.sh --list` uses that and exits 0.

The command's own exit code is returned (`$LASTEXITCODE`, or 1 if a cmdlet failed).

Config tasks and `-CommandBase64` first run `mutagen sync flush` (never fatal: a paused
session prints a warning and the command runs on the files as they are), so a check right
after an edit on the reasoning side sees that edit. `-NoFlush` skips it. Commands run inside
run-task's own pwsh process, in a child scope with strict mode off and
`$ErrorActionPreference = 'Continue'`; `-Isolated` uses a separate pwsh process instead
(same exit codes; use it when the command changes process-wide state).
Output is UTF-8, so Chinese text survives; Windows tools may still print ANSI colour codes.

## Ad-hoc commands: `-CommandBase64`

Bash → SSH → `cmd.exe` → `pwsh` re-parses quotes at every hop, so a command like
`Get-Content 'a b.txt' | Select-String "x"` breaks in transit. Base64 has no characters
any of those layers treat specially.

```bash
reasoning/work-task.sh --cmd 'Get-ChildItem src -Recurse -Filter *.tsx | Measure-Object | % Count'
```

A command with single quotes or several lines goes on stdin as a quoted heredoc, which
bash passes through untouched:

```bash
reasoning/work-task.sh --cmd - <<'PS'
Get-Content 'a b.txt' | Select-String "x"
[DateTime]::Now.ToString("o")
PS
```

Either form is the same as:

```bash
B64=$(printf '%s' "$CMD" | base64 -w0)       # UTF-8 bytes, no line wrapping
ssh working-side "\"$WORK_PWSH\" -NoProfile -NonInteractive -File \"$WORK_RUN_TASK\" -CommandBase64 $B64"
```

Notes:

- The command is **PowerShell**, not bash: `;` separates statements, `$env:NAME` reads
  environment variables, `Test-Path`, `Get-Content -Tail`, `Select-String` replace
  `test`, `tail`, `grep`.
- It runs in the project's working-side folder (see "Which project"), so relative paths
  work. Outside a paired project it runs in the user's home folder.
- `work-task.sh` exits with the command's exit code; `--cmd 'exit 7'` exits 7.
- Use `printf '%s'`, not `echo`, so no trailing newline is encoded; `-w0` keeps the
  Base64 on one line (GNU coreutils).
- Interpolate bash values before encoding: `--cmd "Get-Content -Tail 20 '$file'"`, and
  keep single quotes out of `$file` or double them (`''`). An unquoted heredoc
  (`<<PS`) also interpolates, but then escape every PowerShell `$` as `\$`; prefer `<<'PS'`.
- Never call `ssh` directly in a loop that reads stdin without `ssh -n`: ssh swallows
  the rest of the input. `work-task.sh` is safe except with `--cmd -`, which reads stdin.
- When `work-task.sh` goes away before the call returns (killed, a Bash timeout, the
  connection lost), the working side stops the run and every process it started, and logs
  that in `working/run-task.log`. Use `dev-start` for anything that must keep running, or
  add a config task.
- Never run `ssh <reasoningHost>` (or anything else that connects back to the reasoning
  side) inside `--cmd`: from the SSH session the Windows ssh client may never exit.
  `probe.ps1 -Reasoning` and `start-bridge` run from the working side's desktop.

## Time limits: `--timeout`

`work-task.sh --timeout <s> <task|--cmd …>` (1-604800 seconds) stops the run and every
process it started after that many seconds and exits **124**, with a
`[local-offload] 超过 N 秒（--timeout）…` line. Without it there is no limit, so long builds
are not cut short. Use it for a command that may hang, such as a test runner that waits
for input or a network call. `--timeout` and `--project` may come in either order before
the task.

`work-task.sh` keeps the call's standard input open for as long as it waits (passing
`-WatchCaller`); commands on the working side get NUL as input instead, so a prompt gets
end of file at once. A working side before protocol 4 is called again without
`-WatchCaller` and has neither guard.

## Timing

Each call costs about 1-1.5 s before your command runs: one reused SSH connection
(`ControlPersist=30m`) and one pwsh start for `run-task.ps1`; commands run in that process
unless `-Isolated`. Combine steps into one `--cmd` where you can.
