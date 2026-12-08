# Finishing or repairing the bridge from the remote side

You are Claude Code on the remote Linux host. Usually the Windows side has already done
most of the work (references/deploy-local.md, phases 1-6) and the user pasted its handoff
message. Your job: confirm everything from inside this session, including the browser MCP,
which only a Claude Code session on this host can test.

`$SKILL` is `~/.claude/skills/local-offload`; `WIN=$SKILL/remote/win-task.sh`.
Never run builds, `vite`, `tsc` or a browser on this host while doing this.

## How to run this workflow

Same rules as the Windows side: probe, plan, act, re-probe; announce each phase in one
line (`local-offload R2/4 · Configure: remote.env missing.`); ask for everything missing in
one question; never handle passwords; stop after the same failure twice and show the
probe output.

```bash
$SKILL/remote/probe.sh          # read-only, ~5 s; --json for machine-readable output
```

## R0. Orient

Run the probe and pick the path:

- **All `[ OK ]`** (a `versions` warning aside): go to R3.
- **`env` fails and the user pasted a handoff message:** write the `KEY='value'` lines
  from it to `~/.config/local-offload/remote.env` exactly as given (`umask 077`), then R1.
- **`env` fails, or `listen-ssh` / `listen-cdp` fail, and there is no handoff:** the
  Windows side is not deployed. Nothing on this host can start the tunnel. Tell the user,
  in a few lines, to do this on Windows and come back with the message it prints:
  1. `git clone <origin URL of $SKILL> %USERPROFILE%\.claude\skills\local-offload`
  2. open Claude Code on Windows and say: *Use the local-offload skill to deploy the
     Windows side. Remote host: `<how Windows reaches this host>`, remote project:
     `<path>`.* Fill in what you know (`id -un`, the project path you are in) and ask the
     user for the address and port they use to SSH here.
  Then stop.
- **`versions` warns:** both sides must run the same revision. `git -C $SKILL pull --ff-only`
  if this side is behind; if Windows is behind, ask the user to `git pull` there.

## R1. Configure

```bash
$SKILL/remote/setup-ssh-alias.sh --yes    # Host win-local block + key check; reads remote.env
$SKILL/remote/setup-mcp.sh                # chrome-devtools-mcp, user scope, no browser download
```

- Key not authorized: the script prints the PowerShell line that authorizes this host on
  Windows. Pass it to the user (or the Windows agent) and wait; then re-run.
- `setup-mcp.sh` installs `chrome-devtools-mcp` with `npm install -g` if it is missing.
  Ask first if the user has not approved it.

## R2. Verify the bridge

```bash
$SKILL/remote/verify-bridge.sh
```

Five checks, stops at the first failure: tunnel ports, `run-task.ps1` over
`ssh win-local`, CDP, a Mutagen round trip both ways, hardware GPU (`chrome-gpu`).
The recovery playbook in SKILL.md covers each failure.

## R3. Browser MCP smoke test

The `chrome-devtools` MCP tools exist in this session only if the server was registered
before the session started. If they are missing (no `mcp__chrome-devtools__*` tools), ask
the user to restart Claude Code (`/exit`, then `claude -c` to continue this conversation)
and stop here. That restart is the one step nobody can do for them.

With the tools available:

1. `list_pages`, then `new_page { url: "about:blank" }`, `list_pages` again for its `pageId`.
2. `evaluate_script` with the probe from references/webgl-verification.md, section 3.
   Expect `software: false` and the Windows GPU in `renderer`.
3. If the project has a dev server: `$WIN dev-start`, then `navigate_page` to
   `http://127.0.0.1:5173` with `timeout: 60000`, `list_console_messages`, and
   `take_screenshot { filePath: "/tmp/local-offload-smoke.jpeg" }`; Read the file.
4. Close the pages you opened (`close_page`).

## R4. Report

A short table: each probe check, `verify-bridge.sh` result, GPU renderer, MCP result, and
what you changed on this host. Then one line: from now on the user just works here; if
the bridge drops (reboot, logoff), they double-click **local-offload bridge** on the
Windows desktop, and you handle the rest.
