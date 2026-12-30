# Pairing projects

Run `~/.claude/skills/local-offload/reasoning/pair.sh` in the project folder here. SKILL.md has the exit-code table for `--init`; this file covers the rest. How pairing works inside: [docs/projects.md](../docs/projects.md).

## Commands

| Command | Use |
| --- | --- |
| `--init` | Start of work in a project: resumes or creates its sync (0 watching, 13 conflicts, 1 error); not paired → as `--status` |
| `--status` | 0 paired / 10 a non-empty same-named folder exists on the working side / 11 none, or empty |
| `--copy` | The default at exit 10: pair with `<mirror root>\<name>`, with the `node_modules` and `dist` of the user's checkout `<workingDevRoot>\<name>` (which stays as it is). 14: over 1 GiB, nothing created; `--large-ok` copies anyway |
| `--clone` | Exit 11: pair with `<mirror root>\<name>` |
| `--with '<path>'` | Only when the user asks: pair with that folder; it must lie in the mirror root (else exit 2). Its old contents move to `<path>.local-offload-bak-<time>` (nothing deleted; tell the user the path) |
| `--relocate` | A paired project outside the mirror root (`pair.sh` or probe `working-mirror` warns): moves its folder to `<mirror root>\<name>` and restarts its sync. Tell the user the old and new path |
| `--unpair [--delete-mirror]` | End this folder's pairing (services stopped, sync ended); `--delete-mirror` also deletes its working-side folder (mirror root only) |
| `--prune` | Any folder: unpair every worktree workspace whose folder is gone here and delete its working-side folder |
| `--name <name>` | The folder name is taken or has characters other than `A-Z a-z 0-9 . _ -` |

Every working-side folder local-offload creates or pairs lives in the mirror root (`mirrorRoot` in the working side's `config.local.json`, default `<workingDevRoot>\local-offload-mirror`), never next to the user's own repositories. Never pair the user's own checkout.

At exit 10, ask first only when the user wants another way than `--copy`: no copy (`--clone`), another folder in the mirror root (`--with`), or none.

Exit 2 (refused: the folder overlaps a paired project, is already paired, or the name is taken) and 1 (error, e.g. a file held open by an editor or dev server): show the message. To unpair: `pair.sh --unpair` in the folder (both folders stay).

## Workspaces: one pairing and one set of ports each

Every workspace is a project of its own: the main checkout and each git worktree (`git worktree add`, `EnterWorktree`) have their own mirror, sync, services and ports. Never work on a worktree's branch through the main checkout's project (no files dropped into the main folder to preview them).

- Starting in a worktree: run `pair.sh --init` there (the first `$WORK` call does it too). When the main checkout is paired, it pairs the worktree as `<base>-<folder>` without asking, copies `node_modules` and `dist` from the base's mirror, and prints the ports of every service. Tell the user the workspace name and ports. Exit 14 (over 1 GiB): ask, as for `--copy`.
- Services and tasks are the base project's, with ports of their own: use `$WORK svc-list` here for the URLs, never the base's ports. Write output folders in config tasks as `%TEMP%\{{project}}-…` and service addresses as `{{port:<service>}}`.
- Worktrees live next to the repository, `<parent>/<repo>-<name>`, never inside it (`.claude/worktrees/` included), whoever creates them. `EnterWorktree` already puts them there (WorktreeCreate hook); `guard-bash` refuses `git worktree add` / `move` into the repository. `pair.sh` exits 2 in a worktree inside its repository and prints the `git worktree move` command: tell the user, and move it only with their consent (they may have it open). To remove a session's worktree, call `ExitWorktree` with `remove` and no `discard_changes`:
  - A clean worktree goes at once, with its branch when that is merged.
  - Refused with a list of files or a number of unpublished revisions: tell the user what they are. `discard_changes: true` only after they agree; a worktree with changed files stays even then (no `--force`), and a branch with unmerged commits stays too: tell the user.
  - "A mod made it before this session was resumed": call it with `keep`, check `git -C <worktree> status --porcelain`, then `git worktree remove <worktree>`, `git branch -d worktree-<name>` and `pair.sh --prune`.
  - "Could not verify worktree state": the plugin `local-offload-worktrees` is not loaded (`probe.sh`, check `worktree-plugin`). Check `git status --porcelain` and `git log HEAD --not --remotes main` in the worktree; when both are empty, repeat the call with `discard_changes: true`.
- After the worktree is merged and removed (`git worktree remove`): `pair.sh --prune` from any folder. It stops the workspace's services, ends its sync and deletes its mirror. Before removing it, `pair.sh --unpair --delete-mirror` in the worktree does the same.

## First-sync conflicts (exit 13)

`--init`, `--copy`, `--clone`, `--with` or `--relocate` can exit 13. `pair.sh` lists files that differ on both sides: `(alpha)` is the working side's copy, `(beta)` this side's. Ask the user which to keep, then delete the other one where it lives:

- keep the working side's: `rm <file>` here;
- keep this side's: `$WORK --cmd 'Remove-Item -LiteralPath "<file>"' -NoFlush`.

Then `$WORK sync-create` in the project folder.

## A working-side `.git` (probe warns `working-git`)

Projects paired by older versions may still have one. First check, read-only, that it holds nothing missing here:

```bash
$WORK --cmd 'git log --branches --not --remotes --oneline; git stash list' -NoFlush
```

If it lists anything, show it to the user and stop: they decide how to keep it. Otherwise `$WORK --project <name> project-detach-git`: it moves the `.git` to `%USERPROFILE%\.local-offload\git-backups\<name>-<time>\` and prints `MOVED_TO=`. Tell the user the path.

## After pairing

`node_modules` and `dist` are not synced: `$WORK --project <name> --cmd 'npm install'` when `pair.sh` suggests it.
