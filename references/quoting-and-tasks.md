# Tasks, exit codes and `--cmd` quoting

`$WORK` is `~/.claude/skills/local-offload/reasoning/work-task.sh`. It returns the task's exit code; **255** = SSH failed, **4** = the folder is in no paired project (`UNPAIRED=`; run `pair.sh --init`), **124** = `--timeout` reached. Full contract with output formats: [docs/tasks.md](../docs/tasks.md).

## Calling

- `$WORK <task> [args]`: extra arguments may contain only `[-A-Za-z0-9_.:/]` (`-Lines 200`, `-WaitSec 60`); anything else goes through `--cmd`.
- `$WORK --project <name> <task>` (or `LOCAL_OFFLOAD_PROJECT=<name>`): another paired project than the current folder's git top level.
- `$WORK --timeout <s> <task|--cmd …>`: stops the run and everything it started after s seconds. Without it there is no limit; use it for commands that may hang. Killing `$WORK` also stops everything it started; use a service for anything that must keep running.
- Each call costs ~1-1.5 s: combine steps into one `--cmd`.

## Tasks

| Task | Exit codes and notes |
| --- | --- |
| `<config task>` (`typecheck`, `build`, …) | the command's own code. Unknown name: lists every task, exit 1 (`--list` exits 0) |
| `svc-start [-Service <n>] [-WaitSec <s>]` | 0 listening, already running, still compiling, or port held by another program / 1 process exited (prints its log tail) or unknown service / 3 `SERVICES_FULL=` (`maxServices` reached; `RUNNING=` lists them) / 5 `NO_SERVICE=` (with `-Port`). Another service of this project on the same port is stopped first; another workspace's is never stopped: 1 with `PORT_BUSY=`. |
| `svc-start -Port <n>` | the service on that port: the caller's project first, then any project |
| `svc-stop [-Service <n>] [-All]` | 0 stopped or nothing to stop / 1 port held by an unknown process |
| `svc-logs [-Service <n>] [-Lines <n>]` | 0 |
| `svc-list [-All]` | 0; this workspace's services (`-All`: every project's): `SERVICE=<project>/<service>⇥<port>⇥running\|stopped⇥<pid>` lines, `MAX_SERVICES=`, `RUNNING=` (all projects), `PORT_CONFLICT=` |
| `dev-start`, `dev-stop`, `dev-logs` | as `svc-*` for the `dev` service |
| `chrome-start` | 0 ready / 1 timeout or scheduled task missing (`host-repair`) |
| `chrome-restart` | as `chrome-start`; only the debug Chrome, never the user's |
| `chrome-status` | always 0: read `CDP : healthy` |
| `chrome-gpu` | 0 hardware / 2 SwiftShader or no WebGL / 1 CDP unreachable |
| `sync-status` | 0 watching / 2 conflicts (`(alpha)` = working side, `(beta)` = reasoning side) / 1 paused, erroring or no session |
| `sync-resume` | as `sync-status`; `SESSION=missing` → `pair.sh --init` |
| `sync-flush` | 0 synced / 1 paused, missing or timeout (20 s) |
| `sync-create [-SyncMode two-way-safe]` | recreates the session; as `sync-status` |
| `sync-pause` | 0 / 1 |
| `projects` | `PROJECT=<name>⇥<reasoning path>⇥<working path>⇥<port>` lines |
| `project-remove -Project <n>` | ends its sync, removes the pair; both folders stay |
| `project-detach-git` | moves the working-side `.git` to a backup, prints `MOVED_TO=` |
| `host-repair` | re-registers the Chrome scheduled task and the desktop shortcuts. 0 / 1 |
| `ext-list`, `ext-reload`, `ext-start -Extension <n>`, `ext-stop -Extension <n>` | `ext-start`: 0 up / 2 the user must start the tool / 1 failed |
| `self-update` | the working side's checkout only; to update, follow [updating.md](updating.md) |
| `bridge-restart-status [-Lines <n>]` | the last bridge restart; see [recovery.md](recovery.md) |

## `--cmd`: ad hoc PowerShell

The command is sent as Base64, so no quoting layer touches it. It is **PowerShell**, not bash: `;` separates statements, `$env:NAME`, `Test-Path`, `Get-Content -Tail`, `Select-String`. It runs in the project's working-side folder (outside a paired project: the user's home folder, after `UNPAIRED=`).

```bash
$WORK --cmd 'Get-ChildItem src -Recurse -Filter *.tsx | Measure-Object | % Count'
$WORK --cmd - -NoFlush <<'PS'  # single quotes or several lines: quoted heredoc on stdin
Get-Content 'a b.txt' | Select-String "x"
PS
```

- Interpolate bash values before encoding: `--cmd "Get-Content -Tail 20 '$file'"`; keep `'` out of `$file` or double it. With an unquoted heredoc (`<<PS`) escape every PowerShell `$` as `\$`; prefer `<<'PS'`.
- `-NoFlush` skips the Mutagen flush (~0.2 s) when the command reads no project files. `-Isolated` runs it in its own pwsh (for commands that change process-wide state).
- Commands get no stdin: a prompt gets end of file at once.
- Never run `ssh <reasoningHost>` or anything else that connects back here inside `--cmd`: the Windows ssh client may never exit.
- In your own bash loops that read stdin, `$WORK --cmd -` consumes stdin; use `ssh -n` for direct ssh calls.

### Deletions and function names

The `guard-bash` hook reads the script of a `--cmd` call (inline, heredoc, here-string, or piped from `echo`, `printf` or `cat <<'PS'`) before it runs, and refuses:

| Refused | Do this |
| --- | --- |
| A `function` or `filter` named like a built-in alias (`rd`, `gc`, `sort`, `h`, …). An alias wins over a function: `rd $file` runs `Remove-Item`, not your helper. | Use a Verb-Noun name (`Read-LogText`). No declaration lifts this. |
| A deletion: `Remove-Item`, `rd rm del ri erase rmdir`, `[IO.File]::Delete`, `[IO.Directory]::Delete`, `.Delete()`, `cmd /c del`. | Not meant: use the full name of the command you want. Only when the task itself calls for the deletion: list what it will remove, then start the Bash command with `LOCAL_OFFLOAD_ALLOW_DELETE=1`. |

```bash
LOCAL_OFFLOAD_ALLOW_DELETE=1 $WORK --cmd 'Remove-Item -LiteralPath "$env:TEMP\my-test" -Recurse' -NoFlush
```

The hook does not see: a script in a bash variable (`--cmd "$script"`), behind `< file` or in a `.ps1` run on the working side; code in strings (`Invoke-Expression`, `pwsh -Command "…"`); calls made inside your own scripts; direct `ssh`; and other ways to lose data (`robocopy /MIR`, `Clear-Content`, `Move-Item -Force`, `git clean`). Check those yourself.
