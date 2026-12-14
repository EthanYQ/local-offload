# The user's own files

Read this before troubleshooting a machine, when you learn a fact about one, and before
editing a checkout of this skill.

The skill checkout holds only what ships with the skill: behaviour, defaults,
templates. Whatever belongs to one machine or one person lives in the user's own files,
outside the repository; skill updates do not affect them.

| What | Working side | Reasoning side |
| --- | --- | --- |
| Settings | `working/config.local.json` in the installed skill, `%USERPROFILE%\.claude\skills\local-offload` (git-ignored; template `working/config.example.json`) | `~/.config/local-offload/reasoning.env` |
| Extensions | `%USERPROFILE%\.local-offload\extensions\` (templates: `examples/extensions/`) | none |
| Machine notes | `%USERPROFILE%\.local-offload\notes.md` | `~/.config/local-offload/notes.md` |
| Developer notes | `%USERPROFILE%\.local-offload\dev-notes.md` | `~/.config/local-offload/dev-notes.md` |
| Git backups | `%USERPROFILE%\.local-offload\git-backups\<name>-<time>\` (working-side `.git` folders moved by `project-detach-git`) | none |
| Pre-pairing contents | `<folder>.local-offload-bak-<time>` next to a paired folder (what `project-prepare` moved aside) | none |

## Machine notes

- They record what the skill needs to work on that machine: where tools are installed, its
  security software and what has been allowlisted, quirks and their fixes, decisions the
  user made.
- Read them before troubleshooting that machine; the working side's from the reasoning side
  with `$WORK --cmd 'Get-Content -Raw "$HOME\.local-offload\notes.md" -ErrorAction Ignore' -NoFlush`.
- When you learn such a fact, add it there (start from `examples/notes.md` if the file is
  missing; write the working side's with `$WORK --cmd -`) and tell the user in one line.

## Developer notes

They are for whoever changes the skill itself: conventions, test recipes, reminders. Read
them before editing a checkout of this skill; add to them, not to the repository.

## Backups

The bridge never deletes git backups or `<folder>.local-offload-bak-*` folders. They may hold
the only copy of some commits or files. Never delete them yourself; before the user deletes
one, have them check it (in a backed-up `.git`: `git log --branches --not --remotes --oneline`,
`git stash list`) and push or copy anything they still need.

## What never goes where

- Never write machine- or person-specific facts (paths, user names, hardware, product
  quirks seen on one machine) into the skill checkout.
- Never write passwords, keys or tokens into any of these files.
