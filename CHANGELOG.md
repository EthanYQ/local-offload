# Changelog

Notable changes, newest first. Each entry says what changed and what an existing install
has to do. Terms: the **working side** is the user's workstation (Windows today), the
**reasoning side** is where Claude Code runs (a small Linux server today).

## Your own files: machine notes and developer notes

A clear line between the skill and what belongs to one machine or one person (README
"Your own files", SKILL.md "The user's own files").

- Kept outside the skill repository, untouched by updates: settings
  (`working/config.local.json`, `reasoning.env`), extensions, and now **machine notes**
  (`notes.md`) and **developer notes** (`dev-notes.md`), in `%USERPROFILE%\.local-offload\`
  on the working side and `~/.config/local-offload/` on the reasoning side. Template:
  `examples/notes.md`.
- Agents read a machine's notes before troubleshooting it and add what they learn there;
  deployment writes them at the end. Facts about one machine no longer go into the docs.
- Docs: machine-specific examples (paths, GPU model, server size) replaced with generic
  ones; developer-only notes removed from the README.
- New section 7 in `docs/setup-working-side.md`: what to add to security software's
  allowlist so it does not interfere with the bridge.
- Existing installs: nothing to update. To start the notes, ask Claude on each side to
  create them from the template.

## Fix: no stray PowerShell window after start-bridge

Starting the bridge from the desktop ("local-offload bridge") with an extension installed
left a console window titled `pwsh.exe` open, and closing it stopped the extension's port
forwards. The processes the bridge starts in the background (the extension tunnel,
`dev-start`, `ext-start`) now run without a window in every session.

- Existing installs: `self-update` on the working side. If the extension tunnel was stopped
  by closing that window, `ext-reload` (or start the bridge again).

## Extensions: ports for other tools

Tools beyond Vite and Chrome (a Blender MCP, a local service) can now be connected without
editing the skill.

- An extension is an `extension.json` (`schema: 1`) in a folder under the user's extensions
  folder: `%USERPROFILE%\.local-offload\extensions` by default, `extensionsPath` in
  `config.local.json` to move it. It lists ports to forward (`reasoningPort` on the
  reasoning side to `workingHost:workingPort`), a health port, and optional `start` / `stop`
  commands for headless tools (started through WMI: no window, survives the SSH call).
- The folder is outside the skill checkout: local extensions are unaffected by skill
  updates, and `self-update` never sees them as local changes. To keep their history, make
  that folder a git repository of its own. The `schema` number guards the format: a newer
  schema is reported as unsupported instead of being misread.
- Extension forwards ride a second SSH tunnel, so `ext-reload` from the reasoning side never
  drops the main tunnel (2222/9222), which carries the reasoning side's own calls.
  `start-bridge` / `stop-bridge` start and stop it with the main one.
- Validation: the main tunnel's ports are refused, a reasoning-side port can belong to one
  extension only (folder-name order), reasoning ports are 1024-65535.
- New run-task tasks `ext-list`, `ext-reload`, `ext-start`, `ext-stop`; `probe.ps1` adds an
  `extensions` check. Examples in `examples/extensions/` (`blender`, `echo-test`); guide in
  `docs/extending.md`, agent rules in SKILL.md ("Other tools: extensions").

**Upgrade:** pull on the reasoning side and `reasoning/work-task.sh self-update`. Nothing
else changes until an extension is added.

## Several projects, and pairing

The bridge used to serve one project, fixed at deployment. It now serves any number, each
a folder on the reasoning side paired with a folder on the working side.

- Config (`working/config.local.json`): `workingDevRoot` and `reasoningDevRoot` (where
  projects live on each side) and `projects`, a list of `{ name, workingPath,
  reasoningPath }` with optional per-project `devServerPort` and `tasks` (merged over the
  top-level `tasks`). A config with the old top-level `reasoningProjectPath` /
  `workingProjectPath` is read as a one-project list; `init-config.ps1` (and therefore
  `host-repair`) rewrites it, and takes `-WorkingDevRoot` / `-ReasoningDevRoot`.
- Deployment asks for the two dev folders; a first project is optional.
- New `reasoning/pair.sh`: `--status` (0 paired, 10 a same-named folder exists under the
  working-side dev folder, 11 none), `--clone` (from origin, else from the reasoning-side
  repository; the clone then gets this side's branch and uncommitted files), `--with
  <path>`, and `--keep reasoning|working` when both folders hold different files. The side
  that gives way has its uncommitted work stashed (`local-offload: before pairing`) and a
  branch tip that would be lost kept as `local-offload-backup/<branch>-<time>`. The first
  sync runs in Mutagen `two-way-safe` mode, so a git-ignored file that differs on both sides
  (`.env`) is reported (exit 13) instead of overwritten; then the session switches to
  `two-way-resolved`.
- SKILL.md: at the start of a task in a project folder, `pair.sh --status`; ask the user
  when a same-named folder exists, clone (and say so) when none does.
- `work-task.sh` passes the caller's folder (git top level of the current directory), so
  project tasks run in that project; `--project <name>` / `$LOCAL_OFFLOAD_PROJECT` pick
  one by name. A folder in no paired project makes project tasks exit 4 with
  `UNPAIRED=<folder>`; `--cmd` then runs in the user's home folder. `git-align.sh`,
  `probe.sh` and `verify-bridge.sh` use the current folder's project too.
- New run-task tasks: `projects`, `project-lookup`, `project-clone`, `project-snapshot`,
  `project-apply`, `project-add`, `project-remove`, `sync-create` (sessions can now be
  created from the reasoning side: the Mutagen daemon in the desktop session makes the
  connection), `sync-pause`. `sync-status` names the conflicting files.
- `start-bridge.ps1` and `stop-bridge.ps1` handle every project's session; the working-side
  probe reports `projects` and one `sync:<name>` check per project. A bridge with no
  project yet still opens the tunnel.
- One project's dev server at a time: `dev-start` in another project stops the previous
  one (they share `vite.log` and usually the port).
- `REASONING_PROJECT` / `WORK_PROJECT` in `reasoning.env` are now only the default for
  scripts run outside a project folder.

**Upgrade:** pull on the reasoning side, `reasoning/work-task.sh self-update`, then
`reasoning/work-task.sh host-repair` (rewrites the config as a project list). Check the dev
folders it guessed (the parents of the existing project) with `reasoning/work-task.sh
projects`; change them with `init-config.ps1 -WorkingDevRoot … -ReasoningDevRoot …` on the
working side.

## Git on both sides

Each side keeps its own `.git` for the project (Mutagen syncs the files, never `.git`), so
the user can commit on the working side (IDE, SourceTree) and Claude on the reasoning side.

- New `reasoning/git-align.sh`: moves the side that is behind to the other side's commit
  and branch (fast-forward only) without touching files. It stops with exit 2 when the
  histories diverged, when the behind side's HEAD moved more recently (a deliberate
  reset), or when the side to move has staged changes. `--check` only reports.
- Commits travel over the working side's existing SSH access to the reasoning host, as
  `refs/local-offload/{working,reasoning}/HEAD` in both repositories.
- Line endings: `git-align.sh --eol` sets `core.autocrlf=input` in both repositories, so a
  checkout has the same bytes on both sides and CRLF becomes LF on commit. A Windows
  checkout with `core.autocrlf=true` used to show every CRLF file as modified on the
  reasoning side. It also refreshes files that differed only in line endings (nothing new
  is staged).
- New run-task tasks `git-state`, `git-adopt`, `git-eol` (the working-side halves).
- `work-task.sh` passes the reasoning side's HEAD to project tasks and `--cmd`; the working
  side prints a `[local-offload] 两端 git HEAD 不同` line when the repositories differ.
  Built-in tasks never get the extra argument, so `self-update` still works against an
  older working side.
- `work-task.sh` accepts `/` in task arguments (branch names).
- `probe.sh` adds `git` (same commit on both sides) and `git-eol` checks.

**Upgrade:** pull on the reasoning side, `reasoning/work-task.sh self-update`, then
`reasoning/git-align.sh --eol` once per project.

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
