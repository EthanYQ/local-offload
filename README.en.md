# local-offload

English | [简体中文](README.md)

Lets Claude Code on a small Linux server (the **reasoning side**) use the GPU and memory of a Windows workstation (the **working side**). Vite, `tsc` and builds run on the working side; pages and WebGL are checked in a GPU-accelerated Chrome there; the reasoning side only reasons and edits code.

This repository is both:

- **A deployment tool**: `working/` (working-side scripts, PowerShell 7) and `reasoning/` (reasoning-side scripts, bash).
- **A Claude Code skill**: the repository root is the skill directory; cloning it to `~/.claude/skills/local-offload` installs it. On the reasoning side, Claude Code follows `SKILL.md` and hands heavy work to the working side; on the working side, Claude Code uses it to deploy and repair the bridge.

It uses only existing components, with no custom proxy: Windows OpenSSH Server, an SSH reverse tunnel, Mutagen, the Chrome DevTools Protocol, a Windows scheduled task and [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp).

### Terms

"Local" and "remote" mean opposite machines to the user and to Claude, so this project names the machines by role:

| Name | Description | Platform today | Repository folder | Names in scripts |
| --- | --- | --- | --- | --- |
| **working side** | The user's workstation: runs builds, the dev server, GPU Chrome and other tools; opens the tunnel | Windows | `working/` | `$WORK`, `WORK_*`, `workingDevRoot`, `workingPath` |
| **reasoning side** | Where Claude Code runs, edits code and decides what to run | Small Linux server | `reasoning/` | `REASONING_*`, `reasoningHost`, `reasoningDevRoot`, `reasoningPath` |

Windows and Linux are named only for platform facts (PowerShell, the Windows desktop, cmd.exe). Migrating from the old names: see [CHANGELOG.md](CHANGELOG.md).

## How it works

<p align="center"><img src="docs/assets/architecture.en.svg" alt="How local-offload works: the working side exposes its OpenSSH server and GPU Chrome to the reasoning side through an SSH reverse tunnel, and Mutagen syncs the project folder both ways" width="100%"></p>

Design details (Session 0 and the GPU, process boundaries, quoting, idempotency): [docs/architecture.md](docs/architecture.md) (Chinese).

## Quick start

### Option 1: deploy with Claude Code on the working side (recommended)

Prerequisites:

- Git and Claude Code are installed on the working side.
- The working side can log in to the reasoning side over SSH (password or key).

```powershell
git clone git@github.com:EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
```

In Claude Code on the working side, enter: **"Use the local-offload skill to deploy the bridge."** Deployment follows [references/deploy-working.md](references/deploy-working.md) in phases. It probes both machines, asks for all missing information and permissions at once, and then:

1. Records the **dev folder** on each side and writes `working/config.local.json`.
2. Sets up passwordless SSH from the working side to the reasoning side.
3. Checks git, jq, node and Claude Code on the reasoning side and installs the skill there.
4. In one elevated run (one UAC prompt), installs OpenSSH Server, Mutagen and Chrome, registers the scheduled task and authorizes the reasoning side's public key.
5. Starts the bridge and confirms that Chrome uses the hardware GPU.
6. Configures the reasoning side over SSH (`reasoning.env`, `Host working-side`, the browser MCP) and verifies the bridge.
7. Prints a handoff message. Run `claude` in a project folder on the reasoning side and paste it; Claude Code there checks the browser MCP and pairs the project.

The user only has to confirm the UAC prompt, enter the reasoning side's password once if there is no key, and log in to Claude Code on the reasoning side the first time.

The working side's skill must be installed at `%USERPROFILE%\.claude\skills\local-offload`, and the bridge runs from there: the scheduled task, the desktop shortcut and `WORK_RUN_TASK` in the reasoning side's `reasoning.env` all point to it. Clones elsewhere (such as a checkout for developing this skill) do not run the bridge. When the bridge runs from another folder, `probe.ps1` (`skill`) and `probe.sh` (`working-skill`) warn; see "Moving the working-side checkout" to migrate.

### Option 2: manual deployment

The reasoning-side scripts verify through the tunnel that the working side opens, so set up the working side first.

Working side (PowerShell 7, MSI or portable build; the Microsoft Store build is not supported):

```powershell
cd $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File .\working\setup-host.ps1 -Install -DesktopShortcut -Elevate   # OpenSSH Server, Mutagen, Chrome, scheduled task, desktop shortcut
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost <alias> -WorkingDevRoot <Windows dev folder> -ReasoningDevRoot <Linux dev folder>
ssh <reasoningHost> echo ok                                        # must not ask for a password: Mutagen and the tunnel depend on it
pwsh -NoProfile -File .\working\start-bridge.ps1 -WithChrome
pwsh -NoProfile -File .\working\handoff.ps1 -Format args            # prints the arguments for setup-ssh-alias.sh
```

Reasoning side:

```bash
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload
reasoning/setup-ssh-alias.sh <arguments printed by handoff.ps1 -Format args>
reasoning/setup-claude.sh    # installs chrome-devtools-mcp globally (no browser download), registers it and the hooks with Claude Code; then restart Claude Code
cd <project folder on the reasoning side> && ~/.claude/skills/local-offload/reasoning/pair.sh --status   # pair the project, see "Several projects"
~/.claude/skills/local-offload/reasoning/verify-bridge.sh   # tunnel ports → ssh + run-task → CDP → Mutagen round trip → hardware GPU
```

If the working side has not authorized the reasoning side's public key, `setup-ssh-alias.sh` prints a command to run in an administrator PowerShell on the working side and waits. Then restart Claude Code and check with `/mcp` that `chrome-devtools` is connected.

Parameters for every step: [docs/setup-working-side.md](docs/setup-working-side.md), [reasoning/README.md](reasoning/README.md) (Chinese).

### Check the state

Each side has a read-only probe that takes a few seconds and prints a fix command under each failure:

```bash
pwsh -NoProfile -File .\working\probe.ps1 -Reasoning   # working side: this machine, and the reasoning side over SSH
reasoning/probe.sh                                       # reasoning side
```

## Daily use

### Start and stop

After a reboot or a new logon, double-click the **local-offload bridge** desktop shortcut on the working side (`working\start-bridge.cmd`; deployment creates it, or run `setup-host.ps1 -DesktopShortcut`). It starts the sync and the tunnel; the window closes on success and stays open with the reason on failure. Running it again is safe. To stop the bridge, double-click **local-offload bridge (stop)** (`working\stop-bridge.cmd`, created with the start shortcut).

The bridge can also stop itself when idle: set `tunnelIdleHours` in `config.local.json` (or `init-config.ps1 -TunnelIdleHours <hours>`). After that many hours with no SSH session from the reasoning side and no CDP client, the tunnel closes and sync pauses. The default `0` turns this off. The reason is logged in `working/.state/watchdog.log`; the start shortcut reopens the bridge. Details: [docs/setup-working-side.md](docs/setup-working-side.md#4-启动与停止).

Only the working side can open the tunnel, and the tunnel is the reasoning side's only way in. Once it is up, Claude Code on the reasoning side handles the rest (starting and restarting Chrome, starting and stopping Vite, resuming Mutagen); if the tunnel drops, it asks the user to run the shortcut again. All of this runs in the background: no window opens, focus is never taken, and the debug Chrome keeps rendering when other windows cover it.

### Several projects

Each project consists of one folder on the reasoning side and one on the working side, with its own Mutagen session.

When a task starts in an unpaired project, Claude runs `reasoning/pair.sh --status` and acts on the result:

| Situation | Action |
| --- | --- |
| A non-empty folder of the same name exists under the working-side dev folder | Ask the user: pair with it, use another folder, or leave the project unpaired |
| No such folder, or it is empty | Create an empty folder under the working-side dev folder and pair; the first sync fills it from the reasoning side |

Pairing never deletes data. The working-side folder's previous files move as a whole to the sibling `<folder>.local-offload-bak-<yyyyMMdd-HHmmss>`; the pairing output names it. The reasoning-side folder need not be a git repository.

`$WORK` tasks run in the project that contains the current folder. One project's Vite dev server runs at a time. Details: [references/projects.md](references/projects.md).

### What is synced

Mutagen syncs each project folder both ways, excluding `node_modules`, `.git`, `dist` and `.claude`. Dependencies are installed on the working side: `reasoning/work-task.sh --cmd 'npm install'`.

### Git

The project's git repository lives only on the reasoning side. The working-side folder is a build mirror without `.git` (Mutagen does not sync `.git`). Commits, branch switches and pushes happen on the reasoning side; the user can review and edit the reasoning side's files directly through VS Code Remote-SSH.

- `probe.sh` reports a `.git` left in a working-side folder as a `working-git` warning; `work-task.sh --project <name> project-detach-git` moves it to `%USERPROFILE%\.local-offload\git-backups\` and deletes nothing.
- Tools that read git during a build (husky, `git describe`) find no repository on the working side: skip husky with `HUSKY=0`, and pass versions in through an environment variable.

### Common commands (reasoning side)

```bash
reasoning/verify-bridge.sh                   # run this first when something is wrong
reasoning/work-task.sh dev-start             # start Vite in the background (detached from SSH)
reasoning/work-task.sh typecheck             # a task defined in config.local.json
reasoning/work-task.sh --cmd 'npm install'   # ad-hoc PowerShell command, sent as Base64
reasoning/work-task.sh --cmd - <<'PS'        # commands with single quotes or several lines go on stdin
Get-Content 'a b.txt' | Select-String "x"
PS
reasoning/work-task.sh sync-flush            # sync the latest edits now (typecheck, build and --cmd do this first)
reasoning/work-task.sh chrome-restart        # recover from WebGL context loss
reasoning/work-task.sh chrome-gpu            # exit 0 if WebGL uses the hardware GPU
reasoning/pair.sh --status                   # is the current project paired? (--clone / --with <path> to pair)
reasoning/work-task.sh projects              # paired projects; --project <name> runs a task in another one
```

All tasks and exit codes: [references/quoting-and-tasks.md](references/quoting-and-tasks.md).

### Extensions

Other tools, such as a Blender MCP, connect through extensions. Each tool's `extension.json` should be placed in the working side's extensions folder (default `%USERPROFILE%\.local-offload\extensions`; set `extensionsPath` in `config.local.json` to change it) and lists the ports to forward. Then run `reasoning/work-task.sh ext-reload` on the reasoning side. Extensions use a separate tunnel, so the main tunnel is not affected. Local extensions are unaffected by skill updates. Format, validation rules and a Blender example (Chinese): [docs/extending.md](docs/extending.md).

### Updating

```bash
git -C ~/.claude/skills/local-offload pull --ff-only   # reasoning side
reasoning/work-task.sh self-update                     # working-side checkout (refused if it has uncommitted changes)
```

Both sides must speak the same protocol: the integer in the `PROTOCOL` file, bumped when the interface between the reasoning-side scripts and `run-task.ps1` changes. Both probes compare it, and the commits may differ. A mismatch is reported with the command that fixes it (usually `self-update`). Notable changes and upgrade steps: [CHANGELOG.md](CHANGELOG.md).

### Moving the working-side checkout

The scheduled task, the desktop shortcut and `WORK_RUN_TASK` in the reasoning side's `reasoning.env` all point to the checkout that runs the bridge, which should be `%USERPROFILE%\.claude\skills\local-offload`. When the bridge runs from another folder, migrate on the working side:

```powershell
$skill = "$env:USERPROFILE\.claude\skills\local-offload"
git clone <repository URL> $skill                                     # skip if installed
Copy-Item <old checkout>\working\config.local.json $skill\working\
<old checkout>\working\stop-bridge.cmd                                # stops the tunnels, pauses sync
pwsh -NoProfile -File $skill\working\run-task.ps1 -Task host-repair    # scheduled task and shortcuts (start, stop) -> new checkout
pwsh -NoProfile -File $skill\working\handoff.ps1 -Format env           # prints the new WORK_RUN_TASK
```

Then start the bridge from the desktop shortcut and update `WORK_RUN_TASK` in `~/.config/local-offload/reasoning.env` on the reasoning side. Extensions, machine notes and Mutagen sessions live outside the checkout and need no migration. The old checkout no longer runs the bridge; delete it or keep it for development only.

Project folders can move: `project-remove`, then `pair.sh --with <new path>` on the reasoning side.

## User files

The skill repository holds only what is true for every install: behaviour, defaults and templates. Anything that belongs to one machine or one user is kept in user files, outside the repository and unaffected by skill updates:

| What | Working side | Reasoning side | Template in the repository |
| --- | --- | --- | --- |
| Settings | `working/config.local.json` (git-ignored) | `~/.config/local-offload/reasoning.env` | `working/config.example.json`; `reasoning.env` is written by `setup-ssh-alias.sh` |
| Extensions | `%USERPROFILE%\.local-offload\extensions\` | none | `examples/extensions/` |
| Machine notes | `%USERPROFILE%\.local-offload\notes.md` | `~/.config/local-offload/notes.md` | `examples/notes.md` |
| Developer notes | `%USERPROFILE%\.local-offload\dev-notes.md` | `~/.config/local-offload/dev-notes.md` | none |

- **Machine notes**: facts true of that machine only: where tools are installed, security software and its allowlist, known problems and their fixes, decisions the user made. Claude reads them before troubleshooting that machine, adds what it learns and tells the user; the user can edit them too.
- **Developer notes**: used only when changing the skill itself: conventions, test recipes, reminders. Claude reads them before editing the skill.
- These files must not contain passwords, private keys or tokens.

## Documentation

| File | Audience | Content |
| --- | --- | --- |
| `README.md` / `README.en.md` | users | Overview, installation, daily use (Chinese / English) |
| `docs/setup-working-side.md` | users | Working-side steps and parameters (Chinese) |
| `docs/troubleshooting.md` | users | Troubleshooting (Chinese) |
| `docs/architecture.md` | users | Design notes (Chinese) |
| `docs/extending.md` | users | Extensions: forwarding ports for other tools such as a Blender MCP (Chinese); examples in `examples/extensions/` |
| `examples/notes.md` | users and Claude | Machine notes template |
| `reasoning/README.md` | users | Reasoning-side scripts at a glance (Chinese) |
| `CHANGELOG.md` | users | Notable changes and upgrade steps |
| `SKILL.md` | Claude | Terms, side detection, reasoning-side rules, edit → sync → verify loop, task list, pairing, git, extensions |
| `references/deploy-working.md` | Claude (working side) | Full deployment from the working side |
| `references/deploy-reasoning.md` | Claude (reasoning side) | Finishing on the reasoning side, MCP smoke test, handoff when starting there |
| `references/quoting-and-tasks.md` | Claude, users | `run-task.ps1` tasks, parameters, exit codes, Base64 |
| `references/webgl-verification.md` | Claude | Verifying Three.js / WebGL on the hardware GPU |
| `references/projects.md` | Claude, users | Several projects and pairing (`pair.sh`) |
| `references/recovery.md` | Claude | Recovery playbook: symptoms and fixes on the reasoning side |
| `references/user-files.md` | Claude | The user's own files: settings, extensions, machine notes, developer notes |

## Security

- The tunnel binds only to the reasoning side's `127.0.0.1`; no public ports are opened. The working side does not open port 22 inbound by default.
- The debug Chrome uses its own `--user-data-dir`; `chrome-restart` and `-StopChrome` end only that profile's processes.
- Nothing machine-specific is committed: settings, extensions and notes are [user files](#user-files); runtime state and logs (`working/.state/`, `working/*.log`) are git-ignored.
- The reasoning side runs commands on the working side over SSH as the user's Windows account; if that account is an administrator, the session is elevated too. Anyone who can log in to the reasoning side and read its SSH private key can control the working side. Keep the reasoning-side account secure, and run `stop-bridge.cmd` to close the tunnel when it is not in use, or set `tunnelIdleHours` so the bridge stops itself when idle.
- The working side authorizes the reasoning side's key with `restrict`: the key cannot forward ports or the agent, and gets no pty.

## Uninstall

Working side (administrator PowerShell):

```powershell
.\working\stop-bridge.ps1 -StopChrome -TerminateMutagen           # close the tunnel, delete the sync sessions, stop the debug Chrome
Unregister-ScheduledTask LocalOffload-ChromeCDP -Confirm:$false
Remove-Item "$env:USERPROFILE\Desktop\local-offload bridge.lnk" -ErrorAction SilentlyContinue
```

Then remove the reasoning side's key from `C:\ProgramData\ssh\administrators_authorized_keys` (administrator accounts) or `~\.ssh\authorized_keys`. Extensions and machine notes are in `%USERPROFILE%\.local-offload`; delete it if they are no longer needed. OpenSSH Server, Mutagen and Chrome can be uninstalled as needed.

Reasoning side:

```bash
claude mcp remove -s user chrome-devtools
# delete the lines from "# >>> local-offload working-side >>>" to "# <<< local-offload working-side <<<" in ~/.ssh/config
rm -rf ~/.config/local-offload ~/.claude/skills/local-offload   # also deletes this side's machine notes; back them up first if needed
```
