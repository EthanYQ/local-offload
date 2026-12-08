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

`work-task.sh <task> [args…]` only forwards extra arguments made of `[-A-Za-z0-9_.:]`,
so `-Lines 200` and `-WaitSec 60` work; anything else must go through `--cmd`.

## Built-in tasks

| Task | What it does | Exit code |
| --- | --- | --- |
| `chrome-start` | If CDP answers on `cdpPort`, prints its version and returns. Otherwise runs the `LocalOffload-ChromeCDP` scheduled task (interactive desktop session, so the GPU is used) and waits for CDP. | 0 ready / 1 task missing, `schtasks` failed, or timeout (prints `chrome-cdp.log` tail) |
| `chrome-restart` | Stops only the Chrome processes using the debug `chromeProfileDir`, then `chrome-start`. The user's everyday Chrome is untouched. | as `chrome-start`; 1 if stopping failed |
| `chrome-status` | Prints profile, executable, PIDs and `CDP : healthy` or `CDP : not available …`. | always 0: parse the text |
| `chrome-gpu` | Opens a background `about:blank` tab over CDP, reads `WEBGL_debug_renderer_info`, closes the tab. Prints `WebGL`, `Vendor`, `Renderer`, `GPU : hardware` or `GPU : software …`. | 0 hardware / 2 SwiftShader or no WebGL / 1 CDP unreachable |
| `dev-start` | If `devServerPort` already listens, does nothing. Otherwise launches the `dev-start` task command (default `npm run dev -- --port 5173 --host 127.0.0.1`) through WMI so it survives the SSH session, logging to `working/vite.log`, and waits up to `-WaitSec`. | 0 listening, or still compiling (process alive) / 1 process exited (prints log tail) |
| `dev-stop` | Stops the tracked process tree, then anything else on the port whose command line mentions the project path or `vite`. | 0 stopped or nothing to stop / 1 port held by an unknown process, or still listening |
| `dev-logs` | Prints the last `-Lines` lines of `working/vite.log`. | 0 |
| `sync-status` | `mutagen sync list` for this project's session. | 0 watching / 2 conflicts / 1 paused, erroring, or no session |
| `sync-resume` | `mutagen sync resume` + `flush` for that session, then as `sync-status`. Cannot create a missing session (that needs `start-bridge` on the working side). | as `sync-status` |
| `sync-flush` | `mutagen sync flush` for that session (20 s timeout): edits made on the reasoning side reach the working side now instead of at Mutagen's next 10 s rescan. | 0 synced / 1 paused, missing session, or timeout |
| `host-repair` | Re-registers `LocalOffload-ChromeCDP` for this checkout, started through `conhost --headless` so no console flashes or takes focus; re-creates the desktop shortcut; rewrites config keys from before the working/reasoning rename. Old name: `chrome-task-repair`. Needs no admin rights over SSH. | 0 / 1 registration failed |
| `git-state` | Project repository: prints `HEAD=`, `BRANCH=`, `STAGED=` (0/1), `MOVED=` (unix time of the last HEAD reflog entry), `AUTOCRLF=`. With `-ReasoningHead <sha> [-Branch <name>]` that differ, first pushes its HEAD to the reasoning-side repository and fetches the given commit, as `refs/local-offload/{working,reasoning}/HEAD`. Used by `reasoning/git-align.sh`. | 0 / 1 not a repository or transfer failed |
| `git-adopt` | `-Sha <sha> [-Branch <name>]`: moves the project repository's branch (fast-forward only), HEAD and index to that commit; files are not touched. | 0 / 2 not a fast-forward / 3 staged changes (nothing moved) / 1 error |
| `git-eol` | Sets `core.autocrlf=input` in the project repository and refreshes files that differ from the index only in line endings (nothing new is staged). | 0 / 1 |
| `self-update` | `git pull --ff-only` of the working-side checkout that holds `run-task.ps1`. | 0 updated or already current / 2 uncommitted changes there (lists them, touches nothing) / 1 git failed |

## Config tasks

Any other name is looked up in `tasks` in `working/config.local.json` on the working side, either
`"name": "command"` or `"name": { "command": "…", "cwd": "relative/or/absolute" }`.
The default `cwd` is `workingProjectPath`. Placeholders `{{devServerPort}}`,
`{{workingProjectPath}}` and `{{reasoningProjectPath}}` are expanded.

The example config defines `typecheck`, `build` and `dev-start`. An unknown name prints
every known task and exits 1; `work-task.sh --list` uses that and exits 0.

The command's own exit code is returned (`$LASTEXITCODE`, or 1 if a cmdlet failed).

Config tasks and `-CommandBase64` first run `mutagen sync flush` (never fatal: a paused
session prints a warning and the command runs on the files as they are), so a check right
after an edit on the reasoning side sees that edit. `-NoFlush` skips it. `work-task.sh` also
passes `-ReasoningHead <sha>` (this side's project HEAD) to config tasks and `--cmd`; when the
working-side repository is on another commit, the output starts with a
`[local-offload] 两端 git HEAD 不同` line (run `reasoning/git-align.sh`). Commands run inside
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
- It runs in `workingProjectPath` (the working side's copy of the synced project), so relative
  paths work.
- `work-task.sh` exits with the command's exit code; `--cmd 'exit 7'` exits 7.
- Use `printf '%s'`, not `echo`, so no trailing newline is encoded; `-w0` keeps the
  Base64 on one line (GNU coreutils).
- Interpolate bash values before encoding: `--cmd "Get-Content -Tail 20 '$file'"`, and
  keep single quotes out of `$file` or double them (`''`). An unquoted heredoc
  (`<<PS`) also interpolates, but then escape every PowerShell `$` as `\$`; prefer `<<'PS'`.
- Never call `ssh` directly in a loop that reads stdin without `ssh -n`: ssh swallows
  the rest of the input. `work-task.sh` is safe except with `--cmd -`, which reads stdin.
- Long-running processes started with `--cmd` die when SSH disconnects. Use `dev-start`
  for anything that must keep running, or add a config task.

## Timing

Each call starts two PowerShell processes (`run-task.ps1` and its child): about 3 s
before your command runs. Combine steps into one `--cmd` where you can.
