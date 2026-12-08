# local-offload

English | [简体中文](README.md)

Let **Claude Code on a remote Linux server** borrow the **GPU and memory of your Windows workstation**: Vite, `tsc` and builds run on Windows, pages and WebGL are checked in a GPU-accelerated Chrome on Windows, and the remote host only edits code.

This repository has two roles:

- **Deployment tool**: `local/` (PowerShell, Windows) and `remote/` (bash, Linux) build the bridge.
- **Claude Code skill**: the repository root is the skill directory; cloning it to `~/.claude/skills/local-offload` installs it. On the remote, Claude follows `SKILL.md` and hands heavy work to Windows; on Windows, Claude uses it to deploy and repair the bridge.

No compliance risk: it only reuses mature components, no custom proxy: Windows OpenSSH Server, an SSH reverse tunnel, Mutagen, the Chrome DevTools Protocol, a Windows scheduled task, and [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp).

## How it works

<p align="center"><img src="docs/assets/architecture.en.svg" alt="How local-offload works: Windows exposes its OpenSSH server and GPU Chrome to the remote Linux host through an SSH reverse tunnel, and Mutagen syncs the project folder both ways" width="100%"></p>

Design details (Session 0 and the GPU, process boundaries, quoting, idempotency, what state is kept): [docs/architecture.md](docs/architecture.md) (Chinese).

## Quick start

### Option 1: let Claude Code on Windows deploy it (recommended)

Prerequisites: Git and Claude Code on Windows, and you can SSH into the remote Linux host (with or without a key).

```powershell
git clone git@github.com:EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
```

Then tell Claude Code on Windows: **"Use the local-offload skill to deploy the bridge."** It follows [references/deploy-local.md](references/deploy-local.md) phase by phase: it probes both machines first, asks for all missing information and install permissions in one question, announces each phase as it starts, and then:

1. writes `local/config.local.json`;
2. checks passwordless SSH from Windows to the remote (if there is no key, it gives you one command to run in your own terminal and type the remote password once);
3. checks git / jq / node / Claude Code on the remote and installs this repository to `~/.claude/skills/local-offload` there;
4. in one elevated run (one UAC prompt) installs OpenSSH Server / Mutagen / Chrome, registers the scheduled task, and authorizes the remote host's key;
5. starts the bridge and confirms Chrome renders on the discrete GPU;
6. configures the remote over SSH (`remote.env`, `Host win-local`, the browser MCP) and runs the full verification;
7. prints a handoff message. Paste it into `claude` on the remote; the remote Claude Code then checks the browser MCP from inside its own session.

You only do the three things an agent cannot: click the UAC prompt, type the remote password once if needed, and log in to Claude Code on the remote the first time.

An existing Windows checkout does not need a new clone; a directory junction is enough (no admin rights needed):
`New-Item -ItemType Junction -Path $env:USERPROFILE\.claude\skills\local-offload -Target <checkout>`.
The junction is only needed for Claude Code on Windows to deploy or repair the bridge; day-to-day, the scripts run straight from the checkout.

### Option 2: by hand

Order matters: the remote scripts verify through the tunnel that Windows opens, so set up Windows first.

Windows (PowerShell 7, MSI or portable build; not the Microsoft Store build):

```powershell
cd $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File .\local\setup-host.ps1 -Install -DesktopShortcut -Elevate   # OpenSSH Server / Mutagen / Chrome / scheduled task / desktop shortcut
pwsh -NoProfile -File .\local\init-config.ps1 -RemoteHost <alias> -RemoteProjectPath <linux path> -LocalProjectPath <windows path>
ssh <remoteHost> echo ok                                           # must not ask for a password: Mutagen and the tunnel rely on it
pwsh -NoProfile -File .\local\start-bridge.ps1 -WithChrome
pwsh -NoProfile -File .\local\handoff.ps1 -Format args            # the arguments for the remote setup-ssh-alias.sh
```

Remote Linux:

```bash
git clone git@github.com:EthanYQ/local-offload.git ~/.claude/skills/local-offload
cd ~/.claude/skills/local-offload
remote/setup-ssh-alias.sh <arguments printed by handoff.ps1 -Format args>
remote/setup-mcp.sh       # installs chrome-devtools-mcp globally (no browser download) and registers it with Claude Code
remote/verify-bridge.sh   # tunnel ports → ssh + run-task → CDP → Mutagen round trip → hardware GPU
```

If Windows has not authorized this host's key yet, `setup-ssh-alias.sh` prints one command to run in an elevated PowerShell on Windows and waits for you. When it is done, restart Claude Code and check with `/mcp` that `chrome-devtools` is connected.

Every option and detail: [docs/setup-windows.md](docs/setup-windows.md) (Chinese), [remote/README.md](remote/README.md) (Chinese).

### Check the state at any time

Each side has a read-only probe that takes a few seconds and prints a fix command under every failure:

```bash
pwsh -NoProfile -File .\local\probe.ps1 -Remote   # Windows: this machine, plus the remote over SSH
remote/probe.sh                                    # remote
```

## Daily use

On Windows there is one thing to do: after a reboot or a new logon, **double-click "local-offload bridge" on the desktop** (that is `local\start-bridge.cmd`; deployment creates the shortcut, or run `setup-host.ps1 -DesktopShortcut`). It starts the sync and the tunnel (Claude Code on the remote starts the GPU Chrome itself when it needs to look at a page), closes itself on success, and stays open showing the reason on failure; double-clicking again is safe. To stop, double-click `local\stop-bridge.cmd`.

Only Windows can start the bridge: the tunnel it opens is the remote's only way to reach Windows. Once the tunnel is up, the rest of the maintenance (starting and restarting Chrome, starting and stopping Vite, resuming Mutagen) is done by Claude Code on the remote through the skill; if the tunnel drops, it asks you to double-click again. All of this runs in the background: no window opens and nothing takes your focus, and the debug Chrome keeps rendering while other windows cover it.

What is synced: Mutagen syncs the project folder both ways, except `node_modules`, `.git`, `dist` and `.claude`. Dependencies are installed on Windows (`remote/win-task.sh --cmd 'npm install'`), and git is used on the remote.

By hand:

```bash
remote/verify-bridge.sh                 # run this first when something is wrong
remote/win-task.sh dev-start            # start Vite in the background (detached from SSH)
remote/win-task.sh typecheck            # a task from config.local.json
remote/win-task.sh --cmd 'npm install'  # ad-hoc PowerShell command, sent as Base64
remote/win-task.sh --cmd - <<'PS'       # commands with single quotes or several lines go on stdin
Get-Content 'a b.txt' | Select-String "x"
PS
remote/win-task.sh sync-flush           # push the latest edits to Windows now (typecheck/build/--cmd do this first)
remote/win-task.sh chrome-restart       # recover from WebGL context loss
remote/win-task.sh chrome-gpu           # exit 0 if WebGL uses the hardware GPU
```

All tasks and exit codes: [references/quoting-and-tasks.md](references/quoting-and-tasks.md).

Updating: run `git pull --ff-only` in the skill folder on the remote, then `remote/win-task.sh self-update` to bring the Windows checkout up to date (it refuses, without overwriting anything, if the Windows checkout has local changes). Both sides must run the same revision (the remote scripts call `run-task.ps1` on Windows); both probes compare them.

Don't move the Windows checkout: the scheduled task, the desktop shortcut and `WIN_RUN_TASK` in the remote's `remote.env` all point into it. If you move it, re-run `setup-host.ps1 -DesktopShortcut` and update `WIN_RUN_TASK`.

## Documentation map

| File | Audience | Content |
| --- | --- | --- |
| `README.md` / `README.en.md` | people | What it is, how to install, daily commands (Chinese / English) |
| `docs/setup-windows.md` | people | Every Windows step, with options (Chinese) |
| `docs/troubleshooting.md` | people | Troubleshooting (Chinese) |
| `docs/architecture.md` | people | Design notes (Chinese) |
| `remote/README.md` | people | Remote scripts at a glance (Chinese) |
| `SKILL.md` | Claude | Which side am I on; remote rules, edit → sync → verify loop, recovery playbook |
| `references/deploy-local.md` | Claude (Windows) | Full deployment from the Windows side (phased, probe first) |
| `references/deploy-remote.md` | Claude (remote) | Finishing on the remote, MCP smoke test, what to do when starting on the remote |
| `references/quoting-and-tasks.md` | Claude (people too) | `run-task.ps1` tasks, parameters, exit codes, Base64 |
| `references/webgl-verification.md` | Claude | Verifying Three.js / WebGL on the real GPU |

`references/` only holds material that `SKILL.md` loads on demand; documentation for people lives in `docs/`.

The diagram is generated: edit `docs/assets/gen_architecture_svg.py` and run `python3 docs/assets/gen_architecture_svg.py docs/assets` to rebuild both language versions.

## Security

- The tunnel binds only to the remote's `127.0.0.1`; no public ports are opened. Windows does not open port 22 inbound by default.
- The debug Chrome uses its own `--user-data-dir`; `chrome-restart` and `-StopChrome` only end processes of that profile.
- Nothing machine-specific is committed: `local/config.local.json`, `local/.state/`, `local/*.log`, and the remote `~/.config/local-offload/remote.env` are all outside version control.
- The remote runs commands on Windows over SSH as your Windows account; if that account is an administrator, the session is elevated too. Anyone who can log in to the remote server and read its SSH private key can therefore control this Windows machine as you. Keep the remote account secure, and double-click `stop-bridge.cmd` to close the tunnel when you are not using it.

## Uninstall

Windows (administrator PowerShell):

```powershell
.\local\stop-bridge.ps1 -StopChrome -TerminateMutagen           # close the tunnel, delete the sync session, stop the debug Chrome
Unregister-ScheduledTask LocalOffload-ChromeCDP -Confirm:$false
Remove-Item "$env:USERPROFILE\Desktop\local-offload bridge.lnk" -ErrorAction SilentlyContinue
```

Then remove the remote server's line from `C:\ProgramData\ssh\administrators_authorized_keys` (administrator accounts) or `~\.ssh\authorized_keys`. OpenSSH Server, Mutagen and Chrome are ordinary software; uninstall them if you no longer want them.

On the remote:

```bash
claude mcp remove -s user chrome-devtools
# delete the lines from "# >>> local-offload win-local >>>" to "# <<< local-offload win-local <<<" in ~/.ssh/config
rm -rf ~/.config/local-offload ~/.claude/skills/local-offload
```
