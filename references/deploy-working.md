# Deploying the bridge from the working side

You are on the **working side** (the user's Windows workstation). Goal: take this machine and the **reasoning side** (the Linux host where the other agent will run) to a verified bridge, then give the user one message for the agent there. Run it as a workflow, not a conversation.

`$SKILL` is the directory this skill was loaded from. It must be the installed skill, `%USERPROFILE%\.claude\skills\local-offload`. If it is any other clone (a development checkout, a test copy), deploy nothing: tell the user to install the skill there first.

Run scripts as `pwsh -NoProfile -File "$SKILL/working/<script>.ps1" …`. Commands below are for Git Bash; in a PowerShell tool use `$env:TEMP` / `$env:USERPROFILE`. Details for people, if a step fails in a way this file does not cover: `$SKILL/docs/setup-working-side.md`.

## How to run it

- **Probe, act, re-probe.** Do only the steps whose checks fail; re-run the probe and show the lines that changed. Never report a phase done from an exit code alone.
- **Announce each phase** in one line (`local-offload 3/7 · Reasoning-side prerequisites: Claude Code missing.`), and its result in one line.
- **Ask once, in phase 0**, for every missing input and permission. Install nothing not approved there.
- **The user does three things you cannot:** click the UAC prompt, type the reasoning side's password once if there is no key, log in to Claude Code on the reasoning side. Never ask for or type a password; give the exact command and wait.
- **Everything is idempotent.** On failure, fix the cause and re-run the step. Never hand-edit managed `~/.ssh/config` blocks or `reasoning.env`; re-run the script that owns them.
- **Stop** when the same step fails twice with the same error: show the probe output and the error, ask the user.

## The probe

```bash
pwsh -NoProfile -File "$SKILL/working/probe.ps1" -Reasoning      # read-only, ~10 s; -Json for machine-readable
```

`[ OK ]`, `[FAIL]`, `[WARN]`, `[ -- ]` skipped, with a `fix:` hint under failures.

| Phase | Fixes the checks |
| --- | --- |
| 0 Orient | (reads all) |
| 1 Config | `config` |
| 2 Working → reasoning SSH | `reasoning-ssh` |
| 3 Reasoning-side prerequisites | `reasoning-tools`, `reasoning-claude`, `reasoning-skill`, `protocol` |
| 4 Working-side host | `pwsh`, `sshd`, `mutagen`, `chrome`, `schtask`, `skill`, the reasoning side's key |
| 5 Bridge | `tunnel`, `sync`, `cdp`, `reasoning-listen` |
| 6 Reasoning-side config | `reasoning-env`, `reasoning-to-working`, `reasoning-mcp` |
| 7 Verify and hand off | everything |

## 0. Orient

1. `pwsh: command not found`: ask, then `winget install --id Microsoft.PowerShell --source winget`; call `"C:\Program Files\PowerShell\7\pwsh.exe"` until a new terminal has it on PATH. A Store build (`WindowsApps\pwsh.exe`) does not work with sshd: install the MSI.
2. Run the probe. Show a short plan: the phases with failing checks.
3. Ask, in one question, for what is unknown:
   - **Reasoning host** as this machine reaches it: an alias from `~/.ssh/config` (offer the `Host` entries) or `user@host` plus port.
   - **Dev folders**: where projects live on the working side (offer the parent of the current directory if it holds projects) and on the reasoning side (absolute path). Projects are paired later, from the reasoning side.
   - Optionally a **first project** to pair now (both paths). If its working-side folder already holds files, do not pass it here: it is paired from the reasoning side after phase 6.
   - **Permissions** for what the probe says is missing: OpenSSH Server / Mutagen / Chrome here (winget, one UAC prompt), packages or Claude Code on the reasoning side, `npm install -g chrome-devtools-mcp` there (`setup-claude.sh`, phase 6). While `reasoning-ssh` fails the reasoning-side checks cannot run: ask for those permissions now anyway.

## 1. Config

```bash
pwsh -NoProfile -File "$SKILL/working/init-config.ps1" -ReasoningHost <alias> -WorkingDevRoot <windows dir> -ReasoningDevRoot <linux dir>
# optional first project (both folders hold the same files, or one is empty):
pwsh -NoProfile -File "$SKILL/working/init-config.ps1" -ReasoningProjectPath <linux path> -WorkingProjectPath <windows path>
```

Exit 0 complete, 2 still missing (`MISSING: …`), 1 invalid value. A port other than 22 needs a `Host` alias in `%USERPROFILE%\.ssh\config` (`HostName`, `User`, `Port`, `IdentityFile`); use the alias as `reasoningHost`.

## 2. Working → reasoning SSH

On `Permission denied`:

1. No `%USERPROFILE%\.ssh\id_ed25519.pub`: `ssh-keygen -t ed25519 -N "" -f "$USERPROFILE/.ssh/id_ed25519"` (say so).
2. Ask the user to run this in their own terminal (it prompts for the password) and tell you when done:
   ```powershell
   type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <reasoningHost> "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys"
   ```
3. Re-probe. `Host key verification failed`: the user runs `ssh <reasoningHost>` once to accept the key.

## 3. Reasoning-side prerequisites

Over `ssh -o BatchMode=yes <reasoningHost> "<command>"`, only what the probe reports:

- `reasoning-tools`: tell the user the missing packages and the command (`apt-get install -y git jq curl iproute2 nodejs npm`; Node >= 20). Run it only with approval and only as root or with passwordless sudo; else the user runs it.
- `reasoning-claude`: with approval, `curl -fsSL https://claude.ai/install.sh | bash`. The user logs in in phase 7.
- `reasoning-skill` not installed: `git clone <origin URL of $SKILL> ~/.claude/skills/local-offload && ~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning`. If the reasoning side cannot reach the Git host, copy this checkout: `git -C "$SKILL" archive --format=tar HEAD | ssh <reasoningHost> "mkdir -p ~/.claude/skills/local-offload && tar -x -C ~/.claude/skills/local-offload"`.
- `protocol` fails: update the side that is behind. There: `~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning`; here: `pwsh -NoProfile -File "$SKILL/working/run-task.ps1" -Task self-update`.

Then fetch the key the reasoning side will log in with:

```bash
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-ssh-alias.sh --print-pubkey" > "$TEMP/local-offload-reasoning.pub"
```

## 4. Working-side host

Tell the user a UAC prompt is coming, then:

```bash
pwsh -NoProfile -File "$SKILL/working/setup-host.ps1" -Install -AuthorizedKeyPath "$TEMP/local-offload-reasoning.pub" -FixAuthorizedKeysAcl -DesktopShortcut -Elevate
```

Exit 3: UAC declined (ask once more, then stop). Exit 1 lists what is missing. Drop `-Install` when nothing is missing. It creates the desktop shortcuts **local-offload bridge** and **local-offload bridge (stop)**.

`-Install` also makes sshd listen on `127.0.0.1` only, which ends SSH from the LAN: if the user needs that, add `-OpenFirewall`. If the probe warns `sshd-listen`, run `setup-host.ps1 -SshdLoopbackOnly -Elevate`, unless the user wants SSH from the LAN.

`skill` warns that a bridge runs from another folder: follow README "移动工作副本"; the user restarts the bridge from the desktop shortcut.

If the machine runs endpoint security beyond Windows Defender, give the user the allowlist in `$SKILL/docs/setup-working-side.md` (section 7) now, and record the product in the machine notes (phase 7).

## 5. Bridge

```bash
pwsh -NoProfile -File "$SKILL/working/start-bridge.ps1"
pwsh -NoProfile -File "$SKILL/working/run-task.ps1" -Task chrome-start
pwsh -NoProfile -File "$SKILL/working/run-task.ps1" -Task chrome-gpu
```

`start-bridge` starts the tunnel and the Mutagen daemon, no project sync, and verifies the tunnel from the reasoning side; safe to re-run. Exit 0: up; 3: up, with warnings or extension problems to fix; 1: not up, the cause is printed under the red bar. `chrome-gpu` must print `GPU : hardware` (exit 0); exit 2: the user must be at an unlocked desktop. Tunnel errors: `$SKILL/working/ssh-tunnel.err.log`. `remote port forwarding failed`, or a port reported busy: `ssh <reasoningHost> ~/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh <port>` shows what holds it (`KEPT=`).

## 6. Reasoning-side config

```bash
pwsh -NoProfile -File "$SKILL/working/handoff.ps1" -Format env | ssh -o BatchMode=yes <reasoningHost> "umask 077; mkdir -p ~/.config/local-offload; tr -d '\r' > ~/.config/local-offload/reasoning.env"
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-ssh-alias.sh --yes"
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-claude.sh"
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/verify-bridge.sh"
```

- `setup-ssh-alias.sh` says the key is not authorized: re-run phase 4.
- `verify-bridge.sh` stops at the first failing check; fix it and re-run. With no project paired yet it stops at step 4 (sync): that is fine.

## 7. Verify and hand off

1. `probe.ps1 -Reasoning` has no `[FAIL]`. Show the final table.
2. Give the user the output of `pwsh -NoProfile -File "$SKILL/working/handoff.ps1"` verbatim.
3. Tell the user, in at most three lines: on the reasoning side, `cd` into a project under the reasoning-side dev folder, run `claude` (log in the first time), and paste the message. That agent pairs the project and checks the browser MCP.
4. Write the machine notes, `%USERPROFILE%\.local-offload\notes.md` (from `$SKILL/examples/notes.md` if missing): where tools ended up, security software and what is allowlisted, problems worked around, the user's decisions. Never into `$SKILL`.
5. Report what was installed or changed on each machine, anything skipped, and the one thing to remember: after a reboot or logon, double-click **local-offload bridge** on the desktop.
