# Finishing or repairing the bridge from the reasoning side

Usually the working side has done most of the work ([deploy-working.md](deploy-working.md)) and the user pasted its handoff message. Your job: confirm everything from inside this session, including the browser MCP, which only a session on this host can test.

`$SKILL` is `~/.claude/skills/local-offload`; `WORK=$SKILL/reasoning/work-task.sh`. Never run builds or a browser here.

Probe, act, re-probe. Announce each phase in one line (`local-offload R2/4 · Configure: reasoning.env missing.`). Ask for everything missing in one question. Never handle passwords. Stop after the same failure twice and show the probe output.

```bash
$SKILL/reasoning/probe.sh          # read-only, ~5 s; --json for machine-readable output
```

## R0. Orient

- **All `[ OK ]`** (a `protocol` warning aside): go to R3.
- **`env` fails and the user pasted a handoff message:** write its `KEY='value'` lines to `~/.config/local-offload/reasoning.env` exactly as given (`umask 077`), then R1.
- **`env`, `listen-ssh` or `listen-cdp` fails and there is no handoff:** the working side is not deployed, and nothing here can start the tunnel. Tell the user, in a few lines, to do this on the Windows workstation and come back with the message it prints, then stop:
  1. `git clone <origin URL of $SKILL> %USERPROFILE%\.claude\skills\local-offload`, then `pwsh -NoProfile -File %USERPROFILE%\.claude\skills\local-offload\working\run-task.ps1 -Task self-update`
  2. open Claude Code on Windows and say: *Use the local-offload skill to deploy the working side. Reasoning host: `<how Windows reaches this host>`, reasoning-side dev folder: `<path>`.* Fill in what you know (`id -un`, the parent of the current project folder); ask the user for the address and port they use to SSH here.
- **`protocol` warns or fails:** working side lower or unknown: `$WORK self-update`; this side lower: `$SKILL/reasoning/self-update.sh --only reasoning`.

## R1. Configure

```bash
$SKILL/reasoning/setup-ssh-alias.sh --yes    # Host working-side block + key check; reads reasoning.env
sudo $SKILL/reasoning/setup-pasta.sh         # passt + AppArmor userns for pasta (needs root)
$SKILL/reasoning/setup-claude.sh             # chrome-devtools-mcp and the hooks
```

- `setup-pasta.sh` needs root (ask the user or run it with sudo). It installs `passt` and, on Ubuntu 24.04+ where unprivileged user namespaces are restricted by AppArmor, adds `/etc/apparmor.d/pasta` with `userns,`. Claude Code sessions then run in a pasta network namespace (`reasoning/pasta-netns.sh`): `ss -tn` and `/proc/net/tcp` inside a session show only that namespace, not the host's connections, while the bridge's `127.0.0.1` ports stay reachable. Verify with `$SKILL/reasoning/pasta-netns.sh -- ss -tn` (only the namespace table). Sessions started before the change must be restarted to enter pasta; `session-start.sh` warns while one is outside it.
- Key not authorized: the script prints a PowerShell line for the working side. Pass it to the user and wait; then re-run.
- `setup-claude.sh` may `npm install -g chrome-devtools-mcp`: ask first if the user has not approved it. Afterwards ask the user to restart Claude Code.
- Recommend shorter sshd keepalive limits on this host (`ClientAliveInterval 30`, `ClientAliveCountMax 3` in `/etc/ssh/sshd_config.d/`, `sshd -t`, reload): a vanished working side then frees the tunnel ports sooner. Needs root: ask first, and never in a session that would lose its only way in.

## R2. Verify the bridge

```bash
$SKILL/reasoning/verify-bridge.sh
```

Five checks (tunnel ports, `run-task.ps1`, CDP, sync round trip, hardware GPU); it stops at the first failure. Fix with [recovery.md](recovery.md). If step 4 says the folder is not paired, do R2b, then re-run.

## R2b. Pair the project

In the project folder: `$SKILL/reasoning/pair.sh --init`, then follow the table in SKILL.md ("Projects") and [projects.md](projects.md).

## R3. Browser MCP smoke test

If this session has no `mcp__chrome-devtools__*` tools, ask the user to restart Claude Code (`/exit`, then `claude -c`) and stop. Otherwise:

1. `list_pages`, `new_page { url: "about:blank" }`, `list_pages` for its `pageId`.
2. `evaluate_script` with the probe in [webgl-verification.md](webgl-verification.md), section 3. Expect `software: false` and the working side's GPU.
3. If the project has a dev server and `npm install` ran on the working side: `navigate_page` to `http://127.0.0.1:<port>` (`$WORK projects`, last column) with `timeout: 60000`, `list_console_messages`, `take_screenshot { filePath: "/tmp/local-offload-smoke.jpeg" }`; Read the file.
4. `close_page` for the pages you opened.

## R4. Report

1. Write what you learned about this host to `~/.config/local-offload/notes.md` (from `$SKILL/examples/notes.md` if missing), as [user-files.md](user-files.md) says. Never into `$SKILL`.
2. Report in a short table: each probe check, `verify-bridge.sh`, the GPU renderer, the MCP result, what you changed on this host.
3. End with one line: the user works here from now on; if the bridge drops (reboot, logoff), they double-click **local-offload bridge** on the Windows desktop and you handle the rest.
