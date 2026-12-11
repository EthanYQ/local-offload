# Deploying the bridge from the working side

You are Claude Code on the **working side**: the user's Windows workstation. Goal: take
this machine and the **reasoning side** (the Linux host where the other Claude Code will
run) from whatever state they are in to a verified bridge, then hand the user one message
for Claude Code on the reasoning side. Run it as a workflow, not a conversation. Call the
two machines by these names when you talk to the user, never "local" and "remote".

`$SKILL` below is the directory this file's SKILL.md was loaded from. It must be the
installed skill, `%USERPROFILE%\.claude\skills\local-offload`: the bridge runs from
there. If it is any other clone (a development checkout, a test copy), deploy nothing from
it: tell the user to install the skill there first. Run every script as
`pwsh -NoProfile -File "$SKILL/working/<script>.ps1" …` (from Git Bash or PowerShell alike).
Read human-facing details in `$SKILL/docs/setup-working-side.md` only if a step fails in a way
this file does not cover.
Commands are written for Git Bash (Claude Code's default shell on Windows); in a
PowerShell tool use `$env:TEMP` / `$env:USERPROFILE` for `$TEMP` / `$USERPROFILE`.

## How to run this workflow

- **Probe, plan, act, re-probe.** Start every phase by reading the probe (below), do only
  the steps whose checks fail, then re-run the probe and show the user the lines that
  changed. Never report a phase as done from a script's exit code alone.
- **Announce each phase** in one line before starting it, e.g.
  `local-offload 3/7 · Reasoning-side prerequisites: Claude Code missing, skill not installed.`
  At the end of a phase, one line with the result.
- **Ask once, up front.** Gather every missing input and every permission in phase 0 in a
  single question. Later, ask only when a check shows something you could not foresee.
- **The user does three things you cannot:** click the UAC prompt, type their password
  for the reasoning side once if this machine has no key there, and log in to Claude Code
  on the reasoning side. Never ask for a password or try to type one; give the exact command and wait.
- **Everything is idempotent.** On failure, fix the cause and re-run the same step. Do not
  hand-edit `~/.ssh/config` managed blocks or `reasoning.env`; re-run the script that owns them.
- **Stop rule:** if the same step fails twice with the same error, stop, show the probe
  output and the error, and ask the user.
- Do not install anything the user did not approve in phase 0.

## The probe

```bash
pwsh -NoProfile -File "$SKILL/working/probe.ps1" -Reasoning
```

Read-only, ~10 s. One line per check (`[ OK ]`, `[FAIL]`, `[WARN]`, `[ -- ]` skipped) and
a `fix:` hint under failures; `-Json` for machine-readable output. Without `-Reasoning` it
skips the checks that go over SSH. Check ids used below are in `code`.

| Phase | Checks it fixes |
| --- | --- |
| 0 Orient | (reads all) |
| 1 Config | `config` |
| 2 Working → reasoning SSH | `reasoning-ssh` |
| 3 Reasoning-side prerequisites | `reasoning-tools`, `reasoning-claude`, `reasoning-skill` |
| 4 Working-side host | `pwsh`, `sshd`, `mutagen`, `chrome`, `schtask`, `skill`, and the reasoning side's key |
| 5 Bridge | `tunnel`, `sync`, `cdp`, `reasoning-listen` |
| 6 Reasoning-side config | `reasoning-env`, `reasoning-to-working`, `reasoning-mcp` |
| 7 Verify and hand off | everything |

## 0. Orient

1. If `pwsh` itself is missing (`pwsh: command not found`), PowerShell 7 must come first:
   ask, then `winget install --id Microsoft.PowerShell --source winget` and call it as
   `"C:\Program Files\PowerShell\7\pwsh.exe"` until a new terminal picks up PATH. A
   `WindowsApps\pwsh.exe` (Store) build cannot be used by sshd; install the MSI as well.
2. Run the probe. Show the user a short plan: the phases that have failing checks.
3. Ask, in one question, for what is still unknown:
   - **Reasoning host** as this machine reaches it: an alias from `~/.ssh/config` (list the
     `Host` entries as options) or `user@host` plus port.
   - **Dev folders**, one per side: where projects live on the **working side** (Windows;
     offer the parent of the current directory if it holds projects) and on the
     **reasoning side** (absolute Linux path, e.g. `~/projects` expanded).
     Projects are paired later, one at a time, by `reasoning/pair.sh` on the reasoning side:
     it pairs a project with its same-named folder under the working-side dev folder and
     fills that folder from the reasoning side (see `references/projects.md`).
   - Optionally a **first project** to pair now: its reasoning-side path and working-side
     path. Skip it when the user will start from the reasoning side.
   - **Permissions** for what the probe says is missing: installing OpenSSH Server /
     Mutagen / Chrome here (winget, one UAC prompt), installing packages or Claude Code on
     the reasoning side, `npm install -g chrome-devtools-mcp` on the reasoning side.
   - If a first project is given and its working-side folder already holds files, pair it
     from the reasoning side with `pair.sh --with '<working path>'` after phase 6 instead
     of passing it here: `pair.sh` moves the old files to a backup folder and fills the
     folder from the reasoning side.

## 1. Config

```bash
pwsh -NoProfile -File "$SKILL/working/init-config.ps1" -ReasoningHost <alias> -WorkingDevRoot <windows dir> -ReasoningDevRoot <linux dir>
# optional first project (only when its two folders hold the same files, or one is empty):
pwsh -NoProfile -File "$SKILL/working/init-config.ps1" -ReasoningProjectPath <linux path> -WorkingProjectPath <windows path>
```

Exit 0 complete, 2 still missing (prints `MISSING: …`), 1 invalid value. Only the fields
you pass change. A config from before the project list is rewritten as a list of one.

If the reasoning side needs a port other than 22, add a `Host` alias to `%USERPROFILE%\.ssh\config`
first (`HostName`, `User`, `Port`, `IdentityFile`) and use the alias as `reasoningHost`:
Mutagen and the tunnel both take `reasoningHost` verbatim and cannot carry a port.

## 2. Working → reasoning SSH

`reasoning-ssh` must be `[ OK ]`: Mutagen and the tunnel log in from this machine without a
password. If it fails with `Permission denied`:

1. If `%USERPROFILE%\.ssh\id_ed25519.pub` does not exist, create it:
   `ssh-keygen -t ed25519 -N "" -f "$USERPROFILE/.ssh/id_ed25519"` (say you are doing it).
2. Ask the user to run this **in their own terminal** (it prompts for the reasoning side's password;
   the agent's shell cannot answer prompts), then tell you when it is done:
   ```powershell
   type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <reasoningHost> "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys"
   ```
3. Re-probe. A `Host key verification failed` means the user should `ssh <reasoningHost>`
   once interactively to accept the host key.

## 3. Reasoning-side prerequisites

All over `ssh -o BatchMode=yes <reasoningHost> "<command>"`. Only what the probe reports:

- `reasoning-tools`: tell the user which packages are missing and the command for the
  reasoning side's package manager (`apt-get install -y git jq curl iproute2 nodejs npm` on
  Debian/Ubuntu; Node must be >= 20). Run it only with approval and only if the reasoning side
  user is root or has passwordless sudo; otherwise the user runs it.
- `reasoning-claude`: with approval, `curl -fsSL https://claude.ai/install.sh | bash`. The
  user logs in later (phase 7); MCP registration in phase 6 does not need the login.
- `reasoning-skill`:
  - not installed: `git clone <origin URL of $SKILL> ~/.claude/skills/local-offload && ~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning`
    (the clone is on `main`; `self-update.sh` moves it to the newest release).
    If the reasoning side cannot reach the Git host, copy this checkout instead (no `.git`, so
    later updates repeat this):
    `git -C "$SKILL" archive --format=tar HEAD | ssh <reasoningHost> "mkdir -p ~/.claude/skills/local-offload && tar -x -C ~/.claude/skills/local-offload"`
  - `protocol` fails: update the side that is behind. Reasoning side:
    `~/.claude/skills/local-offload/reasoning/self-update.sh --only reasoning`; here:
    `pwsh -NoProfile -File "$SKILL/working/run-task.ps1" -Task self-update`. Both sides must
    run the same protocol: the reasoning-side scripts call this machine's `run-task.ps1`.

Then fetch the key the reasoning side will use to log in here (creates one if it has none):

```bash
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-ssh-alias.sh --print-pubkey" > "$TEMP/local-offload-reasoning.pub"
```

## 4. Working-side host

One elevated run does the installs, the scheduled task, and authorizes the reasoning side's key in
the file sshd actually reads (`administrators_authorized_keys` for admin accounts):

```bash
pwsh -NoProfile -File "$SKILL/working/setup-host.ps1" -Install -AuthorizedKeyPath "$TEMP/local-offload-reasoning.pub" -FixAuthorizedKeysAcl -DesktopShortcut -Elevate
```

Tell the user a UAC prompt is coming. `-Elevate` re-launches the script elevated, waits,
and replays its output; exit 3 means UAC was declined (ask once more, then stop). Exit 1
lists what is still missing. Drop `-Install` when nothing is missing. `-DesktopShortcut`
puts a "local-offload bridge" shortcut to `working\start-bridge.cmd` on the desktop (the one
thing the user does after a reboot) and "local-offload bridge (stop)" for
`working\stop-bridge.cmd`.

Then the `skill` check: the bridge must run from the installed skill (see `$SKILL` above).
If it warns that an existing bridge runs from another folder, move it with README "Moving
the working-side checkout"; the user restarts the bridge from the desktop shortcut.

Security software: if the machine runs endpoint security beyond Windows Defender, give the
user the allowlist in `$SKILL/docs/setup-working-side.md` (section 7) now, before the
bridge starts, rather than after a task fails, and record the product in the machine notes
(phase 7).

## 5. Bridge

```bash
pwsh -NoProfile -File "$SKILL/working/start-bridge.ps1"
pwsh -NoProfile -File "$SKILL/working/run-task.ps1" -Task chrome-start
pwsh -NoProfile -File "$SKILL/working/run-task.ps1" -Task chrome-gpu
```

`start-bridge` is global and touches no project: it starts the Mutagen daemon and the
reverse tunnel; it is safe to re-run. Each project's Mutagen session is started by the
project init on the reasoning side (`pair.sh --init` in the project folder). Day to
day the reasoning side starts the debug Chrome on demand; here `chrome-start` starts it so
that `chrome-gpu` can check the GPU now. `chrome-gpu` must print `GPU : hardware`
(exit 0); exit 2 means SwiftShader: the user must be at an unlocked desktop session.
Tunnel errors are in `$SKILL/working/ssh-tunnel.err.log`; a `remote port forwarding failed`
there means something else still holds 2222/9222 on the reasoning side. Before each start,
`start-bridge` runs `reasoning/clear-stale-listeners.sh` on the reasoning side over the same
login, which ends stale sshd sessions of this workstation that hold those ports (an older
reasoning side without the script only gets a warning). When the port stays busy, the error
names it: `ssh <reasoningHost> ~/.claude/skills/local-offload/reasoning/clear-stale-listeners.sh <port>`
shows what holds it (`KEPT=`); see references/recovery.md.

## 6. Reasoning-side config

Send the values the reasoning side needs (no quoting through bash or cmd involved), then
run the reasoning-side scripts. Each is idempotent.

```bash
pwsh -NoProfile -File "$SKILL/working/handoff.ps1" -Format env | ssh -o BatchMode=yes <reasoningHost> "umask 077; mkdir -p ~/.config/local-offload; tr -d '\r' > ~/.config/local-offload/reasoning.env"
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-ssh-alias.sh --yes"
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-claude.sh"
ssh -o BatchMode=yes <reasoningHost> "~/.claude/skills/local-offload/reasoning/verify-bridge.sh"
```

- `setup-ssh-alias.sh` says the key is not authorized: phase 4 did not add it; re-run it.
- `verify-bridge.sh` checks tunnel ports, `run-task.ps1` over `ssh working-side`, CDP, a
  Mutagen round trip both ways (in the first project; with no project yet it stops at
  step 4, which is fine: pairing comes later), and the hardware GPU. It stops at the first
  failure and says which. Fix that, re-run.

## 7. Verify and hand off

1. `probe.ps1 -Reasoning` must have no `[FAIL]`. Show the user the final table.
2. Print the handoff message and give it to the user verbatim:
   ```bash
   pwsh -NoProfile -File "$SKILL/working/handoff.ps1"
   ```
3. Tell the user, in at most three lines: on the reasoning side, `cd` into a project under
   the reasoning-side dev folder (cloning it there first if needed), run `claude` (log in
   if it asks; first time only), and paste the message. That agent pairs the project. That agent
   checks the browser MCP from inside its session, which only it can do.
4. Write the machine notes, `%USERPROFILE%\.local-offload\notes.md` (create it from
   `$SKILL/examples/notes.md`; add to it if it exists): where the tools ended up, the
   security software and what is allowlisted, any problem you worked around and how, and
   decisions the user made. Facts about this machine go there, never into `$SKILL`.
5. Report: what was installed or changed on each machine, anything skipped, and the
   one thing to remember: after a reboot or logon, double-click **local-offload bridge**
   on the desktop. Everything else is maintained from the reasoning side.
