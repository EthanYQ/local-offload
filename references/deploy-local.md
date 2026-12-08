# Deploying the bridge from the Windows side

You are Claude Code on the user's Windows workstation. Goal: take this machine and the
remote Linux host from whatever state they are in to a verified bridge, then hand the
user one message for Claude Code on the remote. Run it as a workflow, not a conversation.

`$SKILL` below is the directory this file's SKILL.md was loaded from. Run every script as
`pwsh -NoProfile -File "$SKILL/local/<script>.ps1" …` (from Git Bash or PowerShell alike).
Read human-facing details in `$SKILL/docs/setup-windows.md` only if a step fails in a way
this file does not cover.
Commands are written for Git Bash (Claude Code's default shell on Windows); in a
PowerShell tool use `$env:TEMP` / `$env:USERPROFILE` for `$TEMP` / `$USERPROFILE`.

## How to run this workflow

- **Probe, plan, act, re-probe.** Start every phase by reading the probe (below), do only
  the steps whose checks fail, then re-run the probe and show the user the lines that
  changed. Never report a phase as done from a script's exit code alone.
- **Announce each phase** in one line before starting it, e.g.
  `local-offload 3/7 · Remote prerequisites: Claude Code missing, skill not installed.`
  At the end of a phase, one line with the result.
- **Ask once, up front.** Gather every missing input and every permission in phase 0 in a
  single question. Later, ask only when a check shows something you could not foresee.
- **The user does three things you cannot:** click the UAC prompt, type their remote
  password once if this machine has no key on the remote, and log in to Claude Code on
  the remote. Never ask for a password or try to type one; give the exact command and wait.
- **Everything is idempotent.** On failure, fix the cause and re-run the same step. Do not
  hand-edit `~/.ssh/config` managed blocks or `remote.env`; re-run the script that owns them.
- **Stop rule:** if the same step fails twice with the same error, stop, show the probe
  output and the error, and ask the user.
- Do not install anything the user did not approve in phase 0.

## The probe

```bash
pwsh -NoProfile -File "$SKILL/local/probe.ps1" -Remote
```

Read-only, ~10 s. One line per check (`[ OK ]`, `[FAIL]`, `[WARN]`, `[ -- ]` skipped) and
a `fix:` hint under failures; `-Json` for machine-readable output. Without `-Remote` it
skips the checks that go over SSH. Check ids used below are in `code`.

| Phase | Checks it fixes |
| --- | --- |
| 0 Orient | (reads all) |
| 1 Config | `config` |
| 2 Windows → remote SSH | `remote-ssh` |
| 3 Remote prerequisites | `remote-tools`, `remote-claude`, `remote-skill` |
| 4 Windows host | `pwsh`, `sshd`, `mutagen`, `chrome`, `schtask`, `skill`, and the remote key |
| 5 Bridge | `tunnel`, `sync`, `cdp`, `remote-listen` |
| 6 Remote config | `remote-env`, `remote-to-win`, `remote-mcp` |
| 7 Verify and hand off | everything |

## 0. Orient

1. If `pwsh` itself is missing (`pwsh: command not found`), PowerShell 7 must come first:
   ask, then `winget install --id Microsoft.PowerShell --source winget` and call it as
   `"C:\Program Files\PowerShell\7\pwsh.exe"` until a new terminal picks up PATH. A
   `WindowsApps\pwsh.exe` (Store) build cannot be used by sshd; install the MSI as well.
2. Run the probe. Show the user a short plan: the phases that have failing checks.
3. Ask, in one question, for what is still unknown:
   - **Remote host** as this machine reaches it: an alias from `~/.ssh/config` (list the
     `Host` entries as options) or `user@host` plus port.
   - **Remote project path** (absolute Linux path) and **local project path** (Windows;
     offer the current working directory if it is a project).
   - **Permissions** for what the probe says is missing: installing OpenSSH Server /
     Mutagen / Chrome here (winget, one UAC prompt), installing packages or Claude Code on
     the remote, `npm install -g chrome-devtools-mcp` on the remote.
   - If both project directories exist and are non-empty and not obviously the same
     project, which side is authoritative. Mutagen `two-way-resolved` merges them and
     Windows wins conflicts; if the remote should win, the user must copy it over first.

## 1. Config

```bash
pwsh -NoProfile -File "$SKILL/local/init-config.ps1" -RemoteHost <alias> -RemoteProjectPath <linux path> -LocalProjectPath <windows path>
```

Exit 0 complete, 2 still missing (prints `MISSING: …`), 1 invalid value. Only the fields
you pass change.

If the remote needs a port other than 22, add a `Host` alias to `%USERPROFILE%\.ssh\config`
first (`HostName`, `User`, `Port`, `IdentityFile`) and use the alias as `remoteHost`:
Mutagen and the tunnel both take `remoteHost` verbatim and cannot carry a port.

## 2. Windows → remote SSH

`remote-ssh` must be `[ OK ]`: Mutagen and the tunnel log in from this machine without a
password. If it fails with `Permission denied`:

1. If `%USERPROFILE%\.ssh\id_ed25519.pub` does not exist, create it:
   `ssh-keygen -t ed25519 -N "" -f "$USERPROFILE/.ssh/id_ed25519"` (say you are doing it).
2. Ask the user to run this **in their own terminal** (it prompts for the remote password;
   the agent's shell cannot answer prompts), then tell you when it is done:
   ```powershell
   type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <remoteHost> "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys"
   ```
3. Re-probe. A `Host key verification failed` means the user should `ssh <remoteHost>`
   once interactively to accept the host key.

## 3. Remote prerequisites

All over `ssh -o BatchMode=yes <remoteHost> "<command>"`. Only what the probe reports:

- `remote-tools`: tell the user which packages are missing and the command for the
  remote's package manager (`apt-get install -y git jq curl iproute2 nodejs npm` on
  Debian/Ubuntu; Node must be >= 20). Run it only with approval and only if the remote
  user is root or has passwordless sudo; otherwise the user runs it.
- `remote-claude`: with approval, `curl -fsSL https://claude.ai/install.sh | bash`. The
  user logs in later (phase 7); MCP registration in phase 6 does not need the login.
- `remote-skill`:
  - not installed: `git clone <origin URL of $SKILL> ~/.claude/skills/local-offload`.
    If the remote cannot reach the Git host, copy this checkout instead (no `.git`, so
    later updates repeat this):
    `git -C "$SKILL" archive --format=tar HEAD | ssh <remoteHost> "mkdir -p ~/.claude/skills/local-offload && tar -x -C ~/.claude/skills/local-offload"`
  - revision differs: `git -C ~/.claude/skills/local-offload pull --ff-only` on the side
    that is behind (here: `git -C "$SKILL" pull --ff-only`). Both sides must run the same
    revision: the remote scripts call this machine's `run-task.ps1`.

Then fetch the key the remote will use to log in here (creates one if it has none):

```bash
ssh -o BatchMode=yes <remoteHost> "~/.claude/skills/local-offload/remote/setup-ssh-alias.sh --print-pubkey" > "$TEMP/local-offload-remote.pub"
```

## 4. Windows host

One elevated run does the installs, the scheduled task, and authorizes the remote key in
the file sshd actually reads (`administrators_authorized_keys` for admin accounts):

```bash
pwsh -NoProfile -File "$SKILL/local/setup-host.ps1" -Install -AuthorizedKeyPath "$TEMP/local-offload-remote.pub" -FixAuthorizedKeysAcl -DesktopShortcut -Elevate
```

Tell the user a UAC prompt is coming. `-Elevate` re-launches the script elevated, waits,
and replays its output; exit 3 means UAC was declined (ask once more, then stop). Exit 1
lists what is still missing. Drop `-Install` when nothing is missing. `-DesktopShortcut`
puts a "local-offload bridge" shortcut to `local\start-bridge.cmd` on the desktop: the one
thing the user does after a reboot.

Then the skill itself on this machine (`skill` check): Claude Code here must load the same
checkout the scheduled task runs. If `$SKILL` is not that checkout, follow the probe's fix
(a junction, no admin needed).

## 5. Bridge

```bash
pwsh -NoProfile -File "$SKILL/local/start-bridge.ps1" -WithChrome
pwsh -NoProfile -File "$SKILL/local/run-task.ps1" -Task chrome-gpu
```

`start-bridge` creates or resumes the Mutagen session, starts the reverse tunnel and
wakes the GPU Chrome; it is safe to re-run. `chrome-gpu` must print `GPU : hardware`
(exit 0); exit 2 means SwiftShader: the user must be at an unlocked desktop session.
Tunnel errors are in `$SKILL/local/ssh-tunnel.err.log`; a `remote port forwarding failed`
there means something else already holds 2222/9222 on the remote (often a stale tunnel:
`ssh <remoteHost> "ss -ltnp | grep -E ':(2222|9222) '"`).

## 6. Remote config

Send the values the remote needs (no quoting through bash or cmd involved), then run the
remote scripts. Each is idempotent.

```bash
pwsh -NoProfile -File "$SKILL/local/handoff.ps1" -Format env | ssh -o BatchMode=yes <remoteHost> "umask 077; mkdir -p ~/.config/local-offload; tr -d '\r' > ~/.config/local-offload/remote.env"
ssh -o BatchMode=yes <remoteHost> "~/.claude/skills/local-offload/remote/setup-ssh-alias.sh --yes"
ssh -o BatchMode=yes <remoteHost> "~/.claude/skills/local-offload/remote/setup-mcp.sh"
ssh -o BatchMode=yes <remoteHost> "~/.claude/skills/local-offload/remote/verify-bridge.sh"
```

- `setup-ssh-alias.sh` says the key is not authorized: phase 4 did not add it; re-run it.
- `verify-bridge.sh` checks tunnel ports, `run-task.ps1` over `ssh win-local`, CDP, a
  Mutagen round trip both ways, and the hardware GPU. It stops at the first failure and
  says which. Fix that, re-run.

## 7. Verify and hand off

1. `probe.ps1 -Remote` must have no `[FAIL]`. Show the user the final table.
2. Print the handoff message and give it to the user verbatim:
   ```bash
   pwsh -NoProfile -File "$SKILL/local/handoff.ps1"
   ```
3. Tell the user, in at most three lines: on the remote, `cd <remote project>`, run
   `claude` (log in if it asks; first time only), and paste the message. The remote agent
   checks the browser MCP from inside its session, which only it can do.
4. Report: what was installed or changed on each machine, anything skipped, and the
   one thing to remember: after a reboot or logon, double-click **local-offload bridge**
   on the desktop. Everything else is maintained from the remote.
