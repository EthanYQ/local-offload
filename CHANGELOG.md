# Changelog

Notable changes, newest first. Each entry says what changed and what an existing install
has to do. Terms: the **working side** is the user's workstation (Windows today), the
**reasoning side** is where Claude Code runs (a small Linux server today).

## Working side / reasoning side names

"Local" and "remote" meant opposite machines to the user and to Claude, so the project now
names the two machines by role everywhere: docs, SKILL.md, file and folder names, script
variables, config keys and probe check IDs.

| Before | After |
| --- | --- |
| `local/` | `working/` |
| `remote/` | `reasoning/` |
| `remote/win-task.sh`, `$WIN` | `reasoning/work-task.sh`, `$WORK` |
| `references/deploy-local.md`, `deploy-remote.md` | `references/deploy-working.md`, `deploy-reasoning.md` |
| `docs/setup-windows.md` | `docs/setup-working-side.md` |
| `~/.config/local-offload/remote.env` | `~/.config/local-offload/reasoning.env` |
| `WIN_ALIAS`, `WIN_USER`, `WIN_SSH_PORT`, `WIN_PWSH`, `WIN_RUN_TASK`, `WIN_PROJECT`, `WIN_SSH_MUX`, `WIN_IDENTITY` | `WORK_ALIAS`, `WORK_USER`, `WORK_SSH_PORT`, `WORK_PWSH`, `WORK_RUN_TASK`, `WORK_PROJECT`, `WORK_SSH_MUX`, `WORK_IDENTITY` |
| `REMOTE_PROJECT` | `REASONING_PROJECT` |
| SSH alias `win-local` | `working-side` |
| config keys `remoteHost`, `remoteProjectPath`, `localProjectPath` | `reasoningHost`, `reasoningProjectPath`, `workingProjectPath` |
| `init-config.ps1 -RemoteHost -RemoteProjectPath -LocalProjectPath` | `-ReasoningHost -ReasoningProjectPath -WorkingProjectPath` |
| `setup-ssh-alias.sh --remote-project --win-project` | `--reasoning-project --working-project` |
| `probe.ps1 -Remote` | `probe.ps1 -Reasoning` |
| probe IDs `remote-*`, `remote-to-win`, `win-ssh` | `reasoning-*`, `reasoning-to-working`, `working-ssh` |
| run-task `chrome-task-repair` | `host-repair` (also re-creates the desktop shortcut) |

Kept as they were: the skill name `local-offload`, the scheduled task
`LocalOffload-ChromeCDP`, Mutagen session names, the Chrome profile directory.

**Compatibility.** The old names keep working until you migrate: the reasoning side reads
`remote.env` (mapping the old variable names) when `reasoning.env` is missing; the working
side reads the old config keys, accepts `probe.ps1 -Remote` and `-Task chrome-task-repair`,
and moves the ignored files that `git pull` leaves in `local\` (`config.local.json`,
`.state\`, logs) into `working\` the first time any script runs. Logs that a running
process still holds open are moved later.

**Upgrade an existing install** (bridge up), on the reasoning side:

```bash
cd ~/.claude/skills/local-offload && git pull --ff-only
reasoning/migrate-names.sh          # --keep-alias keeps the old SSH alias name
```

It fast-forwards the working-side checkout through the old `local\run-task.ps1`, writes
`reasoning.env` (keeping `remote.env.bak`), renames the SSH alias to `working-side`, runs
`host-repair` on the working side (scheduled task, desktop shortcut, config keys) and then
the probe.
