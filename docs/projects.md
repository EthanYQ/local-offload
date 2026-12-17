# Projects and pairing

How pairing, project selection and project sync work, for people who maintain or debug the bridge (English). The agent reads the short version, [references/projects.md](../references/projects.md).

The bridge serves any number of projects. A project is a folder on the reasoning side
**paired** with a folder on the working side. Each pair has its own Mutagen session
(`local-offload-<hash of the working path>`). The git repository lives only on the
reasoning side; the working-side folder is a build mirror without `.git` (see "Git" in
[SKILL.md](../SKILL.md)).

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
- `devServerPort`, `tasks` and `services` per project are optional; project `tasks` and
  `services` override the top-level ones with the same name. `pair.sh` (`project-add`)
  gives a new project a `devServerPort` that no other project or service uses.
- `maxServices` (top level, optional): how many services may run at once; unset or 0: no
  limit. Services: [tasks.md](tasks.md#services).
- `pair.sh` edits the list (through `project-add`); nothing else needs to. To remove a
  pair: `work-task.sh project-remove -Project <name>` (ends its session; both folders stay).

## Which project a call uses

`work-task.sh` sends the git top level of the current directory (or the directory). The
working side runs project tasks (`--cmd`, config tasks, `svc-*`, `dev-*`, `sync-*`) in the
paired project containing it. `--project <name>` (or `LOCAL_OFFLOAD_PROJECT=<name>`) picks
one by name. A folder in no paired project gives exit 4 and `UNPAIRED=<folder>`; `--cmd`
then runs in the user's home folder instead, so nothing lands in the wrong project.

Services of all projects run side by side (`svc-list`). Two services on the same port
replace each other: projects paired before v1.5.0 share the top-level `devServerPort`, so
their dev servers still take turns until one gets its own port.

## Pairing: `reasoning/pair.sh`

Run it in the project folder on the reasoning side.

| Command | Does |
| --- | --- |
| `pair.sh --init` | project init, run when the skill starts work in the project: paired → resume its Mutagen session, or create it (two-way-safe first, as below) when there is none; exit 0 once it watches, 13 conflicts, 1 error. Not paired → exactly as `--status`. Starting the bridge starts no project session |
| `pair.sh --status` | exit 0 paired / 10 not paired, a non-empty folder of the same name exists under `workingDevRoot` (`pair.sh --copy` is the default then) / 11 not paired, no such folder or an empty one. Prints what the working-side folder holds (a git repository? uncommitted changes?). When paired and the working-side folder still has a `.git`, prints the `project-detach-git` command |
| `pair.sh --clone` | pair with `workingDevRoot\<name>` |
| `pair.sh --with '<path>'` | pair with that working-side folder |
| `pair.sh --copy` | pair with a new folder `<name>-mirror`, copying `node_modules` and `dist` (below); `--large-ok` copies more than 1 GiB |
| `--name <name>` | project name when the folder name is taken or has characters other than `A-Z a-z 0-9 . _ -` |

`--keep` is gone and exits 2. The reasoning-side folder need not be a git repository or have
commits.

What the agent does with the result is in [references/projects.md](../references/projects.md):
exit 10 and exit 11 are pairings the agent announces and runs (`--copy`, `--clone`); exit 14 is the user's decision.

### What pairing does

1. `project-prepare` on the working side. A missing folder is created. A folder that holds
   anything (files, a `.git`) is moved as a whole to the sibling
   `<path>.local-offload-bak-<yyyyMMdd-HHmmss>`, and an empty folder takes its place;
   `pair.sh` prints the backup path: "moved the folder's old contents to <folder>
   (nothing deleted)", or "the folder's old contents are in <folder>" when pairing then fails. Services running in that
   folder are stopped first. Nothing is deleted: tell the user where the old files went.
2. `project-add` registers the pair in `config.local.json`.
3. First sync (below), then the session runs as `two-way-resolved`.
4. The `npm install` hint, when the project has a `package.json` (with `--copy`, only when
   no `node_modules` was copied).

### Pairing with a copy (`--copy`)

For a working-side checkout the user keeps using (its own `.git`, its own `node_modules`):
`pair.sh --copy` pairs with a new folder `<workingDevRoot>\<name>-mirror` (or `--with
'<path>'`); `--copy-from '<path>'` names another checkout to copy from. Nothing is moved:
the new folder must be missing or empty (`REFUSED=` otherwise). `project-prepare
-CopyFromB64` creates it and copies the checkout's `node_modules` and `dist` folders (at any
depth, never inside `.git`) to the same places with `robocopy`; links (pnpm, workspaces) stay
links. A link whose absolute target lies inside the checkout (pnpm's junctions) is pointed at
the same place in the new folder; other links still point where the originals point. A link
that cannot be changed is counted in `COPY_WARNING=`. It prints `COPIED=` (the folders, `;`
between them) and `COPY_WARNING=` (folders copied only in part; pairing goes on and
`pair.sh` suggests `npm install`).

Before anything is created, `project-prepare` adds up the size of those folders
(`COPY_BYTES=`; links are not followed). `pair.sh` passes `-CopyLimitBytes` 1 GiB: over
it, `project-prepare` prints `COPY_TOO_LARGE=` (the folders) and exits 3, and `pair.sh`
prints the size and exits 14 with nothing created. `pair.sh --copy --large-ok` copies anyway. Everything else, the sources included, comes from this
side in the first sync, so a stale checkout never syncs files back here. The checkout
itself is read only: it stays a normal git repository.

Exit codes: 0 paired; 2 refused (the folder is a file, overlaps a paired project's folder,
this reasoning-side folder is already paired, or the name is taken); 14 the copy is over
1 GiB (`--large-ok`); 13 first-sync
conflicts; 1 an error, for example a file in the old folder held open by an editor or a dev
server (`project-prepare` prints `ERROR=…`; close that program and rerun).

### First sync

The session is created in Mutagen `two-way-safe` mode and flushed once. The working-side
folder starts empty, so conflicts are rare; a file that exists on both sides with different
contents is reported instead of letting the working side win. `pair.sh` then exits 13 and
lists them: `(alpha)` is the working side's copy, `(beta)` the reasoning side's. Ask the user
which to keep, delete the other, then `work-task.sh --project <name> sync-create`. Without
conflicts `pair.sh` recreates the session as `two-way-resolved` (the mode every project
runs in).

### A working-side `.git` from an earlier version

Projects paired before single-repository pairing still have a `.git` in the working-side
folder. `probe.sh` warns `working-git` for the current project. First check that the
working-side repository holds nothing missing on this side (commits not pushed anywhere);
push those first. Then `work-task.sh --project <name> project-detach-git` moves that `.git`
to `%USERPROFILE%\.local-offload\git-backups\<name>-<yyyyMMdd-HHmmss>\.git` and prints the
path (`MOVED_TO`).

`node_modules` and `dist` are never synced: after pairing, install dependencies on the
working side (`work-task.sh --project <name> --cmd 'npm install'`).

## Sessions

- The bridge is global: `start-bridge.ps1` (the desktop double-click) starts only the Mutagen
  daemon (in the desktop session, so sessions created over SSH work), never a project's
  session. `stop-bridge.ps1` (and the idle close) pauses every project's session.
- `pair.sh --init` in the project folder (project init) resumes the project's session, or
  creates it when there is none (`sync-resume` prints `SESSION=missing` then).
- From the reasoning side: `sync-status`, `sync-resume`, `sync-flush`, `sync-pause`,
  `sync-create` (recreates; `-SyncMode two-way-safe` for a cautious resync).
- `probe.ps1` shows one `sync:<name>` check per project; a paused or missing session is
  `info` (normal until that project's next init).
