# Changelog

Notable changes, newest first. Each entry lists what changed and the steps an existing
install needs. The **working side** is the user's workstation (Windows); the **reasoning
side** is the host where the agent runs (Linux).

Entries from v1.0.0 on are headed by the release tag: `## vX.Y.Z — <date>`. A protocol change
(`PROTOCOL`) raises the minor version while at 1.x and is named in its entry.

## Unreleased

### Changed

- The skill also applies when a request assumes the user's own computer without naming Windows or the bridge: a Windows path, a desktop app, Downloads, a system setting.

## v1.15.0 — 2027-01-01

### Added

- `syncProjects` in an extension's `extension.json`: the paired projects the extension needs in sync. Their paused syncs are resumed when the bridge starts, restarts or reconnects, and by `ext-start` and `ext-reload`. Only resumes, never creates; a failure is a warning. `schema` stays 1.
- `probe.ps1` warns when a project an extension needs is paused, has no sync or is not paired.

### Changed

- `start-bridge` shows the green `OK` only after the reasoning side has reached the working side's sshd through the tunnel. Otherwise the bar is red, the exit code is 1, and the cause is named: the reasoning side cannot be reached, a port is not forwarded, or the local sshd does not answer.
- After a start without a network, the bridge connects by itself once the network is back (with `tunnelReconnect` on, the default). The red result says so.
- A tunnel that already runs is verified too, and replaced once when it does not work.
- The start summary lists the extensions in one line with their state, in place of the lines for the extension tunnel and the sync. When only an extension has a problem, the bar is yellow with "桥接已就绪，扩展有问题" (exit code 3). An invalid `extension.json` now counts as such a problem.
- `ext-reload`, `ext-start` and the bridge start check from the reasoning side that every extension port accepts connections; `ext-reload` and `ext-start` exit 1 when one does not.
- A reasoning side that does not answer the proxy check is a warning.
- `start-bridge -SkipTunnel` shows a yellow bar instead of the green one.
- The project field `syncOnStart` is no longer used. `start-bridge` and `probe.ps1` warn while it is still in the configuration.

### Fixed

- Starting the bridge without a network no longer reports that it is ready.
- A double click, the automatic reconnect and a bridge restart no longer start tunnels at the same time: they wait for each other.
- The extension tunnel no longer waits without limit for a connection, and is started again when the connection was lost while it started.

### Upgrade

- If a project in `working/config.local.json` has `syncOnStart`: add the project's name to `syncProjects` in the `extension.json` of the extension that needs it, delete `syncOnStart`, then restart the bridge or run `ext-reload`. See `docs/extending.md`.

## v1.14.0 — 2026-12-31

### Added

- The Claude Code plugin `local-offload-worktrees` (`reasoning/claude-plugin`), installed by `setup-claude.sh` and removed by `setup-claude.sh --remove`. It is loaded in place from the installed skill; a plugin the user disabled stays disabled. `probe.sh` has a new check, `worktree-plugin`.

### Fixed

- `ExitWorktree` removes a clean worktree at once. Before, it refused every worktree with "Could not verify worktree state" until it was called again with `discard_changes: true`. A worktree with uncommitted files, or with commits that are on no other branch, is still refused, and the message now says what it holds. After a session is resumed, Claude Code keeps its worktree: leave it with `keep`, then run `git worktree remove`.
- Removing a worktree from a session inside it also deletes its merged `worktree-<name>` branch. Before, the branch stayed and the message wrongly said that it had unmerged commits. When a branch stays, the message now shows git's own reason.

### Upgrade

- Restart Claude Code after the update (`CLAUDE_RESTART=needed`).

## v1.13.2 — 2026-12-30

### Fixed

- When `schtasks.exe` does not run properly on the working side, for example because security software ends it, `chrome-start`, `bridge-restart` and the bridge start say so. Before, they reported a missing scheduled task or a user who is not logged in.

## v1.13.1 — 2026-12-29

### Changed

- The `guard-bash` hook refuses only the aliases of `Remove-Item` (`rd`, `rm`, `del`, `ri`, `erase`, `rmdir`) in PowerShell for the working side. `Remove-Item` in full, `[IO.File]::Delete`, `.Delete()` and `cmd /c del` now pass, and `LOCAL_OFFLOAD_ALLOW_DELETE` is no longer needed or read. The refusal says that it guards against deleting by accident and that `Remove-Item` in full is allowed.

## v1.13.0 — 2026-12-29

### Added

- `syncOnStart` for a project in the working side's `config.local.json`: starting or restarting the bridge resumes that project's paused sync. For projects that write files on the working side while no agent works on them. Off by default; it creates no sync, and stopping the bridge still pauses every sync.
- With `syncOnStart` on, `probe.ps1` reports a paused or missing sync of that project as a warning, and the start summary names the project.

### Upgrade

- Optional: add `"syncOnStart": true` to a project's entry in `working/config.local.json`.

## v1.12.6 — 2026-12-28

### Fixed

- Stopping the bridge, a service or the debug Chrome on the working side no longer ends an unrelated process whose earlier parent had the same PID (Windows reuses PIDs).

## v1.12.5 — 2026-12-28

### Fixed

- Sessions in the network namespace keep the user's own uid. Before, they ran as uid 0, so `ssh` read `/root/.ssh`: `$WORK` and git over SSH did not work, and Claude Code refused options it does not allow root.
- `SSH_CLIENT` and `SSH_CONNECTION`, which hold the address of the user's machine, are no longer in a session's environment.
- `self-update.sh` again sees calls that other sessions are running, and waits for them.
- A new agent terminal again notices that a conversation is open elsewhere, and the window title again shows `◐` while Claude Code works.
- Sessions no longer share one restart request file, one Claude Code session record or one SSH master connection.
- The `claude` wrapper runs what the user's `claude` alias ran, also in the namespace.
- `LOCAL_OFFLOAD_NO_PASTA=1` also works for a session opened while other agent terminals are open; the session-start warning is left out then.
- The rescue tunnel closes as soon as a bridge restart started from a session is done.
- `setup-pasta.sh` loads the AppArmor profile again when an earlier run could not, and keeps a copy of a profile it replaces.
- `guard-bash` finds a direct `ssh` to the working side after `if`, `until`, `while`, `!` and the like, and no longer refuses port 2222 on other hosts or a host name in a remote command.
- `setup-host.ps1` puts the old `sshd_config` back when sshd does not come up on `127.0.0.1`.

### Changed

- `setup-host.ps1` changes sshd's listen address only with `-Install` or the new `-SshdLoopbackOnly`, and never with `-OpenFirewall`. Without them it only reports.
- `guard-bash` allows `ssh` to a Tailscale address when the command starts with `LOCAL_OFFLOAD_ALLOW_DIRECT_SSH=1` (only after the user agreed).
- `probe.ps1` reports whether sshd listens only on `127.0.0.1` (`sshd-listen`).

### Upgrade

- From v1.12.0–v1.12.4, run `~/.claude/skills/local-offload/reasoning/self-update.sh` in a plain SSH shell on the reasoning side: a Claude Code session in the old namespace cannot reach the working side.
- Open a new shell or agent terminal and start Claude Code there: running sessions keep the old namespace.

## v1.12.4 — 2026-12-28

### Fixed

- Exiting Claude Code started from an interactive SSH shell returns to that shell again.

## v1.12.3 — 2026-12-28

### Changed

- Agent-facing docs trimmed: `SKILL.md` no longer explains pasta namespace internals or hook warnings; the installation steps in `references/` keep only the actions the installing agent takes.

## v1.12.2 — 2026-12-28

### Fixed

- `reasoning/pasta-netns.sh` starts its inner phase through `bash` with an absolute path: sessions work when the script is on a mount that cannot be executed directly (GitHub Actions workspace) or was called by a relative path, so CI's `test-bash` is green again.

## v1.12.1 — 2026-12-28

### Fixed

- shellcheck passes again: annotated the intentional single-quoted inner scripts (`SC2016`) in `reasoning/pasta-netns.sh` and `reasoning/shell/claude-relaunch.bash`.
- `tests/reasoning/session-start.bats` expects the pasta warning when a session is outside the namespace, and covers the inside-namespace case.

## v1.12.0 — 2026-12-28

### Added

- Claude Code sessions run in a pasta network namespace (`reasoning/pasta-netns.sh`): `ss -tn` and `/proc/net/tcp` inside a session show only its own traffic, while outbound connections use the host network and the bridge's `127.0.0.1` ports stay reachable. `agent-session.sh` and the `claude` shell wrapper (`reasoning/shell/claude-relaunch.bash`) enter it automatically; `LOCAL_OFFLOAD_NO_PASTA=1` opts out. `reasoning/setup-pasta.sh` installs `passt` and, on Ubuntu 24.04+, the AppArmor profile pasta needs.
- `guard-bash` refuses direct `ssh`/`scp`/`sftp` (and `ssh-copy-id`/`ssh-keyscan`) to the working side (its `WORK_ALIAS`, the bridge port 2222, or a Tailscale address), including inside `bash -c` and `eval`. Every access to the working side goes through `$WORK`.

### Changed

- `working/setup-host.ps1` restricts sshd to `ListenAddress 127.0.0.1`: the bridge forwards to loopback through the tunnel, so port 22 is no longer reachable on other interfaces.
- `SKILL.md`, `session-start.sh` and `setup-claude.sh` describe and check the network namespace.

### Upgrade

- On the reasoning side run `sudo reasoning/setup-pasta.sh` once to enable the network namespace; without it sessions run in the host network namespace and `session-start.sh` warns.
- On the working side run `working\setup-host.ps1` (elevated) to set `ListenAddress 127.0.0.1`.

## v1.11.0 — 2026-12-28

### Added

- The `guard-bash` hook reads the PowerShell that `$WORK --cmd` sends to the working side and refuses two mistakes before anything runs: a function or filter named like a built-in alias (`function rd` never runs, `rd $file` deletes the file), and a deletion (`Remove-Item` and its aliases, `[IO.File]::Delete`, `.Delete()`, `cmd /c del`) in a command that does not start with `LOCAL_OFFLOAD_ALLOW_DELETE=1`. What it cannot see: `references/quoting-and-tasks.md`.

### Fixed

- `setup-host.ps1 -Install` no longer leaves the system `ssh-agent` service enabled after it installs OpenSSH: the service goes back to its state before the install, or is disabled if it was not there. While it runs, SourceTree fails to start with `'ssh-agent' failed … Access is denied`.

### Changed

- While the bridge is down, the agent must not reach the other host another way without the user's consent: it waits for the bridge to reconnect or asks the user to start it. The rule is in `SKILL.md`; the session-start line repeats it.
- `setup-host.ps1 -StopSshAgentService` disables the service instead of setting it to manual start, so that other programs cannot start it again.

### Upgrade

- If SourceTree shows this error, run `setup-host.ps1 -StopSshAgentService` once on the working side, in an administrator PowerShell. The bridge does not use the service.

## v1.10.3 — 2026-12-24

### Fixed

- Opening an agent terminal no longer shows a line `'exec …/agent-titles.sh …' terminated by signal 15` over the agent.

## v1.10.2 — 2026-12-24

### Fixed

- The window title of an agent terminal shows `✳` only while Claude Code is idle or waits for the user, and `◐` while it works. In tmux it showed `✳` all the time.

## v1.10.1 — 2026-12-23

### Changed

- A new agent terminal no longer opens a conversation that is already open elsewhere: it starts a new conversation and says where the other one is. Otherwise it continues the folder's most recent conversation, as before.
- The window title of an agent terminal starts with `tmux ·`.

## v1.10.0 — 2026-12-23

### Added

- Agent terminal: the desktop shortcut **local-offload agent** (`working\agent-terminal.cmd`) opens a terminal on the reasoning side whose agent runs in tmux (`reasoning/agent-session.sh`). The agent keeps working when the connection drops, and the terminal reconnects to the same session. Closing the window leaves the agent running; the next window returns to it.
- The bridge reconnects by itself: the watchdog starts the main tunnel and the extension tunnel again after a lost connection. `stop-bridge` and the idle close are not undone. `tunnelReconnect: false` in `config.local.json` turns it off.
- `reasoning/bridge-users.sh` tells whether another session is using the bridge.

### Changed

- `self-update.sh` updates nothing while another session is using the bridge (`REASONING=busy`, exit 3); `--force` updates anyway. `tools/release.sh` then publishes the release and leaves both installs alone (`UPDATE=deferred`, exit 3).
- The watchdog runs whenever `tunnelReconnect` is on (the default), also with `tunnelIdleHours` 0. Time the working side slept or the tunnel was down no longer counts as idle.
- `tools/test-working.sh` runs four test files at a time.
- Short forms **W side** (working side) and **R side** (reasoning side) are in the skill description and `SKILL.md`, so the agent understands them.
- The WorktreeRemove hook also deletes the worktree's branch `worktree-<name>` with `git branch -d`: a merged branch goes, a branch with unmerged commits stays and the hook says so.

### Upgrade

- The agent terminal needs tmux on the reasoning side (Debian/Ubuntu: `apt install tmux`).
- After the update, create the new desktop shortcut: `$WORK host-repair`.
- Sessions already open in a plain SSH terminal are not moved into tmux: open the new shortcut for the next one.

## v1.9.2 — 2026-12-21

### Changed

- references/projects.md: removing a worktree the WorktreeCreate hook made through `ExitWorktree` needs `discard_changes: true`; check it for changes first.

## v1.9.1 — 2026-12-21

### Fixed

- The `guard-bash` hook follows a `cd` whose folder is a glob (`cd ~/dev/app* && git worktree add …`) before judging where a worktree goes.

## v1.9.0 — 2026-12-21

### Changed

- Worktrees live next to the repository, `<parent>/<repo>-<name>`, never inside it. Claude Code's `EnterWorktree`, `claude --worktree` and isolated subagents create them there (new WorktreeCreate hook; branch `worktree-<name>`, from `origin/HEAD` when there is one), not in `.claude/worktrees/`. The WorktreeRemove hook runs `git worktree remove` (a worktree with changes stays) and then `pair.sh --prune`.
- The `guard-bash` hook refuses `git worktree add` and `git worktree move` into a repository, even with `LOCAL_OFFLOAD_ALLOW_HEAVY=1`.
- `pair.sh` refuses (exit 2) to pair a worktree inside its repository and prints the `git worktree move` command; `--unpair` still works there. The SessionStart line says the same.

### Upgrade

- Update the reasoning side (`self-update.sh` runs `setup-claude.sh`, which registers the two new hooks), then restart Claude Code.

## v1.8.0 — 2026-12-21

Protocol 8.

### Added

- Every workspace is a project of its own: the main checkout and each git worktree have their own working-side folder, sync, services and ports. In a linked worktree whose main checkout is paired, `pair.sh --init`, or the first `work-task.sh` project task, pairs it without asking: name `<base>-<folder>`, folder `<mirror root>\<name>`, `node_modules` and `dist` copied from the base project's folder, the base's tasks and services inherited.
- Every service gets a port of its own, not only `dev`. A port that an earlier project already uses moves to a free one, saved in the project's `ports`. Literal `127.0.0.1:<port>` and `localhost:<port>` addresses in commands follow the moved ports; a worktree's commands point at its own services.
- Placeholders `{{port:<service>}}` and `{{project}}` in task and service commands, for example `%TEMP%\{{project}}-public` as a build output folder per workspace.
- Worktrees nested in a project outside `.claude/` are left out of that project's sync (`syncIgnores`, kept up to date by `pair.sh --init`).
- `pair.sh --unpair [--delete-mirror]` ends a pairing; `pair.sh --prune` unpairs the worktree workspaces whose folder is gone and deletes their working-side folders (only inside the mirror root). `pair.sh --init` names such workspaces.
- `project-remove -DeleteMirror`; `projects` lists every service's port and the base project.

### Changed

- `svc-start` never stops another project's service on its port: it exits 1 with `PORT_BUSY=`.
- `svc-list` lists the caller's project only; `-All` lists every project's.
- Projects that shared a service port (for example several on the default dev port 5173) now get ports of their own on the next call.
- The SessionStart line names the deepest paired project and says when the folder is an unpaired worktree.

### Upgrade

- Update both sides (protocol 8). An older working side makes `pair.sh` stop at the new parameters.
- Optional: write build output folders in config tasks with `{{project}}`, and addresses between services with `{{port:<service>}}`.

## v1.7.3 — 2026-12-20

### Changed

- Shorter proxy states in `start-bridge` and both probes: `直连`, `已配置，可连通`, `已配置，无法连通`, `配置无效` (probes: `set`). The remarks that the details are not shown are gone.
- `start-bridge` prints each fact once. Progress lines appear only for actions taken and problems; the summary under the `OK` bar lists the reasoning host, tunnel ports, extension tunnel, idle watchdog, Mutagen and both proxies, without process IDs. The `handoff.ps1` hint appears only after a first-run setup.

## v1.7.2 — 2026-12-20

### Fixed

- The working side's scripts show colors again in a console window: `start-bridge` now shows its green `OK` bar (yellow and red ones too). Output captured over ssh (`$WORK`) or written to logs stays plain text.
- The `guard-private` hook no longer refuses a multi-line command because one line names git or npm and a later line contains `config` and `proxy` (a script or heredoc, for example). Each rule looks within one line; `git config … proxy`, `npm config get … proxy` and `printenv | grep proxy` stay refused.

## v1.7.1 — 2026-12-20

### Added

- `start-bridge` shows the network proxy of both sides: direct, set and reachable, set but unreachable, or invalid (a 3-second TCP check of the proxy's port; no details shown). An unreachable or invalid proxy is a warning: calls through it fail and never fall back to a direct connection.
- `reasoning/proxy.sh check` prints `PROXY=direct`, `reachable`, `unreachable` or `invalid`.

### Changed

- `start-bridge` ends with a colored bar and a summary of the tunnel, Mutagen and both proxies: green `OK` when the bridge is up, yellow with warnings, red when it failed. The reasoning-side port check prints one line instead of raw `ss` output.
- `start-bridge.cmd` keeps the window open 10 seconds after a successful start (any key closes it).

### Upgrade

- Update both sides. With an older reasoning side, `start-bridge` shows its proxy as unknown.

## v1.7.0 — 2026-12-18

Protocol 7.

### Changed

- Every working-side folder that local-offload creates or pairs now lives in one mirror root, named after the project: `<mirror root>\<name>`. The user's own repositories stay apart. The mirror root is `mirrorRoot` in the working side's `config.local.json`, by default `<workingDevRoot>\local-offload-mirror`.
- `pair.sh --copy` pairs with `<mirror root>\<name>` instead of `<name>-mirror` next to the checkout. It still copies `node_modules` and `dist` from `<workingDevRoot>\<name>`, which stays as it is.
- `pair.sh --clone` pairs with `<mirror root>\<name>` instead of `<workingDevRoot>\<name>`.
- `pair.sh --with '<path>'` accepts only a folder in the mirror root (exit 2 otherwise), so the user's own checkout is never paired or moved aside.

### Added

- `pair.sh --relocate` moves a paired project's working-side folder into the mirror root and restarts its sync. The working side stops the project's services, ends its sync session, renames the folder in one step (same volume only) and updates `workingPath`. Nothing is deleted.
- `pair.sh --status`, `--init` and `probe.sh` (`working-mirror`), and the working side's `probe.ps1` (`mirror-root`), warn about projects outside the mirror root.
- `projects` prints `MIRROR_ROOT=`; `project-lookup` prints `MIRROR_ROOT=`, `MIRROR=` and `PAIRED_OUTSIDE=`; new task `project-relocate`.

### Upgrade

- Update both sides (protocol 7). An older working side makes `pair.sh` stop with a request to run `self-update`.
- Optional: set `mirrorRoot` in the working side's `working/config.local.json` to keep the mirrors somewhere other than `<workingDevRoot>\local-offload-mirror`.
- In each paired project's folder on the reasoning side, run `pair.sh --relocate` once. Close editors and dev servers that use the old folder first.

## v1.6.1 — 2026-12-17

### Changed

- The agent docs are shorter: `SKILL.md` keeps only what the agent needs every time, and each file under `references/` keeps only the steps the agent carries out. The full `run-task.ps1` contract (tasks, parameters, output, exit codes) moved to `docs/tasks.md`, how pairing works to `docs/projects.md`, both now in Chinese; `references/updating.md` holds the update steps. No script changed.

## v1.6.0 — 2026-12-17

### Added

- `reasoning/deliver.sh <file>...` copies files made on the reasoning side (images, SVGs, videos) to a delivery folder on the working side and prints `DELIVERED=<path>` per file. The folder is `WORK_DELIVER_DIR` in `reasoning.env`, by default `%USERPROFILE%\Downloads`; it is created when missing, and a file of the same name is kept (the copy gets a ` (1)` suffix). The agent delivers a static file the user should look at right after making it.

### Upgrade

- Optional: set `WORK_DELIVER_DIR=<Windows path>` in `~/.config/local-offload/reasoning.env` to deliver somewhere other than Downloads.

## v1.5.0 — 2026-12-17

Protocol 6.

### Added

- Services: any number of long-running programs run on the working side at once, across projects and within one (a web dev server, an API, a watcher). Define them in `config.local.json` under `services`, at the top level or per project: `"name": "command"` or `{ "command", "port", "cwd", "waitSec" }`; `{{port}}` expands to the service's port. Every project keeps a `dev` service: the `dev-start` task's command (or `npm run dev`) on its `devServerPort`.
- Tasks `svc-start`, `svc-stop`, `svc-logs` (`-Service <name>`, default `dev`; `svc-stop -All`) and `svc-list` (every project's services, running or stopped, and port conflicts). `svc-start -Port <n>` starts the service configured for that port.
- `maxServices` (top level): how many services may run at once. Unset or `0`: no limit. At the limit `svc-start` prints `SERVICES_FULL=` and exits 3.
- On demand: when the browser MCP opens `http://127.0.0.1:<port>` or `http://localhost:<port>` (`new_page`, `navigate_page`), the `guard-chrome` hook starts the service on that port.
- Pairing gives a new project its own `devServerPort` (the first free one from the top-level port up), so its dev server runs next to the others.

### Changed

- `dev-start`, `dev-stop` and `dev-logs` act on the `dev` service. Starting a service stops another service on the same port only; projects that share a port (all projects paired before this release use the top-level `devServerPort`) still replace each other's dev server until one gets its own `devServerPort`.
- Service logs are `working/logs/<project>/<service>.log` (was `working/vite.log`); state is `working/.state/services/`.
- `project-remove` stops the project's services; `project-prepare` stops every service running in the folder it moves aside.

### Upgrade

- Protocol 6: update both sides (`reasoning/self-update.sh`). An older working side answers `svc-*` with "unknown task"; the on-demand start then does nothing.
- The running dev server is taken over as the `dev` service of its project on the first `svc-*` or `dev-*` call; nothing needs restarting. `working/vite.log` stays until deleted.
- To run the dev servers of projects paired earlier side by side, give each its own `devServerPort` in `config.local.json`.

## v1.4.0 — 2026-12-15

### Added

- MIT license.
- Network proxy, set per side; the default stays a direct connection. On the working side, `working\proxy.ps1 set` routes every connection through it: tasks, `--cmd`, `self-update`, downloads, and the tunnel, Mutagen and every ssh call to the reasoning side (a `ProxyCommand` block in `~/.ssh/config` using Git for Windows' `connect.exe`). On the reasoning side, `reasoning/proxy.sh set` covers its own `git fetch` and `npm install -g`. URLs: `http`, `socks5`, `socks5h`. Both probes show only `direct`, `set` or `invalid`.
- The proxy details are private: a new `guard-private` hook refuses reading `proxy.url`, printing proxy variables and reading git or npm proxy settings unless the user allowed it.
- For maintainers: `tools/release.sh` skips the Pester run on the working side when `tools/test-working.sh` passed on the same working-side code in the last 7 days; `--retest` runs it anyway.

### Changed

- Install instructions clone over HTTPS, so no GitHub SSH key is needed.

### Upgrade

- Reasoning side: `self-update.sh` re-runs `setup-claude.sh`, which registers the `guard-private` hook; restart Claude Code when it prints `CLAUDE_RESTART=needed`.
- Nothing changes until a proxy is set. After `working\proxy.ps1 set` or `clear`, restart the bridge so the tunnel and Mutagen reconnect.

### Fixed

- The working side no longer leaves `lo-ssh-*.out` / `lo-ssh-*.err` files in `%TEMP%` when an SSH call to the reasoning side is stopped after a timeout.

## v1.3.0 — 2026-12-13

Protocol 5: `run-task.ps1` has the new tasks `bridge-restart` (with `-IfStale`) and `bridge-restart-status`.

### Added

- One-step update: `reasoning/self-update.sh` updates both sides. After this side's checkout it runs the updated scripts for the rest: the working side's checkout, `setup-claude.sh`, a bridge restart when the bridge's code changed, and `probe.sh`. It ends with `KEY=value` results (`REASONING=`, `WORKING=`, `*_FROM=`/`*_TO=` versions, `CLAUDE_RESTART=`, `BRIDGE=`, `PROBE=`). `--only reasoning|working` updates one checkout and does nothing else. SKILL.md tells the agent to run it when the user asks to update.
- Bridge restart without the user: `reasoning/bridge-restart.sh` (`--if-stale`, `--via <port>`). The working side restarts in its desktop session through the scheduled task `LocalOffload-BridgeRestart` (`working/bridge-restart.ps1`). The restart succeeds only when the bridge then runs the new code (an old tunnel that could not be stopped counts as failed). A rescue tunnel (SSH only, on `rescueReversePort`, default `sshReversePort` + 100 or the next port no extension uses) opens first and closes by itself after 10 minutes. The reasoning side follows the restart through it and, after a failure, reads the log and repairs through it. Project sync and the debug Chrome keep running; no window appears.
- `start-bridge.ps1` records the code the bridge runs (`working/.state/bridge.json`), so a restart happens only when that code changed. `-Headless` starts the tunnel with no window of any kind.
- `stop-bridge.ps1 -KeepSync` leaves the projects' Mutagen sessions running.
- Claude Code restarts itself in place when the hooks or the browser MCP changed: `setup-claude.sh` adds a `claude` shell wrapper to `~/.bashrc` (`--no-shell-wrapper` skips it; `--remove` removes it), and `reasoning/relaunch-claude.sh "<prompt>"` ends Claude Code, which then resumes the same conversation in the same terminal with that prompt and with the options it was first started with. The wrapper replaces an existing `alias claude`. `setup-claude.sh` ends with `CLAUDE_RESTART=needed|not-needed` and remembers `--name`, `--scope` and the wrapper choice for later runs.
- The session-start line names a newer release of the installed skill. The hook fetches the tags in the background at most once a day (`LOCAL_OFFLOAD_UPDATE_CHECK=0` turns this off).
- For maintainers: `tools/release.sh vX.Y.Z [--dry-run]` (checks, all tests including Pester on the working side, tag, push, update of both installs) and `tools/test-working.sh` (the full Pester suite on the working side from a throwaway copy).

### Changed

- `host-repair` also registers `LocalOffload-BridgeRestart`.
- `reasoning/work-task.sh` reaches the working side on another port with `LOCAL_OFFLOAD_SSH_PORT` (the rescue tunnel).
- The working side's hints for updating the reasoning side say `self-update.sh --only reasoning`. Before the bridge is set up, `self-update.sh` updates only the reasoning side.

### Upgrade

1. Reasoning side: `~/.claude/skills/local-offload/reasoning/self-update.sh` twice. The first run is the old script and updates this side only; the second updates the working side, runs `setup-claude.sh` and restarts the bridge (it was started by an older version).
2. The `claude` shell wrapper applies to shells opened after `setup-claude.sh`: restart Claude Code from a new terminal once.

## v1.2.0 — 2026-12-11

### Changed

- The bridge is global and no longer touches projects. `start-bridge.ps1` starts the tunnels, the idle watchdog and the Mutagen daemon (in the desktop session), but creates and resumes no project's Mutagen session, and a missing project folder no longer stops it. Its first-run prompt asks for the two dev folders instead of a project.
- Project init moves to the reasoning side: `pair.sh --init`, run when the skill starts work in a git repository there. For a paired project it resumes the project's Mutagen session, or creates it when there is none (two-way-safe first, as in pairing), and exits 0 once it watches (13 on conflicts). For an unpaired one it answers like `--status` (10 or 11). SKILL.md, the session-start hook line and the docs point to it instead of `--status`.
- `sync-resume` prints `SESSION=missing` when the project has no session. A failed flush before a task now says to run `pair.sh --init`.
- `probe.ps1` reports a paused or missing project session as `info`, not `fail`: it is normal until that project's next init. `verify-bridge.sh` stops at the sync step with that hint when the session is not watching.
- `stop-bridge.ps1` (and the idle close) still pauses every project's session; the next `pair.sh --init` in a project resumes it.

Upgrade: update both sides (`pair.sh --init` needs the working side's `SESSION=missing`), then double-click the start shortcut once. Sessions already running stay as they are.

## v1.1.0 — 2026-12-10

Protocol 4: `run-task.ps1` has the new parameters `-TimeoutSec` and `-WatchCaller` and the exit code 124; `project-prepare` has `-CopyFromB64` and `-CopyLimitBytes` and the exit code 3.

### Added

- `pair.sh --copy` pairs with a new working-side folder `<workingDevRoot>\<name>-mirror` (or `--with '<path>'`) and leaves the existing checkout of the same name as it is, `.git` included. The new folder gets that checkout's `node_modules` and `dist` folders (copied with `robocopy`; Mutagen never syncs them, so no fresh `npm install` is needed). Links in them that point into the checkout, such as pnpm's junctions, are pointed at the same place in the new folder. The first sync fills the rest from the reasoning side. `--copy-from '<path>'` copies from another checkout. `pair.sh --status` offers it first when it exits 10. It is the default way to pair then.
- `pair.sh --copy` adds up the size of `node_modules` and `dist` first. Over 1 GiB it stops before creating anything and exits 14 with the size; `--large-ok` copies anyway.
- `project-prepare -CopyFromB64 <checkout>` on the working side does that copy. It never moves anything: the target must be missing or empty.
- `setup-host.ps1` reports `key restrict` when a local-offload key in authorized_keys can still forward ports (no `restrict`), and prints the fix. Before, a run without `-AuthorizedKeyPath` showed all green.
- `verify-bridge.sh` warns when the working side lets this host's key forward ports.
- `work-task.sh --timeout <seconds>`: stops the run and every process it started after that many seconds and exits 124. Without it there is no time limit.

### Changed

- The idle close (`tunnelIdleHours`) also counts open connections to an enabled extension's working-side port as activity, such as a connected Blender MCP server. Before, a session that used only an extension could be closed while in use.
- The setup steps, the `setup-host.ps1` "next step" line and the README no longer tell you to run `start-bridge.ps1 -WithChrome`. The reasoning side starts the debug Chrome on demand. `-WithChrome` still works.

### Fixed

- A `$WORK` call whose caller went away (killed, timed out, connection lost) left its processes running on the working side indefinitely. The working side now stops the run and every process it started, and logs it in `working/run-task.log`. Commands run through `$WORK` get NUL as standard input: a prompt gets end of file at once, as before.
- `start-bridge` run through `$WORK --cmd` never returned: the tunnel's `ssh.exe` held the call's output open. The check of the reasoning-side listeners and the creation of the reasoning-side project folder no longer wait for ever when the Windows ssh client does not exit.
- `setup-host.ps1 -Elevate` no longer shows PowerShell's transcript header and footer, or the line `PS>TerminatingError(): "System error."`, after the elevated run. That line was printed on every run and did not mean a failure.
- Run over SSH (`$WORK`), the working side's own ssh calls to the reasoning side lost every line printed after a pause, and then timed out: `probe.ps1 -Reasoning` always reported "reasoning-side probe incomplete: timed out", and the clean-up of stale reasoning-side listeners before a tunnel starts could miss its result. The output is now read in full.

### Upgrade

1. Working side: `$WORK self-update`.
2. Reasoning side: `~/.claude/skills/local-offload/reasoning/self-update.sh`.
3. `reasoning/probe.sh`: both sides at protocol 4.

A reasoning side at v1.1.0 still works with an older working side, without the two guards; `--timeout` then fails with an older-protocol hint.

## v1.0.0 — 2026-12-10

The first tagged release. It contains every change listed below it.

### Added

- Tagged releases: versions follow semver (`vX.Y.Z`). Installs follow the newest release tag instead of the `main` tip.
- `reasoning/self-update.sh` updates the reasoning-side install the same way as `self-update` on the working side. `--channel main` follows the `main` tip.
- `reasoning/clear-stale-listeners.sh <port>...`: ends sshd sessions on the reasoning side that still listen on `127.0.0.1:<port>` after their working side went away without closing TCP. It ends a process only when it is an sshd session of the calling user, listens on that port, has the caller's IP as its SSH peer, and is not the caller's own session or one of its ancestors. It prints `KEY=value` lines (`CALLER`, `FREE`, `CLEARED`, `KEPT`, `BUSY`, `ERROR`).
- Before starting the main tunnel or the extension tunnel, the working side runs that script over its own ssh login for the ports it is about to forward. An older reasoning side without the script gets a warning only.
- The working-side `probe.ps1` warns `untracked` when a tunnel, extension tunnel or idle watchdog of this checkout runs without a state file; the fix is `stop-bridge`.

### Changed

- `self-update` fetches the tags and fast-forwards the branch `release` to the newest `vX.Y.Z` tag. The branch is created from the tag if missing; a checkout on `main` is switched to it. Commits on `main` reach an install only once they are tagged.
- `self-update -Channel main` keeps the previous behaviour (`git pull --ff-only` of `main`), for testing. Before the first tag exists, `self-update` also keeps it and says so.
- `self-update` exits 1 without changing branches when the checkout is on another branch, when the local branch `release` has commits that are not in the tag, or on a detached HEAD before the first tag. It no longer needs `config.local.json`.
- Installation: run `self-update` right after `git clone` (the clone is on `main`); the README and deployment steps include it.
- Both probes show each side's release next to the protocol: the tag (`v1.0.0`), commits past it (`v1.0.0-2-g<sha>`), or a commit marked "no release tag". `__version__` reports this as `REV=`.
- `self-update` on the branch `release` with local commits past the newest tag exits 0 with a note naming them, instead of reporting the install as that release.
- `pair.sh` refuses `/`, `$HOME`, the reasoning dev root and any folder that contains one of them (exit 2). `project-prepare` refuses `%USERPROFILE%`, `workingDevRoot`, the skill checkout, `%USERPROFILE%\.local-offload` and any folder that contains one of them (`REFUSED=`, exit 2).
- `reasoning/setup-claude.sh --remove` drops every local-offload hook from `~/.claude/settings.json` (after a backup) and keeps all other hooks; the README uninstall steps use it. They also remove the stop shortcut and warn before deleting `git-backups\` and `<folder>.local-offload-bak-*` folders, which may hold the only copy of some commits.
- Documentation: the threat model describes the Windows sshd defaults (all interfaces, password login, the installer's own port-22 rule) and the optional `ListenAddress 127.0.0.1` hardening.
- `start-bridge` adopts a running tunnel or extension tunnel whose state file is missing when its forwards match the configuration, and stops it otherwise. It stops an untracked idle watchdog before starting its own.
- `start-bridge` starts the idle watchdog before the extension tunnel. A failing extension tunnel is a warning: the watchdog still starts and "桥接已就绪" is still printed. With a warning, `start-bridge` exits 3 and the `.cmd` window stays open.
- `stop-bridge` also stops tunnels, extension tunnels and watchdogs of this checkout that no state file tracks. When a process survives, it says so and exits 1.
- A `remote port forwarding failed for listen port <N>` error names the port and how to clear it; when the reasoning side frees the port, the start is retried once.
- When another process holds `ext-tunnel.log` or `vite.log`, the start writes to `<name>-<yyyyMMdd-HHmmss>.log` and warns, instead of failing.
- Documentation: shorter sshd keepalive limits for the reasoning side (for example `ClientAliveInterval 30`, `ClientAliveCountMax 3`); a recovery entry for `remote port forwarding failed`.

### Fixed

- The `guard-chrome` hook no longer outlives its 60 s timeout: `chrome-ready.sh --timeout` now covers `chrome-start` too, and the hook writes the backoff marker before the check, so a killed hook still backs off for 60 s.
- When the bridge account is an administrator, processes started over SSH run elevated. `start-bridge` run from a normal (non-elevated) desktop PowerShell deleted the state file of such an extension tunnel or main tunnel, which it could neither inspect nor stop, then failed on the log that tunnel still held. The idle watchdog was skipped, and `stop-bridge` could no longer find the tunnel. Processes are now recognised by their start time from the system process list, and a state file is removed only after its process has ended.
- `stop-bridge`, `dev-stop` and `ext-stop` no longer report success or drop the state file when the process survived; they name the process and, in a non-elevated session, say to run `stop-bridge` from an elevated PowerShell.

### Upgrade

From any version before the restructuring (commit `59c9b5a` or older), in this order:

1. Reasoning side first: `git -C ~/.claude/skills/local-offload pull --ff-only` (the install has no `self-update.sh` yet), then `~/.claude/skills/local-offload/reasoning/self-update.sh`. The reasoning side goes first because an older `work-task.sh` sends `-ReasoningHead`, which the new `run-task.ps1` rejects.
2. Working side: run `$WORK self-update` twice. The first run uses the old pull logic; the second moves the checkout to the branch `release`.
3. `~/.claude/skills/local-offload/reasoning/setup-claude.sh` (registers the hooks), then restart Claude Code.
4. For each paired project (`$WORK projects`):
   1. Check the working-side `.git` for commits found nowhere else: `$WORK --project <name> --cmd 'git status -sb; git log --branches --not --remotes --oneline; git stash list' -NoFlush`.
   2. Push anything missing from there.
   3. `$WORK --project <name> project-detach-git`. The `.git` moves to `%USERPROFILE%\.local-offload\git-backups\`; nothing is deleted.
5. Optional: `reasoning/setup-ssh-alias.sh --yes --reasoning-dev-root <folder>` records the reasoning-side dev folder for the session-start hook.
6. Optional, needs a UAC prompt on the working side: authorize the reasoning side's key with `restrict`. Fetch it with `ssh <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-ssh-alias.sh --print-pubkey" > "$env:TEMP\local-offload-reasoning.pub"`, run `pwsh -NoProfile -File "$env:USERPROFILE\.claude\skills\local-offload\working\setup-host.ps1" -AuthorizedKeyPath "$env:TEMP\local-offload-reasoning.pub" -FixAuthorizedKeysAcl -SkipScheduledTask -Elevate`, then `reasoning/verify-bridge.sh`.
7. Optional: `working\init-config.ps1 -TunnelIdleHours <hours>`, then restart the bridge with the start shortcut.
8. Optional, needs root on the reasoning side: set `ClientAliveInterval 30` and `ClientAliveCountMax 3` in a file under `/etc/ssh/sshd_config.d/`, run `sshd -t`, then reload the ssh service. A restarted bridge then waits less for the listeners of a working side that vanished.
9. If a tunnel, extension tunnel or watchdog was left running without a state file (`probe.ps1` warns `untracked`, or `start-bridge` fails on a log "being used by another process"): run `working\stop-bridge.cmd`, then the start shortcut. When the bridge account is an administrator and `stop-bridge` reports a process it could not end, run `stop-bridge.ps1` from a PowerShell opened with "Run as administrator".
10. `reasoning/probe.sh`: both sides show `v1.0.0`, `[ OK ] protocol` (3), no `working-git` warning.

From a version that already has `reasoning/self-update.sh`: run it (the reasoning side first, so the working side finds `clear-stale-listeners.sh`), then `$WORK self-update`, then steps 8 and 9 as needed, then `reasoning/probe.sh`.

## Documentation: threat model, one source for each fact — 2026-12-10

### Changed

- Documentation: `docs/architecture.md` has a threat model ("威胁模型"): the trust boundary, how to protect the reasoning side, how to reduce the impact (standard Windows account, the restricted key, closing the tunnel, the separate Chrome profile), the data flow, and what the bridge does not do. The README security section links to it.
- Documentation: the working side supports Windows only, and the docs say so.
- Documentation: `README.en.md` is a short English overview; the full user documentation is the Chinese `README.md` and `docs/`. Facts written in several user docs (the task list, the idle close, the skill's install location, default ports, the user files) are kept in one file and linked from the others.

### Upgrade

1. `git -C ~/.claude/skills/local-offload pull --ff-only` on the reasoning side, then `$WORK self-update`. Behaviour is unchanged.

## Restricted key and idle tunnel close — 2026-12-10

### Added

- Idle close: with `tunnelIdleHours` above 0 in `config.local.json` (or `init-config.ps1 -TunnelIdleHours <hours>`), the bridge stops itself after that many hours with no SSH session from the reasoning side and no CDP client. The tunnels close and sync pauses; the debug Chrome keeps running. The reason is logged in `working/.state/watchdog.log`. The default `0` keeps the bridge running. Double-click the start shortcut to reopen it.

### Changed

- `setup-host.ps1 -AuthorizedKeyPath` authorizes the reasoning side's key with `restrict`: no port, agent or X11 forwarding and no pty. Commands, `scp` and `sftp` still work. An existing line for the same key is changed in place instead of duplicated; the old file is kept next to it as `.bak-<yyyyMMdd-HHmmss>`.

### Upgrade

1. `git -C ~/.claude/skills/local-offload pull --ff-only` on the reasoning side, then `$WORK self-update`.
2. To restrict a key authorized before this version, re-run `setup-host.ps1` once on the working side with the reasoning side's key: fetch it with `ssh <reasoningHost> "~/.claude/skills/local-offload/reasoning/setup-ssh-alias.sh --print-pubkey" > "$env:TEMP\local-offload-reasoning.pub"`, then run `pwsh -NoProfile -File "$env:USERPROFILE\.claude\skills\local-offload\working\setup-host.ps1" -AuthorizedKeyPath "$env:TEMP\local-offload-reasoning.pub" -FixAuthorizedKeysAcl -SkipScheduledTask -Elevate` (a UAC prompt appears). Then run `reasoning/verify-bridge.sh` on the reasoning side.
3. Optional: `init-config.ps1 -TunnelIdleHours <hours>`, then restart the bridge with the start shortcut.

## Shorter SKILL.md — 2026-12-10

### Changed

- `SKILL.md` keeps only what every task needs. The recovery playbook moved to `references/recovery.md`, and the user-files table with the rules for machine and developer notes moved to `references/user-files.md`; `SKILL.md` points to both. Behaviour is unchanged.

### Upgrade

1. `git -C ~/.claude/skills/local-offload pull --ff-only` on the reasoning side. The working side needs no update.

## Two-repository tasks removed — 2026-12-10

### Removed

- Working-side tasks `git-state`, `git-adopt`, `git-eol`, `project-clone`, `project-snapshot` and `project-apply`, and the run-task parameters `-ReasoningHead`, `-Sha`, `-Branch`, `-CloneUrlB64` and `-Push`. They now exit 1 as unknown tasks, or fail on the unknown parameter. A reasoning side from before the single-repository change still sends `-ReasoningHead` (with `--cmd` and custom tasks run from a git project folder without `--project`), so update the reasoning side first.

### Changed

- Protocol version 3. `probe.sh` and `probe.ps1` fail the `protocol` check until both sides are updated.
- `docs/architecture.md` and `docs/troubleshooting.md` describe tools that read git during a build (husky, `git describe`).

### Fixed

- `pair.sh --name <name>` checks that name (case-insensitively), not the folder name, against the paired projects before anything moves. A taken name exits 2; a taken folder name with a free `--name` pairs.
- `pair.sh` names the retry command when the first sync fails for a reason other than conflicts.
- `pair.sh` suggests `self-update` and `probe.sh` when the working side does not know `project-prepare`.

### Upgrade

1. `git -C ~/.claude/skills/local-offload pull --ff-only` on the reasoning side, then `$WORK self-update`. `reasoning/probe.sh` shows `[ OK ] protocol`.
2. Users who skipped the previous version: follow its Upgrade steps 2–4 for each paired project. Check the working-side `.git` for commits found nowhere else (`$WORK --project <name> --cmd 'git status -sb; git log --branches --not --remotes --oneline; git stash list' -NoFlush`), then run `$WORK --project <name> project-detach-git`. The `.git` moves to `%USERPROFILE%\.local-offload\git-backups\`; nothing is deleted.

## One git repository, on the reasoning side — 2026-12-10

### Changed

- The project's git repository lives only on the reasoning side. The working-side project folder is a build mirror without `.git`. Commit, switch branches and push on the reasoning side only.
- Pairing (`pair.sh --clone`, `pair.sh --with <path>`) no longer clones or compares repositories. A working-side folder that already holds files is moved as a whole to the sibling `<folder>.local-offload-bak-<yyyyMMdd-HHmmss>` (the path is printed), and the empty folder is filled from the reasoning side by the first sync. The reasoning-side folder need not be a git repository or have commits.
- `pair.sh --status` exits 10 only for a non-empty folder of the same name, and says that pairing moves it to a backup folder. An empty folder gives exit 11.
- `probe.sh`: the `git` and `git-eol` checks are gone. The new `working-git` check warns when the current project's working-side folder still has a `.git`, with the fix `work-task.sh --project <name> project-detach-git`.
- `work-task.sh --project <name> project-…` passes the project name to the task (`project-detach-git` needs it).
- Build tools that read git on the working side (husky, `git describe`) find no repository: skip husky with `HUSKY=0`, and pass versions in through an environment variable.
- Removed `reasoning/git-align.sh` and the `core.autocrlf` alignment.
- Removed `pair.sh --keep reasoning|working` (it now exits 2 with a pointer to the new behaviour) and exit code 12.
- Removed the "两端 git HEAD 不同" warning before project tasks: the reasoning side no longer sends its HEAD.

### Upgrade

1. `git -C ~/.claude/skills/local-offload pull --ff-only` on the reasoning side, then `$WORK self-update`.
2. For each paired project (`$WORK projects`), decide whether its working-side `.git` holds anything that is not on the reasoning side, such as commits not pushed anywhere: `$WORK --project <name> --cmd 'git status -sb; git log --branches --not --remotes --oneline; git stash list' -NoFlush`. If so, push them first.
3. `$WORK --project <name> project-detach-git` for each project. It moves that `.git` to `%USERPROFILE%\.local-offload\git-backups\<name>-<yyyyMMdd-HHmmss>\` and prints the path; nothing is deleted.
4. `reasoning/probe.sh`: no `working-git` warning remains.

## Working-side tasks for single-repository pairing — 2026-12-10

### Added

- Working-side tasks for the upcoming single-repository pairing: `project-prepare` empties a working-side folder for pairing (existing files move to a sibling `<folder>.local-offload-bak-<time>`), and `project-detach-git` moves a paired project's working-side `.git` to `%USERPROFILE%\.local-offload\git-backups\`. The current pairing flow is unchanged.
- `project-lookup` reports whether the paired working-side folder holds a `.git`.
- `handoff.ps1` passes the reasoning-side dev folder (`reasoningDevRoot`) to `setup-ssh-alias.sh`.

### Changed

- Protocol version 2. `probe.sh` and `probe.ps1` fail the `protocol` check until both sides are updated.

### Fixed

- `probe.ps1` names `setup-claude.sh` instead of the old `setup-mcp.sh` in its fix text.

### Upgrade

`git -C ~/.claude/skills/local-offload pull --ff-only` on the reasoning side, then `$WORK self-update` (or `git pull --ff-only` in the working-side install).

## Hooks: heavy-command guard, browser guard, session status — 2026-12-10

### Added

- Claude Code hooks on the reasoning side, registered by `reasoning/setup-claude.sh` in `~/.claude/settings.json`:
  - Bash commands that would run vite, tsc, builds, test runners or browsers on the reasoning side are refused, with a hint to run them through `work-task.sh`.
  - The first browser MCP call of a session starts Chrome on the working side; `select_page` with `bringToFront` is refused.
  - A session started in a folder under the reasoning-side dev folder gets a one-line status: tunnel, CDP, and whether the folder is paired.
- `setup-ssh-alias.sh --reasoning-dev-root <folder>`: the parent folder of the reasoning-side projects. Without it, the parent of the default project is used.
- `probe.sh` check `hooks`: warns when the hooks are not registered.

### Changed

- `reasoning/setup-mcp.sh` is now `reasoning/setup-claude.sh`. The old name still works and prints a deprecation notice.
- `pair.sh --status`, `--with` and `--clone` record the paired projects for the session status line.
- SKILL.md states the rules the hooks enforce in one line each.

### Upgrade

`git -C ~/.claude/skills/local-offload pull --ff-only`, then `reasoning/setup-claude.sh`, then restart Claude Code. Optional: `reasoning/setup-ssh-alias.sh --yes --reasoning-dev-root <folder>`.

## Protocol version instead of commit equality — 2026-12-10

### Added

- `PROTOCOL` file: the integer both sides must agree on. `run-task.ps1 -Task __version__` prints it with the checkout's revision.
- When the working side rejects a parameter it does not know, `work-task.sh` suggests running `reasoning/probe.sh`.

### Changed

- Both probes compare the protocol number instead of requiring identical commits. A mismatch fails the `protocol` check with the fix; a working side that predates the check is a warning.

### Upgrade

`reasoning/work-task.sh self-update`, then `reasoning/probe.sh`.

## Continuous integration — 2026-12-10

### Added

- GitHub Actions workflow running shellcheck on `reasoning/*.sh` and PSScriptAnalyzer on `working/`.

## Desktop shortcut to stop the bridge — 2026-12-09

### Added

- Desktop shortcut **local-offload bridge (stop)** for `working\stop-bridge.cmd`, created
  together with **local-offload bridge** by `setup-host.ps1 -DesktopShortcut` and
  `host-repair`.

### Upgrade

`reasoning/work-task.sh self-update`, then `reasoning/work-task.sh host-repair`.

## Standard install location on the working side — 2026-12-09

### Changed

- The working side's skill must be installed at `%USERPROFILE%\.claude\skills\local-offload`,
  and the bridge runs from there. Clones elsewhere, such as a checkout for developing the
  skill, do not run the bridge. The directory-junction install is no longer documented.
- `probe.ps1`: the `skill` check is a warning again when the skill is not installed there
  or the bridge runs from another checkout. Its fix points to the migration steps.

### Added

- `probe.sh`: `working-skill` check, the same warning seen from the reasoning side.
- README "Moving the working-side checkout": step-by-step migration of a running bridge.

### Upgrade

`reasoning/work-task.sh self-update`, then `reasoning/probe.sh`. If `working-skill` warns,
follow README "Moving the working-side checkout" on the working side.

## User files: machine notes and developer notes — 2026-12-09

### Added

- Machine notes (`notes.md`) and developer notes (`dev-notes.md`), kept outside the
  repository: `%USERPROFILE%\.local-offload\` on the working side,
  `~/.config/local-offload/` on the reasoning side. Template: `examples/notes.md`.
- README "User files" and SKILL.md "The user's own files": which files belong to the user
  (settings, extensions, notes) and where they live.
- `docs/setup-working-side.md` section 7: what to add to a security product's allowlist.

### Changed

- Agents read a machine's notes before troubleshooting it and record new findings there;
  deployment writes them as its last step.
- Documentation uses generic examples and a consistent, concise style.

### Upgrade

Nothing to update. To start the notes, ask the agent on each side to create them from the
template.

## No console window from background processes — 2026-12-09

### Fixed

- Starting the bridge from the desktop with an extension installed left a console window
  titled `pwsh.exe` open; closing it stopped the extension's port forwards. Background
  processes (the extension tunnel, `dev-start`, `ext-start`) now run without a window in
  every session.

### Upgrade

`reasoning/work-task.sh self-update`. If the extension tunnel was stopped by closing the
window, run `reasoning/work-task.sh ext-reload` or start the bridge again.

## Extensions — 2026-12-09

Tools other than Vite and Chrome (a Blender MCP, a local service) can be connected without
changing the skill.

### Added

- Extensions: an `extension.json` (`schema: 1`) per tool, in the extensions folder
  (default `%USERPROFILE%\.local-offload\extensions`; `extensionsPath` in
  `config.local.json`). It declares ports to forward (`reasoningPort` on the reasoning side
  to `workingHost:workingPort`), a health port, and optional `start` / `stop` commands for
  headless tools.
- Extension ports use a second SSH tunnel, so `ext-reload` never drops the main tunnel
  (2222/9222). `start-bridge` and `stop-bridge` manage both.
- Validation: the main tunnel's ports are refused; each reasoning-side port belongs to one
  extension (folder-name order); reasoning-side ports must be 1024-65535. A newer `schema`
  is reported as unsupported rather than misread.
- run-task tasks `ext-list`, `ext-reload`, `ext-start`, `ext-stop`; `probe.ps1` check
  `extensions`.
- Examples in `examples/extensions/` (`blender`, `echo-test`); guide in
  `docs/extending.md`; agent rules in SKILL.md ("Other tools: extensions").

Local extensions are outside the skill checkout and unaffected by skill updates. To keep
their history, make the extensions folder a git repository of its own.

### Upgrade

`git pull --ff-only` on the reasoning side, then `reasoning/work-task.sh self-update`.

## Several projects and pairing — 2026-12-09

The bridge serves any number of projects, each a reasoning-side folder paired with a
working-side folder. Previously it served one project, fixed at deployment.

### Added

- `reasoning/pair.sh`:
  - `--status`: 0 paired, 10 a same-named folder exists under the working-side dev folder,
    11 none.
  - `--clone`: clone from origin (else from the reasoning-side repository) and carry over
    the reasoning side's branch and uncommitted files.
  - `--with <path>`, and `--keep reasoning|working` when the folders hold different files.
  - The side that is overwritten has its uncommitted changes stashed
    (`local-offload: before pairing`); commits that could be lost are kept on
    `local-offload-backup/<branch>-<time>`.
  - The first sync uses Mutagen `two-way-safe`: a git-ignored file that differs on both
    sides (such as `.env`) is reported (exit 13), not overwritten.
- Config keys `workingDevRoot`, `reasoningDevRoot` and `projects` (`{ name, workingPath,
  reasoningPath }`, optional `devServerPort` and `tasks`, which override top-level tasks).
- run-task tasks `projects`, `project-lookup`, `project-clone`, `project-snapshot`,
  `project-apply`, `project-add`, `project-remove`, `sync-create`, `sync-pause`.
- `--project <name>` / `LOCAL_OFFLOAD_PROJECT` to choose a project by name.

### Changed

- Project tasks run in the paired project that contains the caller's folder (its git top
  level). Outside a paired project they exit 4 with `UNPAIRED=<folder>`, and `--cmd` runs
  in the user's home folder. `git-align.sh`, `probe.sh` and `verify-bridge.sh` follow the
  same rule.
- SKILL.md: run `pair.sh --status` at the start of a task in a project folder.
- `start-bridge.ps1` and `stop-bridge.ps1` manage every project's session; the bridge opens
  the tunnel even with no project. `probe.ps1` reports `projects` and one `sync:<name>`
  check per project. `sync-status` names conflicting files.
- One dev server at a time: `dev-start` in another project stops the previous one.
- Deployment asks for the two dev folders; a first project is optional.
- `REASONING_PROJECT` / `WORK_PROJECT` in `reasoning.env` are only the default for scripts
  run outside a project folder.
- A config with top-level `reasoningProjectPath` / `workingProjectPath` is read as a
  one-project list; `init-config.ps1` (and `host-repair`) rewrites it.

### Upgrade

`git pull --ff-only` on the reasoning side, `reasoning/work-task.sh self-update`, then
`reasoning/work-task.sh host-repair` (rewrites the config as a project list). Check the dev
folders it derived from the existing project with `reasoning/work-task.sh projects`; change
them with `init-config.ps1 -WorkingDevRoot … -ReasoningDevRoot …` on the working side.

## Git on both sides — 2026-12-09

Each side keeps its own `.git` for the project (Mutagen syncs files, not `.git`), so the
user can commit on the working side (IDE, SourceTree) and the agent on the reasoning side.

### Added

- `reasoning/git-align.sh`: moves the side that is behind to the other side's commit and
  branch (fast-forward only) without changing files. Exits 2 when the histories diverged,
  when the behind side's HEAD moved more recently (a deliberate reset), or when the side to
  move has staged changes. `--check` only reports.
- `git-align.sh --eol`: sets `core.autocrlf=input` in both repositories, so checkouts have
  identical bytes and CRLF becomes LF on commit. Files that differed only in line endings
  are refreshed; nothing is staged.
- run-task tasks `git-state`, `git-adopt`, `git-eol`; `probe.sh` checks `git` and `git-eol`.
- Project tasks and `--cmd` print `[local-offload] 两端 git HEAD 不同` when the two
  repositories differ.

### Changed

- Commits are exchanged over the working side's SSH access to the reasoning side, as
  `refs/local-offload/{working,reasoning}/HEAD`.
- `work-task.sh` accepts `/` in task arguments (branch names).

### Upgrade

`git pull --ff-only` on the reasoning side, `reasoning/work-task.sh self-update`, then
`reasoning/git-align.sh --eol` once per project.

## Working side / reasoning side names — 2026-12-09

"Local" and "remote" mean opposite machines to the user and to the agent. The two machines are
now named by role everywhere: docs, SKILL.md, files and folders, script variables, config
keys and probe check IDs.

### Changed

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
| Config keys `remoteHost`, `remoteProjectPath`, `localProjectPath` | `reasoningHost`, `reasoningProjectPath`, `workingProjectPath` |
| `init-config.ps1 -RemoteHost -RemoteProjectPath -LocalProjectPath` | `-ReasoningHost -ReasoningProjectPath -WorkingProjectPath` |
| `setup-ssh-alias.sh --remote-project --win-project` | `--reasoning-project --working-project` |
| `probe.ps1 -Remote` | `probe.ps1 -Reasoning` |
| Probe IDs `remote-*`, `remote-to-win`, `win-ssh` | `reasoning-*`, `reasoning-to-working`, `working-ssh` |
| run-task `chrome-task-repair` | `host-repair` (also re-creates the desktop shortcut) |

Unchanged: the skill name `local-offload`, the scheduled task `LocalOffload-ChromeCDP`,
Mutagen session names and the Chrome profile directory.

### Compatibility

The old names work until the install is migrated:

- The reasoning side reads `remote.env` (mapping the old variable names) when
  `reasoning.env` is missing.
- The working side reads the old config keys and accepts `probe.ps1 -Remote` and
  `-Task chrome-task-repair`.
- Ignored files that `git pull` leaves in `local\` (`config.local.json`, `.state\`, logs)
  move to `working\` the first time any script runs; logs held open by a running process
  move later.

### Upgrade

With the bridge up, on the reasoning side:

```bash
cd ~/.claude/skills/local-offload && git pull --ff-only
reasoning/migrate-names.sh          # --keep-alias keeps the old SSH alias name
```

The script fast-forwards the working-side checkout through the old `local\run-task.ps1`,
writes `reasoning.env` (keeping `remote.env.bak`), renames the SSH alias to `working-side`,
runs `host-repair` on the working side (scheduled task, desktop shortcut, config keys) and
then runs the probe.
