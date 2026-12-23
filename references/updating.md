# Updating local-offload

Run one command; it updates both sides and checks everything:

```bash
~/.claude/skills/local-offload/reasoning/self-update.sh          # --channel main: follow the main tip (testing)
```

It updates this side, then the working side, re-runs `setup-claude.sh`, restarts the bridge when its code changed, and runs `probe.sh`. Read the `KEY=value` lines at the end. Several rows can apply: handle them top to bottom, `CLAUDE_RESTART` always last.

| Result | Do this |
| --- | --- |
| `REASONING=busy` (exit 3) | Another session uses the bridge (`USER=` lines); nothing was updated. Tell the user, and run it again when `bridge-users.sh` prints `IN_USE=0`. Use `--force` only when the user says so. |
| exit 0 | Read `~/.claude/skills/local-offload/CHANGELOG.md`: the entries after `REASONING_FROM` up to `REASONING_TO`. Do their Upgrade steps the script does not do; ask the user only for what needs them (a UAC prompt). |
| `REASONING=dirty` / `WORKING=dirty` (exit 2) | That checkout has uncommitted changes, listed above. Tell the user; never overwrite them. |
| `WORKING=unreachable` | The tunnel is down: [recovery.md](recovery.md), first row; then run the update again. |
| `BRIDGE=failed` / `BRIDGE=stale` | [recovery.md](recovery.md), the `BRIDGE=` rows. |
| `CLAUDE_RESTART=needed` | Finish everything else first. Then make `~/.claude/skills/local-offload/reasoning/relaunch-claude.sh "<what to do next>"` the last command of the turn and tell the user Claude Code restarts in this terminal: it ends in 5 s and the conversation resumes with that prompt. Exit 3: ask the user to restart Claude Code. |
