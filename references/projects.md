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
| `--name <name>` | The folder name is taken or has characters other than `A-Z a-z 0-9 . _ -` |

Every working-side folder local-offload creates or pairs lives in the mirror root (`mirrorRoot` in the working side's `config.local.json`, default `<workingDevRoot>\local-offload-mirror`), never next to the user's own repositories. Never pair the user's own checkout.

At exit 10, ask first only when the user wants another way than `--copy`: no copy (`--clone`), another folder in the mirror root (`--with`), or none.

Exit 2 (refused: the folder overlaps a paired project, is already paired, or the name is taken) and 1 (error, e.g. a file held open by an editor or dev server): show the message. To unpair: `$WORK project-remove -Project <name>` (both folders stay).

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
