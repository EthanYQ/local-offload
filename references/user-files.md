# The user's own files

The skill checkout holds only what ships with the skill. Whatever belongs to one machine or person lives outside it; skill updates do not touch it.

| What | Working side | Reasoning side |
| --- | --- | --- |
| Settings | `working/config.local.json` in the installed skill (template `working/config.example.json`) | `~/.config/local-offload/reasoning.env` |
| Extensions | `%USERPROFILE%\.local-offload\extensions\` | none |
| Machine notes | `%USERPROFILE%\.local-offload\notes.md` | `~/.config/local-offload/notes.md` |
| Developer notes | `%USERPROFILE%\.local-offload\dev-notes.md` | `~/.config/local-offload/dev-notes.md` |
| Git backups | `%USERPROFILE%\.local-offload\git-backups\` | none |
| Pre-pairing contents | `<folder>.local-offload-bak-<time>` next to a paired folder | none |
| Network proxy (private) | `%USERPROFILE%\.local-offload\proxy.url` | `~/.config/local-offload/proxy.url` |

## Machine notes

- They record what the skill needs on that machine: where tools are installed, security software and what is allowlisted, quirks and their fixes, the user's decisions.
- Read them before troubleshooting that machine. The working side's: `$WORK --cmd 'Get-Content -Raw "$HOME\.local-offload\notes.md" -ErrorAction Ignore' -NoFlush`.
- When you learn such a fact, add it there (start from `examples/notes.md` if missing; write the working side's with `$WORK --cmd -`) and tell the user in one line.

## Developer notes

Read them before editing a checkout of this skill; add conventions and test recipes there, not to the repository.

## Never

- Machine- or person-specific facts (paths, user names, hardware, one machine's quirks) in the skill checkout.
- Passwords, keys or tokens in any of these files.
- Proxy or other network details anywhere but `proxy.url`. Read or change the proxy only with the user's permission (SKILL.md, rule 5). `npm` cannot use `socks5` URLs: a side whose npm needs the proxy uses `http`.
- Deleting git backups or `.local-offload-bak-*` folders: they may hold the only copy of commits or files. Before the user deletes one, have them check it (`git log --branches --not --remotes --oneline`, `git stash list`) and keep what they need.
