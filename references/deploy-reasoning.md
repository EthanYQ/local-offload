# Finishing or repairing the bridge from the reasoning side

You are the agent on the **reasoning side** (the Linux host). Usually the **working
side** (the user's Windows workstation) has already done
most of the work (references/deploy-working.md, phases 1-6) and the user pasted its handoff
message. Your job: confirm everything from inside this session, including the browser MCP,
which only an agent session on this host can test.

`$SKILL` is `~/.claude/skills/local-offload`; `WORK=$SKILL/reasoning/work-task.sh`.
Never run builds, `vite`, `tsc` or a browser on this host while doing this.

## How to run this workflow

Same rules as on the working side: probe, plan, act, re-probe; announce each phase in one
line (`local-offload R2/4 · Configure: reasoning.env missing.`); ask for everything missing in
one question; never handle passwords; stop after the same failure twice and show the
probe output.

```bash
$SKILL/reasoning/probe.sh          # read-only, ~5 s; --json for machine-readable output
```

## R0. Orient

Run the probe and pick the path:

- **All `[ OK ]`** (a `protocol` warning aside): go to R3.
- **`env` fails and the user pasted a handoff message:** write the `KEY='value'` lines
  from it to `~/.config/local-offload/reasoning.env` exactly as given (`umask 077`), then R1.
- **`env` fails, or `listen-ssh` / `listen-cdp` fail, and there is no handoff:** the
  working side is not deployed. Nothing on this host can start the tunnel. Tell the user,
  in a few lines, to do this on their Windows workstation and come back with the message
  it prints:
  1. `git clone <origin URL of $SKILL> %USERPROFILE%\.claude\skills\local-offload`, then
     `pwsh -NoProfile -File %USERPROFILE%\.claude\skills\local-offload\working\run-task.ps1 -Task self-update`
     (moves the clone to the newest release)
  2. open Claude Code on Windows and say: *Use the local-offload skill to deploy the
     working side. Reasoning host: `<how Windows reaches this host>`, reasoning-side
     dev folder: `<path>`.* Fill in what you know (`id -un`, the parent of the project
     folder you are in) and ask the user for the address and port they use to SSH here.
  Then stop.
- **`protocol` warns or fails:** both sides must run the same protocol number (the `PROTOCOL`
  file); commits may differ. `$WORK self-update` if the working side is lower or does not
  know the check; `$SKILL/reasoning/self-update.sh --only reasoning` if this side is lower.

## R1. Configure

```bash
$SKILL/reasoning/setup-ssh-alias.sh --yes    # Host working-side block + key check; reads reasoning.env
$SKILL/reasoning/setup-claude.sh             # chrome-devtools-mcp (user scope, no browser download) and the hooks
```

- Key not authorized: the script prints the PowerShell line that authorizes this host on
  the working side. Pass it to the user (or the working-side agent) and wait; then re-run.
- `setup-claude.sh` installs `chrome-devtools-mcp` with `npm install -g` if it is missing.
  Ask first if the user has not approved it.
- `setup-claude.sh` also registers four hooks in `~/.claude/settings.json`: a Bash guard
  against heavy commands, a browser guard (starts Chrome, refuses `bringToFront`), a privacy
  guard for the proxy details (`guard-private`) and a session-start status line. Other hooks there are kept. Ask the user to restart Claude Code
  afterwards.
- Recommend shorter keepalive limits for this host's sshd, for example
  `ClientAliveInterval 30` and `ClientAliveCountMax 3` in a file under
  `/etc/ssh/sshd_config.d/`, then `sshd -t` and a reload of the ssh service. When the
  working side vanishes without closing TCP (sleep, network change), sshd keeps its tunnel
  listeners for `ClientAliveInterval` × `ClientAliveCountMax` seconds, and a restarted
  bridge cannot forward those ports until then. The working side clears such listeners
  itself before each start (`reasoning/clear-stale-listeners.sh`, run over its own ssh
  login); shorter limits also cover the time in between. Editing sshd needs root: ask the
  user first, and never do it in a session that would lose its only way in.

## R2. Verify the bridge

```bash
$SKILL/reasoning/verify-bridge.sh
```

Five checks, stops at the first failure: tunnel ports, `run-task.ps1` over
`ssh working-side`, CDP, a Mutagen round trip both ways, hardware GPU (`chrome-gpu`).
The recovery playbook ([recovery.md](recovery.md)) covers each failure. Step 4 needs a paired project: if
it says the folder is not paired, pair it first (R2b), then re-run.

## R2b. Pair the project

In the project folder the user works in: `$SKILL/reasoning/pair.sh --init`, then follow
"Projects: pair before you work" in SKILL.md (ask the user when a same-named folder already
exists on the working side; pair with `--clone` when there is none). Details:
[projects.md](projects.md).

## R3. Browser MCP smoke test

The `chrome-devtools` MCP tools exist in this session only if the server was registered
before the session started. If they are missing (no `mcp__chrome-devtools__*` tools), ask
the user to restart Claude Code (`/exit`, then `claude -c` to continue this conversation)
and stop here. That restart is the one step nobody can do for them.

With the tools available:

1. `list_pages`, then `new_page { url: "about:blank" }`, `list_pages` again for its `pageId`.
2. `evaluate_script` with the probe from references/webgl-verification.md, section 3.
   Expect `software: false` and the working side's GPU in `renderer`.
3. If the project has a dev server (and `npm install` ran on the working side): `navigate_page` to
   `http://127.0.0.1:<port>` (`$WORK projects`, last column; the hook starts the dev server) with `timeout: 60000`, `list_console_messages`, and
   `take_screenshot { filePath: "/tmp/local-offload-smoke.jpeg" }`; Read the file.
4. Close the pages you opened (`close_page`).

## R4. Report

First write what you learned about this host to `~/.config/local-offload/notes.md`
(create it from `$SKILL/examples/notes.md`; add to it if it exists), as
[user-files.md](user-files.md) describes. Facts about this machine never go into `$SKILL`.

Then report in a short table: each probe check, the `verify-bridge.sh` result, the GPU
renderer, the MCP result, and what you changed on this host. End with one line: the user
works here from now on; if the bridge drops (reboot, logoff), they run **local-offload
bridge** on the Windows desktop, and you handle the rest.
