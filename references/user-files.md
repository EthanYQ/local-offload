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
| Network proxy (private) | `%USERPROFILE%\.local-offload\proxy.url` (`working\proxy.ps1`) | `~/.config/local-offload/proxy.url` (`reasoning/proxy.sh`) |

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

## Network proxy

Each side may route its connections through a proxy of its own; without one, it connects
directly (the default). The file holds one URL, `scheme://host:port` with `http`, `socks5`
or `socks5h`; no user name or password.

| Side | Uses the proxy | Set, clear, check |
| --- | --- | --- |
| Working | every connection: tasks, `--cmd`, `self-update`, downloads (`HTTP(S)_PROXY`, `ALL_PROXY`), and the tunnel, Mutagen and every ssh call to the reasoning side (a `ProxyCommand` block at the top of `~/.ssh/config` that runs `working\proxy-connect.cmd` with Git for Windows' `connect.exe`) | `working\proxy.ps1 set` / `clear` / `status` / `apply`; restart the bridge afterwards |
| Reasoning | its own internet calls: `git fetch` (`self-update.sh`, `release.sh`, the SessionStart check), `npm install -g` in `setup-claude.sh`. Not Claude Code's own traffic, not the calls to the working side (they use the tunnel on 127.0.0.1) | `reasoning/proxy.sh set` / `clear` / `status` |

- The proxy details are private, a higher tier than machine notes. Never read, print, copy
  or change them without the user's explicit permission; never put them (or other network
  details: hosts, IP addresses, ports) into notes, issue trackers, commits or replies. The
  `guard-private` hook refuses reading the files and printing proxy variables; with the
  user's OK, a Bash command that starts with `LOCAL_OFFLOAD_ALLOW_PROXY_READ=1` passes.
- The state alone is not private: both `status` commands and the probes print `direct`,
  `set` or `invalid`, never the URL. Nothing else in the skill prints it either; the
  ssh config block and background launchers read the file when they run.
- Only the user sets it: ask them to run the `set` command themselves; without a URL
  argument it reads one without echo.
- An invalid file stops the calls that would use it (exit 1, a message without the
  contents) instead of falling back to a direct connection.
- `npm` does not use `socks5` URLs; use `http` for a side whose npm needs the proxy.

## Backups

The bridge never deletes git backups or `<folder>.local-offload-bak-*` folders. They may hold
the only copy of some commits or files. Never delete them yourself; before the user deletes
one, have them check it (in a backed-up `.git`: `git log --branches --not --remotes --oneline`,
`git stash list`) and push or copy anything they still need.

## What never goes where

- Never write machine- or person-specific facts (paths, user names, hardware, product
  quirks seen on one machine) into the skill checkout.
- Never write passwords, keys or tokens into any of these files.
- Never write proxy or other network details anywhere outside `proxy.url` (see above).
