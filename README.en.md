# local-offload

English | [简体中文](README.md)

Let the **reasoning side** (a remote Linux server where Claude Code runs) borrow the **GPU and memory of the working side** (your Windows workstation): Vite, `tsc` and builds run on the working side, pages and WebGL are checked in a GPU-accelerated Chrome there, and the reasoning side only thinks and edits code.

This repository has two roles:

- **Deployment tool**: `working/` (working-side scripts, currently Windows PowerShell) and `reasoning/` (reasoning-side scripts, Linux bash) build the bridge.
- **Claude Code skill**: the repository root is the skill directory; cloning it to `~/.claude/skills/local-offload` installs it. On the reasoning side, Claude Code follows `SKILL.md` and hands heavy work to the working side; on the working side, Claude Code uses it to deploy and repair the bridge.

It only reuses established components, with no custom proxy: Windows OpenSSH Server, an SSH reverse tunnel, Mutagen, the Chrome DevTools Protocol, a Windows scheduled task, and [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp).

### Terms

"Local" and "remote" mean opposite machines to you and to Claude, so this project names the machines by role instead:

| Name | What it is | Today | Repo folder | Names in scripts |
| --- | --- | --- | --- | --- |
| **working side** | your workstation: runs builds, the dev server, GPU Chrome and other tools; opens the tunnel | Windows | `working/` | `$WORK`, `WORK_*`, `workingDevRoot`, `workingPath` |
| **reasoning side** | where Claude Code runs, edits code and decides what to run | small Linux server | `reasoning/` | `REASONING_*`, `reasoningHost`, `reasoningDevRoot`, `reasoningPath` |

Windows and Linux are named only for platform facts (PowerShell, the Windows desktop, cmd.exe). Upgrading from the old names: see [CHANGELOG.md](CHANGELOG.md).

## How it works

<p align="center"><img src="docs/assets/architecture.en.svg" alt="How local-offload works: the working side exposes its OpenSSH server and GPU Chrome to the reasoning side through an SSH reverse tunnel, and Mutagen syncs the project folder both ways" width="100%"></p>

Design details (Session 0 and the GPU, process boundaries, quoting, idempotency, what state is kept): [docs/architecture.md](docs/architecture.md) (Chinese).

## Quick start

### Option 1: let Claude Code on the working side deploy it (recommended)

Prerequisites: Git and Claude Code are installed on the working side (Windows), and you can SSH into the reasoning side (with or without a key).

```powershell
git clone git@github.com:EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
```

Then tell Claude Code on the working side: **"Use the local-offload skill to deploy the bridge."** It follows [references/deploy-working.md](references/deploy-working.md) in phases: it first probes both machines, asks for all missing information and permissions in one go, announces each phase as it starts, and then:

1. asks for the **dev folder** on each side (where your projects live) and writes `working/config.local.json`;
2. makes sure the working side can SSH to the reasoning side without a password (if there is no key, it gives you one command to run, which asks for the reasoning side's password once in your own terminal);
3. checks git / jq / node / Claude Code on the reasoning side and installs this repository to `~/.claude/skills/local-offload` there;
4. in one elevated run (one UAC prompt) installs OpenSSH Server / Mutagen / Chrome, registers the scheduled task, and authorizes the reasoning side's public key;
5. starts the bridge and confirms Chrome uses the discrete GPU;
6. configures the reasoning side over SSH (`reasoning.env`, `Host working-side`, the browser MCP) and runs the full verification;
7. prints a handoff message. Run `claude` in a project folder on the reasoning side and paste it; that Claude Code then checks the browser MCP from inside its own session and pairs the project with the working side.

You only do the three things an agent cannot: click the UAC prompt, type the reasoning side's password once if needed, and log in to Claude Code on the reasoning side the first time.

An existing working-side checkout does not need a new clone; a directory junction is enough (no admin rights needed):
`New-Item -ItemType Junction -Path $env:USERPROFILE\.claude\skills\local-offload -Target <checkout>`.
The junction is only needed for Claude Code on the working side to deploy or repair the bridge; day-to-day, the scripts run straight from the checkout.

### Option 2: by hand

Order matters: the reasoning-side scripts verify through the tunnel the working side opens, so set up the working side first.

Working side (PowerShell 7, MSI or portable build, not the Store version):

```powershell
cd $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File .\working\setup-host.ps1 -Install -DesktopShortcut -Elevate   # OpenSSH Server / Mutagen / Chrome / scheduled task / desktop shortcut
pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost <alias> -WorkingDevRoot <windows dev folder> -ReasoningDevRoot <linux dev folder>
ssh <reasoningHost> echo ok                                        # must not ask for a password: Mutagen and the tunnel depend on it
pwsh -NoProfile -File .\working\start-bridge.ps1 -WithChrome
pwsh -NoProfile -File .\working\handoff.ps1 -Format args            # the arguments for setup-ssh-alias.sh on the reasoning side
```

Reasoning side:

```bash
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload
reasoning/setup-ssh-alias.sh <the arguments printed by handoff.ps1 -Format args>
reasoning/setup-mcp.sh       # installs chrome-devtools-mcp globally (no browser download) and registers it with Claude Code
cd <a project folder on the reasoning side> && ~/.claude/skills/local-offload/reasoning/pair.sh --status   # pair it, see "Several projects" below
~/.claude/skills/local-offload/reasoning/verify-bridge.sh   # tunnel ports → ssh + run-task → CDP → Mutagen round trip → hardware GPU
```

If the working side has not authorized the reasoning side's public key yet, `setup-ssh-alias.sh` prints a command to run in an administrator PowerShell on the working side, then waits for you. Afterwards restart Claude Code and check with `/mcp` that `chrome-devtools` is connected.

Every step's parameters and details: [docs/setup-working-side.md](docs/setup-working-side.md), [reasoning/README.md](reasoning/README.md) (Chinese).

### Check the state at any time

Each side has a read-only probe that takes a few seconds and prints a fix command under every failure:

```bash
pwsh -NoProfile -File .\working\probe.ps1 -Reasoning   # working side: this machine, plus the reasoning side over SSH
reasoning/probe.sh                                       # reasoning side
```

## Daily use

On the working side there is one thing to do: after a reboot or a new logon, **double-click "local-offload bridge" on the desktop** (that is `working\start-bridge.cmd`; deployment creates the shortcut, or run `setup-host.ps1 -DesktopShortcut`). It starts the sync and the tunnel (Claude Code on the reasoning side starts the GPU Chrome itself when it needs to look at a page), closes itself on success, and stays open showing the reason on failure; double-clicking again is safe. To stop, double-click `working\stop-bridge.cmd`.

Only the working side can start the bridge: the tunnel it opens is the reasoning side's only way in. Once the tunnel is up, the rest of the maintenance (starting and restarting Chrome, starting and stopping Vite, resuming Mutagen) is done by Claude Code on the reasoning side through the skill; if the tunnel drops, it asks you to double-click again. All of this runs in the background: no window opens and nothing takes your focus, and the debug Chrome keeps rendering while other windows cover it.

Several projects: each project is a folder on the reasoning side paired with a folder on the working side, with its own Mutagen session. When you clone a new project on the reasoning side and ask Claude to start work there, it first runs `reasoning/pair.sh --status`. If the working side's dev folder already has a folder of that name, it asks you whether to pair with it, use another folder, or leave the project unpaired; if not, it tells you and clones it into the working side's dev folder (from origin when it can, with the reasoning side's uncommitted changes carried over). When the two folders hold different files it lists the differences and asks which side to keep; the side that gives way has its uncommitted work stashed and any branch tip that would be lost kept as a `local-offload-backup/*` branch, so nothing is deleted. `$WORK` tasks run in the project of the current folder; Vite runs for one project at a time. Details: [references/projects.md](references/projects.md).

What is synced: Mutagen syncs each project's folder both ways, except `node_modules`, `.git`, `dist` and `.claude`. Dependencies are installed on the working side (`reasoning/work-task.sh --cmd 'npm install'`).

Git: each side has its own repository over the same (synced) files, so either side can commit, switch branches and push; for example you in SourceTree on the working side and Claude on the reasoning side. After one side moves HEAD, `reasoning/git-align.sh` moves the other side's branch and index to the same commit without changing any file; it stops and asks when the histories diverged or a reset looks deliberate. Both repositories use `core.autocrlf=input` (`git-align.sh --eol`), so checkouts have identical line endings and CRLF becomes LF on commit; in your own projects you can also commit a `.gitattributes` to pin the rules.

By hand (on the reasoning side):

```bash
reasoning/verify-bridge.sh                   # run this first when something is wrong
reasoning/work-task.sh dev-start             # start Vite in the background (detached from SSH)
reasoning/work-task.sh typecheck             # a task from config.local.json
reasoning/work-task.sh --cmd 'npm install'   # ad-hoc PowerShell command, sent as Base64
reasoning/work-task.sh --cmd - <<'PS'        # commands with single quotes or several lines go on stdin
Get-Content 'a b.txt' | Select-String "x"
PS
reasoning/work-task.sh sync-flush            # push the latest edits to the working side now (typecheck/build/--cmd do this first)
reasoning/work-task.sh chrome-restart        # recover from WebGL context loss
reasoning/work-task.sh chrome-gpu            # exit 0 if WebGL uses the hardware GPU
reasoning/git-align.sh                       # put both project repositories on the same commit (--check only reports)
reasoning/pair.sh --status                   # is the current folder's project paired? (--clone / --with <path> pair it)
reasoning/work-task.sh projects              # the paired projects; --project <name> runs a task in another one
```

All tasks and exit codes: [references/quoting-and-tasks.md](references/quoting-and-tasks.md).

Other tools (a Blender MCP, say): each tool's `extension.json` should be placed in the working side's extensions folder (default `%USERPROFILE%\.local-offload\extensions`, `extensionsPath` in `config.local.json` to change it), listing the ports to forward; then run `reasoning/work-task.sh ext-reload` on the reasoning side. The main tunnel keeps running. Local extensions are unaffected by skill updates. Format, validation rules and a complete Blender example (in Chinese): [docs/extending.md](docs/extending.md).

Updating: run `git pull --ff-only` in the skill folder on the reasoning side, then `reasoning/work-task.sh self-update` to bring the working-side checkout up to date (it refuses, without overwriting anything, if that checkout has uncommitted changes). Both sides must run the same revision (the reasoning-side scripts call `run-task.ps1` on the working side); both probes compare them. Notable changes and upgrade steps are in [CHANGELOG.md](CHANGELOG.md).

Don't move the working-side checkout (project folders can move: `project-remove`, then `pair.sh --with <new path>` on the reasoning side): the scheduled task, the desktop shortcut and `WORK_RUN_TASK` in the reasoning side's `reasoning.env` all point into it. If you move it, run `run-task.ps1 -Task host-repair` (re-points the scheduled task and the shortcut) and update `WORK_RUN_TASK`.

## Your own files

The skill repository holds only what is true for every install: behaviour, defaults, templates. Whatever belongs to one machine or one person lives in your own files, outside the repository; skill updates do not affect them:

| What | Working side | Reasoning side | Template in the repository |
| --- | --- | --- | --- |
| Settings | `working/config.local.json` (git-ignored) | `~/.config/local-offload/reasoning.env` | `working/config.example.json`; `reasoning.env` is written by `setup-ssh-alias.sh` |
| Extensions | `%USERPROFILE%\.local-offload\extensions\` | none | `examples/extensions/` |
| Machine notes | `%USERPROFILE%\.local-offload\notes.md` | `~/.config/local-offload/notes.md` | `examples/notes.md` |
| Developer notes | `%USERPROFILE%\.local-offload\dev-notes.md` | `~/.config/local-offload/dev-notes.md` | none |

- **Machine notes** record what is true of that machine only: where tools are installed, which security software runs and what has been allowlisted, problems met and how they were fixed, decisions you made. Claude reads them before troubleshooting that machine, adds what it learns and tells you; you can edit them too.
- **Developer notes** matter only if you change the skill itself: your conventions, test recipes, reminders. Claude reads them before editing the skill.
- Never put passwords, private keys or tokens in these files.

## Documentation map

| File | Audience | Content |
| --- | --- | --- |
| `README.md` / `README.en.md` | people | What it is, how to install, daily commands (Chinese / English) |
| `docs/setup-working-side.md` | people | Every working-side step, with options (Chinese) |
| `docs/troubleshooting.md` | people | Troubleshooting (Chinese) |
| `docs/architecture.md` | people | Design notes (Chinese) |
| `docs/extending.md` | people | Extensions: ports for other tools such as a Blender MCP (Chinese); examples in `examples/extensions/` |
| `examples/notes.md` | people and Claude | Template for machine notes (see the previous section) |
| `reasoning/README.md` | people | Reasoning-side scripts at a glance (Chinese) |
| `CHANGELOG.md` | people | Notable changes and upgrade steps |
| `SKILL.md` | Claude | Terms; which side am I on; where your own files live; reasoning-side rules, edit → sync → verify loop, recovery playbook |
| `references/deploy-working.md` | Claude (working side) | Full deployment from the working side (phased, probe first) |
| `references/deploy-reasoning.md` | Claude (reasoning side) | Finishing on the reasoning side, MCP smoke test, what to do when starting there |
| `references/quoting-and-tasks.md` | Claude (people too) | `run-task.ps1` tasks, parameters, exit codes, Base64 |
| `references/webgl-verification.md` | Claude | Verifying Three.js / WebGL on the real GPU |
| `references/projects.md` | Claude (people too) | Several projects and pairing (`pair.sh`) in detail |

## Security

- The tunnel binds only to the reasoning side's `127.0.0.1`; no public ports are opened. The working side does not open port 22 inbound by default.
- The debug Chrome uses its own `--user-data-dir`; `chrome-restart` and `-StopChrome` only end processes of that profile.
- Nothing machine-specific is committed: settings, extensions and notes are [your own files](#your-own-files); runtime state and logs (`working/.state/`, `working/*.log`) are git-ignored.
- The reasoning side runs commands on the working side over SSH as your Windows account; if that account is an administrator, the session is elevated too. Anyone who can log in to the reasoning-side server and read its SSH private key can therefore control the working side as you. Keep that server account secure, and double-click `stop-bridge.cmd` to close the tunnel when you are not using it.

## Uninstall

Working side (administrator PowerShell):

```powershell
.\working\stop-bridge.ps1 -StopChrome -TerminateMutagen           # close the tunnel, delete the sync session, stop the debug Chrome
Unregister-ScheduledTask LocalOffload-ChromeCDP -Confirm:$false
Remove-Item "$env:USERPROFILE\Desktop\local-offload bridge.lnk" -ErrorAction SilentlyContinue
```

Then remove the reasoning side's line from `C:\ProgramData\ssh\administrators_authorized_keys` (administrator accounts) or `~\.ssh\authorized_keys`. Extensions and machine notes are in `%USERPROFILE%\.local-offload`; delete it if you no longer need them. OpenSSH Server, Mutagen and Chrome are ordinary software; uninstall them if you no longer want them.

On the reasoning side:

```bash
claude mcp remove -s user chrome-devtools
# delete the lines from "# >>> local-offload working-side >>>" to "# <<< local-offload working-side <<<" in ~/.ssh/config
rm -rf ~/.config/local-offload ~/.claude/skills/local-offload   # also deletes this side's machine notes: back them up first if you want them
```
