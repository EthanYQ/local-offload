# Projects and pairing

The bridge serves any number of projects. A project is a folder on the reasoning side
**paired** with a folder on the working side. Each pair has its own Mutagen session
(`local-offload-<hash of the working path>`). Both sides keep their own `.git`
(see "Git" in SKILL.md).

## Where projects live

`working/config.local.json` on the working side holds the list:

```json
{
  "reasoningHost": "my-server",
  "workingDevRoot": "D:\\Develop\\Projects",
  "reasoningDevRoot": "/home/ubuntu/projects",
  "projects": [
    { "name": "my-app", "workingPath": "D:\\Develop\\Projects\\my-app", "reasoningPath": "/home/ubuntu/projects/my-app" },
    { "name": "site", "workingPath": "E:\\work\\site", "reasoningPath": "/home/ubuntu/projects/site",
      "devServerPort": 5174, "tasks": { "typecheck": "npx vue-tsc --noEmit" } }
  ],
  "tasks": { "typecheck": "npm run typecheck", "build": "npm run build" }
}
```

- `workingDevRoot` / `reasoningDevRoot`: the dev folders chosen at deployment. A new
  project's working-side folder defaults to `workingDevRoot\<folder name>`.
- `devServerPort` and `tasks` per project are optional; project `tasks` override the
  top-level ones with the same name.
- `pair.sh` edits the list (through `project-add`); nothing else needs to. To remove a
  pair: `work-task.sh project-remove -Project <name>` (ends its session; both folders stay).

## Which project a call uses

`work-task.sh` sends the git top level of the current directory (or the directory). The
working side runs project tasks (`--cmd`, config tasks, `dev-*`, `sync-*`, `git-*`) in the
paired project containing it. `--project <name>` (or `LOCAL_OFFLOAD_PROJECT=<name>`) picks
one by name. A folder in no paired project gives exit 4 and `UNPAIRED=<folder>`; `--cmd`
then runs in the user's home folder instead, so nothing lands in the wrong project.

Only one project's dev server runs at a time: `dev-start` in another project stops the
previous one first.

## Pairing: `reasoning/pair.sh`

Run it in the project folder on the reasoning side.

| Command | Does |
| --- | --- |
| `pair.sh --status` | exit 0 paired / 10 not paired, a folder of the same name exists under `workingDevRoot` / 11 not paired, no such folder. Prints both sides: repository, branch, uncommitted changes, whether it is the same repository (same origin, or the working side's HEAD is known here) |
| `pair.sh --clone` | clone into `workingDevRoot\<name>` and pair |
| `pair.sh --with '<path>'` | pair with that working-side folder; clones into it when it is missing or empty |
| `pair.sh --with '<path>' --keep reasoning\|working` | the two folders hold different files: whose to keep |
| `--name <name>` | project name when the folder name is taken or has odd characters |

What the agent does with the result is in SKILL.md ("Projects: pair before you work"):
exit 10 is the user's decision, exit 11 is a clone the agent announces and runs.

### What a clone does

1. `project-clone` on the working side: `git clone -c core.autocrlf=input` from the
   project's `origin` URL (GitHub etc.; the working side needs its own credentials for
   it). If that fails, or there is no origin, it clones from the reasoning-side repository
   over SSH (remote `reasoning`) and adds `origin` with the URL.
2. The reasoning side records its working tree as a **snapshot**: a commit whose parent is
   HEAD and whose tree has every tracked and untracked, not ignored file with its exact
   bytes (made with a temporary index; nothing here changes).
3. `project-apply` on the working side fetches the snapshot, moves the branch (the
   reasoning side's) and HEAD to its parent, and writes its files: the clone now has the
   same commit, branch, uncommitted changes and untracked files as the reasoning side.
4. Register (`project-add`), `git-eol` (`core.autocrlf=input`), first sync (below).

A project folder that is not a git repository gets an empty folder on the working side;
Mutagen copies the files.

### Pairing with an existing folder

`pair.sh` refuses (exit 2) when the folder is another repository (a different origin, or
no shared history), when it is a git repository and this one is not (or the reverse), or
when it is already paired with another project.

Otherwise both sides are snapshotted (the working side's snapshot is pushed here as
`refs/local-offload/working/snapshot`) and their trees compared:

- **Same files:** paired as they are. If the commits differ, `git-align.sh` reports it
  afterwards.
- **Different files:** exit 12 with a `git diff --stat` (working → reasoning) and both
  commits. The user decides; `--keep reasoning` or `--keep working` then makes the other
  side match. On the side that gives way:
  - uncommitted work (including untracked files) is stashed:
    `git stash list` shows `local-offload: before pairing`;
  - its branch tip, if not an ancestor of the new HEAD, stays reachable as
    `local-offload-backup/<branch>-<yyyyMMdd-HHmmss>`;
  - branch and HEAD move to the kept side's, and the kept side's files are written.

Nothing is deleted; tell the user where their work went (stash, backup branch).

### First sync

The session is created in Mutagen `two-way-safe` mode and flushed once. Git-ignored files
(`.env`, local config) are not in the snapshots; if one exists on both sides with
different contents, Mutagen reports a conflict instead of letting the working side win.
`pair.sh` then exits 13 and lists them: `(alpha)` is the working side's copy, `(beta)` the
reasoning side's. Ask the user which to keep, delete the other, then
`work-task.sh --project <name> sync-create`. Without conflicts `pair.sh` recreates the
session as `two-way-resolved` (the mode every project runs in) and checks `git-align.sh`.

`node_modules` and `dist` are never synced: after pairing, install dependencies on the
working side (`work-task.sh --project <name> --cmd 'npm install'`).

## Sessions

- `start-bridge.ps1` (the desktop double-click) creates or resumes every project's session.
- From the reasoning side: `sync-status`, `sync-resume`, `sync-flush`, `sync-pause`,
  `sync-create` (recreates; `-SyncMode two-way-safe` for a cautious resync).
- `probe.ps1` shows one `sync:<name>` check per project.
