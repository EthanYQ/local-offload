#!/usr/bin/env bats
# pair.sh: status exits, the pairing sequence, refusals, and the paired-projects cache the
# SessionStart hook reads. The working side is a fake work-task.sh ($LOCAL_OFFLOAD_WORK_TASK)
# that answers each task with canned KEY=value output and logs every call.

load helpers

setup() {
  setup_fake_env
  PAIR="$REASONING_DIR/pair.sh"
  PROJECT="$BATS_TEST_TMPDIR/dev/my-app"
  mkdir -p "$PROJECT"
  CACHE="$HOME/.cache/local-offload/paired-projects"
  export FAKE_DIR="$BATS_TEST_TMPDIR/fake"
  export WORK_LOG="$BATS_TEST_TMPDIR/work.log"
  mkdir -p "$FAKE_DIR"
  : >"$WORK_LOG"
  # Fake work-task.sh: logs its arguments; answers task T (after an optional --project <name>)
  # with $FAKE_DIR/T.out and exits with $FAKE_DIR/T.exit (default 0). The first sync,
  # sync-create -SyncMode two-way-safe, reads sync-create-safe.*.
  cat >"$BATS_TEST_TMPDIR/bin/fake-work-task" <<'WORK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$WORK_LOG"
[[ "${1:-}" == --project ]] && shift 2
task="$1"
[[ "$task" == sync-create && " $* " == *" two-way-safe "* ]] && task=sync-create-safe
# A lookup of the base project's folder ($FAKE_BASE_B64) reads project-lookup-base.*.
[[ "$task" == project-lookup && -n "${FAKE_BASE_B64:-}" && " $* " == *" -ReasoningPathB64 $FAKE_BASE_B64 "* ]] && task=project-lookup-base
# A lookup of an explicit folder reads project-lookup-with.* when that exists.
[[ "$task" == project-lookup && " $* " == *" -WorkingPathB64 "* && -f "$FAKE_DIR/project-lookup-with.out" ]] && task=project-lookup-with
[[ -f "$FAKE_DIR/$task.out" ]] && cat "$FAKE_DIR/$task.out"
# Lookups report the mirror root unless the answer sets it, or FAKE_NO_MIRROR (an older side).
if [[ "$task" == project-lookup* && -z "${FAKE_NO_MIRROR:-}" ]] && ! grep -q '^MIRROR_ROOT=' "$FAKE_DIR/$task.out" 2>/dev/null; then
  printf 'MIRROR_ROOT=D:\\mirror\r\nMIRROR=D:\\mirror\\my-app\r\n'
fi
exit "$(cat "$FAKE_DIR/$task.exit" 2>/dev/null || echo 0)"
WORK
  chmod +x "$BATS_TEST_TMPDIR/bin/fake-work-task"
  export LOCAL_OFFLOAD_WORK_TASK="$BATS_TEST_TMPDIR/bin/fake-work-task"
  answer projects $'WORKING_DEV_ROOT=D:\\dev\r\nREASONING_DEV_ROOT=/dev-root\r\n'"PROJECT=my-app"$'\t'"$PROJECT"$'\tD:\\dev\\my-app\t5173\r\nPROJECT=other\t/srv/other dir\tD:\\dev\\other\t5174\r'
}

# answer <task> <output> [<exit code>]
answer() {
  printf '%s\n' "$2" >"$FAKE_DIR/$1.out"
  printf '%s' "${3:-0}" >"$FAKE_DIR/$1.exit"
}

# The task names the fake received, one per line, without "projects" (the cache refresh).
tasks_called() {
  sed -E 's/^--project [^ ]+ //' "$WORK_LOG" | awk '{print $1}' | grep -vx projects || true
}

b64url_of() { printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }

# A lookup for an unpaired project whose candidate folder holds files.
lookup_not_empty() {
  answer project-lookup $'PAIRED=\r\nPAIRED_HAS_GIT=0\r\nNAME_TAKEN=0\r\nCANDIDATE=D:\\dev\\my-app\r\nUSED_BY=\r\nEXISTS=1\r\nEMPTY=0\r\nIS_GIT=1\r\nBRANCH=main\r\nHEAD=0123456789abcdef0123456789abcdef01234567\r\nDIRTY=1\r'
}

prepare_moved() {
  answer project-prepare $'[local-offload] moved\r\nPREPARED=D:\\mirror\\my-app\r\nMOVED_TO=D:\\mirror\\my-app.local-offload-bak-20261210-120000\r'
}

# ---------------------------------------------------------------- --status

@test "--status: paired gives exit 0" {
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_REASONING=/x\r\nPAIRED_WORKING=D:\\dev\\my-app\r\nPAIRED_HAS_GIT=0\r'
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"paired: project my-app"* ]]
  [[ "$output" != *"project-detach-git"* ]]
}

@test "--status: paired with a working-side .git says to detach it" {
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_HAS_GIT=1\r'
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"--project my-app project-detach-git"* ]]
}

@test "--status: a non-empty folder of the same name gives exit 10 and offers --copy into the mirror root" {
  lookup_not_empty
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 10 ]
  [[ "$output" == *"git repository"*"uncommitted changes"* ]]
  [[ "$output" == *"pair.sh --copy (the default): pair with D:\\mirror\\my-app"* ]]
  [[ "$output" == *"another folder in D:\\mirror"* ]]
  [[ "$output" != *"local-offload-bak-"* ]]
  [[ "$output" == *"exit 14"*"1.0 GB"* ]]
}

@test "--status: no such folder, or an empty one, gives exit 11" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r\nEMPTY=0\r'
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 11 ]
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=1\r\nEMPTY=1\r'
  run "$PAIR" --status
  [ "$status" -eq 11 ]
}

# ---------------------------------------------------------------- --init (project init)

paired_lookup() {
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_REASONING=/x\r\nPAIRED_WORKING=D:\\dev\\my-app\r\nPAIRED_HAS_GIT=0\r'
}

@test "--init on a paired project resumes its session and exits 0" {
  paired_lookup
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup sync-resume " ]
  grep -qx -- "--project my-app sync-resume" "$WORK_LOG"
  [[ "$output" == *"Mutagen session watching"* ]]
}

@test "--init without a session creates it: safe first, then resolved" {
  paired_lookup
  answer sync-resume $'SESSION=missing\r\nno session' 1
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup sync-resume sync-create sync-create " ]
  [ "$(grep 'sync-create' "$WORK_LOG" | head -1)" = "--project my-app sync-create -SyncMode two-way-safe" ]
}

@test "--init with conflicts exits 13 and lists them" {
  paired_lookup
  answer sync-resume $'Conflicts:\n  .env' 2
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 13 ]
  [[ "$output" == *".env"* ]]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 0 ]
}

@test "--init when the resume fails otherwise exits 1 with the output" {
  paired_lookup
  answer sync-resume 'Status: Halted on root emptied' 1
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 1 ]
  [[ "$output" == *"Halted on root emptied"* ]]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 0 ]
}

@test "--init on an unpaired project answers as --status (10 or 11) and starts no sync" {
  lookup_not_empty
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 10 ]
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  run "$PAIR" --init
  [ "$status" -eq 11 ]
  [ "$(grep -c 'sync-' "$WORK_LOG")" -eq 0 ]
}

@test "--status never touches the sync" {
  paired_lookup
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [ "$(grep -c 'sync-' "$WORK_LOG")" -eq 0 ]
}

@test "--copy with --init is an error" {
  cd "$PROJECT"
  run "$PAIR" --init --copy
  [ "$status" -eq 1 ]
}

# ---------------------------------------------------------------- pairing

@test "--with a non-empty folder: prepare, add, safe sync, sync; prints MOVED_TO" {
  lookup_not_empty
  prepare_moved
  echo '{}' >"$PROJECT/package.json"
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup project-lookup project-prepare project-add sync-create sync-create " ]
  # the safe sync comes before the plain one
  [ "$(grep 'sync-create' "$WORK_LOG" | head -1)" = "--project my-app sync-create -SyncMode two-way-safe" ]
  [ "$(grep 'sync-create' "$WORK_LOG" | tail -1)" = "--project my-app sync-create" ]
  [[ "$output" == *"[ OK ]"*"D:\\mirror\\my-app.local-offload-bak-20261210-120000"* ]]
  [[ "$output" == *"npm install"* ]]
  grep -q "project-prepare -WorkingPathB64 $(b64url_of 'D:\mirror\my-app') -ReasoningPathB64 $(b64url_of "$PROJECT")" "$WORK_LOG"
}

@test "--clone pairs into the candidate folder through the same sequence" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  answer project-prepare $'PREPARED=D:\\dev\\my-app\r\nMOVED_TO=\r'
  cd "$PROJECT"
  run "$PAIR" --clone
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup project-lookup project-prepare project-add sync-create sync-create " ]
  [[ "$output" != *"moved"* ]]
}

@test "a REFUSED from prepare gives exit 2 and project-add is never called" {
  lookup_not_empty
  answer project-prepare $'REFUSED=D:\\dev\\my-app overlaps project other\r' 2
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 2 ]
  [[ "$output" == *"overlaps project other"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
}

@test "an ERROR from prepare gives exit 1" {
  lookup_not_empty
  answer project-prepare $'ERROR=file in use; close programs using D:\\dev\\my-app (an editor, a dev server) and retry\r' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"close programs using"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
}

@test "conflicts in the first sync give exit 13" {
  lookup_not_empty
  prepare_moved
  answer sync-create-safe $'Conflicts:\n  .env' 2
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 13 ]
  [[ "$output" == *".env"* ]]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 1 ]
}

@test "name taken or folder used by another project gives exit 2 before prepare" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nNAME_TAKEN=1\r'
  cd "$PROJECT"
  run "$PAIR" --clone
  [ "$status" -eq 2 ]
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nUSED_BY=other\r'
  run "$PAIR" --clone
  [ "$status" -eq 2 ]
  [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
}

@test "--keep working gives exit 2 with the message" {
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app' --keep working
  [ "$status" -eq 2 ]
  [[ "$output" == *"--keep is gone: the working-side folder is moved aside to a backup instead (see references/projects.md)"* ]]
  [ ! -s "$WORK_LOG" ]
}

@test "a folder that is not a git repository, with a Chinese name, pairs (paths as base64url)" {
  local dir="$BATS_TEST_TMPDIR/dev/测试 项目"
  mkdir -p "$dir"
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\测试 项目\r\nEXISTS=0\r\nMIRROR_ROOT=D:\\mirror\r\nMIRROR=D:\\mirror\\测试 项目\r'
  answer project-prepare $'PREPARED=D:\\mirror\\测试 项目\r\nMOVED_TO=\r'
  cd "$dir"
  run "$PAIR" --clone --name zh-test
  [ "$status" -eq 0 ]
  local r64 w64
  r64="$(b64url_of "$dir")" w64="$(b64url_of 'D:\mirror\测试 项目')"
  grep -qx "project-lookup -ReasoningPathB64 $r64" "$WORK_LOG"
  grep -qx "project-prepare -WorkingPathB64 $w64 -ReasoningPathB64 $r64" "$WORK_LOG"
  grep -qx "project-add -Project zh-test -WorkingPathB64 $w64 -ReasoningPathB64 $r64" "$WORK_LOG"
  [ "$(grep -c '项目' "$WORK_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- the paired-projects cache

@test "--status on a paired project writes the cache from projects" {
  answer project-lookup "PAIRED=my-app"
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [ "$(cat "$CACHE")" = "$PROJECT"$'\tmy-app\n/srv/other dir\tother' ]
}

@test "--status on an unpaired project writes the cache too" {
  answer project-lookup "CANDIDATE=D:\\dev\\my-app"
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 11 ]
  grep -qxF "$PROJECT"$'\tmy-app' "$CACHE"
}

@test "a successful pairing refreshes the cache" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  answer project-prepare $'PREPARED=D:\\dev\\my-app\r\nMOVED_TO=\r'
  cd "$PROJECT"
  run "$PAIR" --clone
  [ "$status" -eq 0 ]
  grep -qxF "$PROJECT"$'\tmy-app' "$CACHE"
}

@test "a failed projects call keeps the old cache" {
  answer project-lookup "PAIRED=my-app"
  answer projects "" 255
  mkdir -p "$(dirname "$CACHE")"
  echo "/old/path" >"$CACHE"
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [ "$(cat "$CACHE")" = /old/path ]
}

# ---------------------------------------------------------------- the name actually used

@test "--name taken by another project gives exit 2 before prepare" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r\nNAME_TAKEN=0\r'
  cd "$PROJECT"
  run "$PAIR" --clone --name other
  [ "$status" -eq 2 ]
  [[ "$output" == *"the name other is taken"* ]]
  [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
}

@test "a taken folder name with a free --name pairs" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r\nNAME_TAKEN=1\r'
  answer project-prepare $'PREPARED=D:\\dev\\my-app\r\nMOVED_TO=\r'
  cd "$PROJECT"
  run "$PAIR" --clone --name fresh
  [ "$status" -eq 0 ]
  grep -q "^project-add -Project fresh " "$WORK_LOG"
}

# ---------------------------------------------------------------- failures after a move

@test "a prepare ERROR with MOVED_TO names where the old contents are" {
  lookup_not_empty
  answer project-prepare $'MOVED_TO=D:\\mirror\\my-app.local-offload-bak-20261210-120000\r\nERROR=cannot create D:\\dev\\my-app: denied\r' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"[WARN]"*"old contents are in D:\\mirror\\my-app.local-offload-bak-20261210-120000"* ]]
  [[ "$output" == *"cannot create"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
}

@test "project-add failing after a move gives exit 1 and still names the backup" {
  lookup_not_empty
  prepare_moved
  answer project-add 'conflict' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"D:\\mirror\\my-app.local-offload-bak-20261210-120000"* ]]
  [[ "$output" == *"could not register"* ]]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 0 ]
}

@test "a prepare failure without ERROR (an older working side) suggests self-update and probe.sh" {
  lookup_not_empty
  answer project-prepare $'未知任务：project-prepare' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"self-update"* ]]
  [[ "$output" == *"reasoning/probe.sh"* ]]
}

@test "a first-sync failure other than conflicts says how to retry it" {
  lookup_not_empty
  prepare_moved
  answer sync-create-safe 'mutagen error' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"work-task.sh --project my-app sync-create -SyncMode two-way-safe"* ]]
}

@test "--name compares case-insensitively: My-App with my-app taken exits 2 before prepare" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r\nNAME_TAKEN=0\r'
  local dir="$BATS_TEST_TMPDIR/dev/elsewhere"
  mkdir -p "$dir"
  cd "$dir"
  run "$PAIR" --clone --name My-App
  [ "$status" -eq 2 ]
  [[ "$output" == *"the name My-App is taken"* ]]
  [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
}

@test "--status --name: a failed projects call warns and keeps exit 10 or 11; pairing dies" {
  answer projects "" 255
  lookup_not_empty
  cd "$PROJECT"
  run "$PAIR" --status --name fresh
  [ "$status" -eq 10 ]
  [[ "$output" == *"[WARN]"*"could not list the paired projects"* ]]
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  run "$PAIR" --status --name fresh
  [ "$status" -eq 11 ]
  run "$PAIR" --clone --name fresh
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not list the paired projects"* ]]
  [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- dangerous folders

@test "pairing \$HOME, a parent of it, the reasoning dev root or / gives exit 2 before any task" {
  export REASONING_DEV_ROOT="$BATS_TEST_TMPDIR/dev"
  local dir
  for dir in "$HOME" "$(dirname "$HOME")" "$REASONING_DEV_ROOT" /; do
    : >"$WORK_LOG"
    LOCAL_OFFLOAD_PROJECT_DIR="$dir" run "$PAIR" --clone
    [ "$status" -eq 2 ]
    [[ "$output" == *"Refused"* ]]
    [ -z "$(tasks_called)" ]
  done
}

@test "a project folder inside the reasoning dev root is not refused" {
  export REASONING_DEV_ROOT="$BATS_TEST_TMPDIR/dev"
  cd "$PROJECT"
  lookup_not_empty
  prepare_moved
  run "$PAIR" --with 'D:\mirror\my-app'
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------- --copy

# The lookup of the new folder: free and missing.
lookup_mirror() {
  answer project-lookup-with $'PAIRED=\r\nNAME_TAKEN=0\r\nCANDIDATE=D:\\mirror\\my-app\r\nUSED_BY=\r\nEXISTS=0\r\nEMPTY=0\r'
}

@test "--copy pairs with <mirror root>\\<name> and copies from the folder of the same name" {
  lookup_not_empty
  lookup_mirror
  answer project-prepare $'COPY_BYTES=314572800\r\nCOPIED_FROM=D:\\dev\\my-app\r\nCOPIED=node_modules;dist\r\nCOPY_WARNING=\r\nPREPARED=D:\\mirror\\my-app\r\nMOVED_TO=\r'
  echo '{}' >"$PROJECT/package.json"
  cd "$PROJECT"
  run "$PAIR" --copy
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup project-lookup project-prepare project-add sync-create sync-create " ]
  grep -qx "project-prepare -WorkingPathB64 $(b64url_of 'D:\mirror\my-app') -ReasoningPathB64 $(b64url_of "$PROJECT") -CopyFromB64 $(b64url_of 'D:\dev\my-app') -CopyLimitBytes 1073741824" "$WORK_LOG"
  grep -q "^project-add -Project my-app -WorkingPathB64 $(b64url_of 'D:\mirror\my-app') " "$WORK_LOG"
  [[ "$output" == *"D:\\dev\\my-app is unchanged"* ]]
  [[ "$output" == *"copied from D:\\dev\\my-app: node_modules, dist (300 MB)"* ]]
  [[ "$output" == *"node_modules came with the copy"* ]]
  [[ "$output" != *"moved"* ]]
}

@test "--copy-from with --with uses both paths" {
  lookup_not_empty
  answer project-lookup-with $'PAIRED=\r\nNAME_TAKEN=0\r\nCANDIDATE=D:\\mirror\\app-build\r\nUSED_BY=\r\nEXISTS=0\r'
  answer project-prepare $'COPIED=\r\nCOPY_WARNING=\r\nPREPARED=D:\\mirror\\app-build\r\nMOVED_TO=\r'
  cd "$PROJECT"
  run "$PAIR" --copy-from 'D:\src\app' --with 'D:\mirror\app-build'
  [ "$status" -eq 0 ]
  grep -qx "project-prepare -WorkingPathB64 $(b64url_of 'D:\mirror\app-build') -ReasoningPathB64 $(b64url_of "$PROJECT") -CopyFromB64 $(b64url_of 'D:\src\app') -CopyLimitBytes 1073741824" "$WORK_LOG"
  [[ "$output" == *"no node_modules or dist folder to copy"* ]]
}

@test "--copy with a partial copy warns and suggests npm install" {
  lookup_not_empty
  lookup_mirror
  answer project-prepare $'COPIED=dist\r\nCOPY_WARNING=node_modules (robocopy 8)\r\nPREPARED=D:\\mirror\\my-app\r\nMOVED_TO=\r'
  echo '{}' >"$PROJECT/package.json"
  cd "$PROJECT"
  run "$PAIR" --copy
  [ "$status" -eq 0 ]
  [[ "$output" == *"[WARN] copied only in part: node_modules (robocopy 8)"* ]]
  [[ "$output" == *"node_modules is not synced"*"npm install"* ]]
}

@test "--copy when the folder of the same name is missing exits 1 before prepare" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r\nEMPTY=0\r'
  cd "$PROJECT"
  run "$PAIR" --copy
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing to copy"* ]]
  [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
}

@test "--copy refused by prepare (the new folder holds files) exits 2" {
  lookup_not_empty
  lookup_mirror
  answer project-prepare $'REFUSED=D:\\mirror\\my-app is not empty\r' 2
  cd "$PROJECT"
  run "$PAIR" --copy
  [ "$status" -eq 2 ]
  [[ "$output" == *"not empty"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
}

@test "--copy over 1 GiB stops before anything is created, exits 14 and offers --large-ok" {
  lookup_not_empty
  lookup_mirror
  answer project-prepare $'COPY_BYTES=2684354560\r\nCOPY_TOO_LARGE=node_modules;dist\r' 3
  cd "$PROJECT"
  run "$PAIR" --copy
  [ "$status" -eq 14 ]
  [[ "$output" == *"would be 2.5 GB (node_modules, dist), over 1.0 GB"* ]]
  [[ "$output" == *"pair.sh --copy --large-ok: copy it anyway"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 0 ]
}

@test "--copy --large-ok sends no limit" {
  lookup_not_empty
  lookup_mirror
  answer project-prepare $'COPY_BYTES=2684354560\r\nCOPIED=node_modules\r\nCOPY_WARNING=\r\nPREPARED=D:\\mirror\\my-app\r\nMOVED_TO=\r'
  cd "$PROJECT"
  run "$PAIR" --copy --large-ok
  [ "$status" -eq 0 ]
  grep -qx "project-prepare -WorkingPathB64 $(b64url_of 'D:\mirror\my-app') -ReasoningPathB64 $(b64url_of "$PROJECT") -CopyFromB64 $(b64url_of 'D:\dev\my-app')" "$WORK_LOG"
  [[ "$output" == *"(2.5 GB)"* ]]
}

@test "--large-ok without --copy is an error" {
  cd "$PROJECT"
  run "$PAIR" --clone --large-ok
  [ "$status" -eq 1 ]
  [ -z "$(tasks_called)" ]
}

@test "--copy with --status or --clone is an error" {
  cd "$PROJECT"
  run "$PAIR" --copy --status
  [ "$status" -eq 1 ]
  run "$PAIR" --clone --copy
  [ "$status" -eq 1 ]
  [ -z "$(tasks_called)" ]
}

@test "--copy on a paired project does nothing" {
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_REASONING=/x\r\nPAIRED_WORKING=D:\\mirror\\my-app\r\nPAIRED_HAS_GIT=0\r'
  cd "$PROJECT"
  run "$PAIR" --copy
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]]
  [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- the mirror root

@test "--with a folder outside the mirror root is refused before prepare" {
  lookup_not_empty
  cd "$PROJECT"
  for path in 'D:\dev\my-app' 'D:\mirror' 'D:\mirror-other\my-app' 'E:\build\app'; do
    : >"$WORK_LOG"
    run "$PAIR" --with "$path"
    [ "$status" -eq 2 ]
    [[ "$output" == *"not in the mirror root D:\\mirror"* ]]
    [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
  done
  # case-insensitive, as on Windows
  answer project-prepare $'PREPARED=d:\\MIRROR\\my-app\r\nMOVED_TO=\r'
  run "$PAIR" --with 'd:\MIRROR\my-app'
  [ "$status" -eq 0 ]
}

@test "--clone pairs with <mirror root>\\<name>, not the dev folder" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  answer project-prepare $'PREPARED=D:\\mirror\\my-app\r\nMOVED_TO=\r'
  cd "$PROJECT"
  run "$PAIR" --clone
  [ "$status" -eq 0 ]
  grep -q "^project-prepare -WorkingPathB64 $(b64url_of 'D:\mirror\my-app') " "$WORK_LOG"
  grep -q "^project-add -Project my-app -WorkingPathB64 $(b64url_of 'D:\mirror\my-app') " "$WORK_LOG"
}

@test "an older working side without a mirror root: pairing stops and asks for self-update" {
  export FAKE_NO_MIRROR=1
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  cd "$PROJECT"
  run "$PAIR" --clone
  [ "$status" -eq 1 ]
  [[ "$output" == *"self-update"* ]]
  [ "$(grep -c project-prepare "$WORK_LOG")" -eq 0 ]
}

@test "a paired project outside the mirror root: --status warns and names --relocate" {
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_WORKING=D:\\dev\\my-app\r\nPAIRED_OUTSIDE=1\r\nMIRROR_ROOT=D:\\mirror\r'
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"outside the mirror root D:\\mirror: pair.sh --relocate"* ]]
}

@test "--relocate moves the folder, then creates the sync (safe first)" {
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_WORKING=D:\\dev\\my-app\r\nPAIRED_OUTSIDE=1\r'
  answer project-relocate $'RELOCATED_FROM=D:\\dev\\my-app\r\nRELOCATED_TO=D:\\mirror\\my-app\r'
  cd "$PROJECT"
  run "$PAIR" --relocate
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup project-relocate sync-create sync-create " ]
  grep -qx -- "--project my-app project-relocate" "$WORK_LOG"
  [ "$(grep 'sync-create' "$WORK_LOG" | head -1)" = "--project my-app sync-create -SyncMode two-way-safe" ]
  [[ "$output" == *"moved D:\\dev\\my-app to D:\\mirror\\my-app"* ]]
}

@test "--relocate: already inside, refused, failed, not paired" {
  cd "$PROJECT"
  answer project-lookup $'PAIRED=my-app\r'
  answer project-relocate $'RELOCATED=already\r\nRELOCATED_TO=D:\\mirror\\my-app\r'
  run "$PAIR" --relocate
  [ "$status" -eq 0 ]
  [[ "$output" == *"already in the mirror root"* ]]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 0 ]
  answer project-relocate $'REFUSED=D:\\mirror\\my-app is not empty\r' 2
  run "$PAIR" --relocate
  [ "$status" -eq 2 ]
  [[ "$output" == *"not empty"* ]]
  answer project-relocate $'ERROR=file in use\r' 1
  run "$PAIR" --relocate
  [ "$status" -eq 1 ]
  [[ "$output" == *"file in use"* ]]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 0 ]
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  run "$PAIR" --relocate
  [ "$status" -eq 1 ]
  [[ "$output" == *"not paired"* ]]
}

# ---------------------------------------------------------------- workspaces (git worktrees)

# A git repository at $PROJECT with one commit, and a linked worktree $1 of it.
make_worktree() {
  git -C "$PROJECT" init -q
  git -C "$PROJECT" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  local branch
  branch="wt-$(basename "$1")"
  git -C "$PROJECT" worktree add -q "$1" -b "${branch// /-}"
}

base_paired() {
  export FAKE_BASE_B64
  FAKE_BASE_B64="$(b64url_of "$(cd "$PROJECT" && pwd -P)")"
  answer project-lookup-base "PAIRED=my-app"$'\r\nPAIRED_REASONING='"$(cd "$PROJECT" && pwd -P)"$'\r\nPAIRED_WORKING=D:\\mirror\\my-app\r\nPAIRED_IGNORES=\r'
  answer project-lookup $'PAIRED=\r\nNAME_TAKEN=0\r\nCANDIDATE=D:\\dev\\x\r\nEXISTS=0\r'
  answer project-prepare $'PREPARED=D:\\mirror\\my-app-eth-60\r\nMOVED_TO=\r\nCOPIED=node_modules\r\nCOPY_BYTES=10\r'
  answer project-add $'DEV_SERVER_PORT=5179\r\nPORTS=dev:5179,api:8788\r'
}

@test "--init in a worktree of a paired project pairs it as a workspace of its own" {
  local tree="$BATS_TEST_TMPDIR/dev/eth-60"
  make_worktree "$tree"
  base_paired
  cd "$tree"
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  [[ "$output" == *"a git worktree of project my-app: pairing it as workspace my-app-eth-60"* ]]
  [[ "$output" == *"registered workspace my-app-eth-60 (a worktree of my-app)"* ]]
  [[ "$output" == *"dev:5179,api:8788"* ]]
  grep -q "^project-prepare -WorkingPathB64 $(b64url_of 'D:\mirror\my-app-eth-60') .* -Base my-app -CopyFromB64 $(b64url_of 'D:\mirror\my-app')" "$WORK_LOG"
  grep -q "^project-add -Project my-app-eth-60 .* -Base my-app$" "$WORK_LOG"
  grep -q '^--project my-app-eth-60 sync-create -SyncMode two-way-safe$' "$WORK_LOG"
  # The worktree lies outside the base's folder: the base's sync is not touched.
  ! grep -q '^--project my-app sync-create' "$WORK_LOG"
}

@test "a worktree whose folder starts with the base's name keeps it" {
  local tree="$BATS_TEST_TMPDIR/dev/my-app-eth-60"
  make_worktree "$tree"
  base_paired
  cd "$tree"
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  grep -q '^project-add -Project my-app-eth-60 ' "$WORK_LOG"
}

@test "--status in an unpaired worktree names the workspace --init would make (exit 11)" {
  local tree="$BATS_TEST_TMPDIR/dev/eth-60"
  make_worktree "$tree"
  base_paired
  cd "$tree"
  run "$PAIR" --status
  [ "$status" -eq 11 ]
  [[ "$output" == *"a git worktree of project my-app"* ]]
  [[ "$output" == *"pair.sh --init pairs it as workspace my-app-eth-60"* ]]
  ! grep -q '^project-prepare' "$WORK_LOG"
}

@test "a worktree inside its repository is refused, with the git worktree move command" {
  make_worktree "$PROJECT/.claude/worktrees/eth-60"
  base_paired
  cd "$PROJECT/.claude/worktrees/eth-60"
  run "$PAIR" --init
  [ "$status" -eq 2 ]
  [[ "$output" == *"lies inside its repository"* ]]
  [[ "$output" == *"worktree move '$(cd "$PROJECT" && pwd -P)/.claude/worktrees/eth-60' '$BATS_TEST_TMPDIR/dev/my-app-eth-60'"* ]]
  ! grep -q '^project-prepare' "$WORK_LOG"
}

@test "an older nested worktree can still be unpaired" {
  make_worktree "$PROJECT/wt/eth 60"
  answer project-lookup "PAIRED=my-app-eth-60"$'\r\nPAIRED_REASONING='"$(cd "$PROJECT/wt/eth 60" && pwd -P)"$'\r'
  answer project-remove $'done\r'
  cd "$PROJECT/wt/eth 60"
  run "$PAIR" --unpair
  [ "$status" -eq 0 ]
  grep -q '^project-remove -Project my-app-eth-60$' "$WORK_LOG"
}

@test "worktrees under .claude/ are not added: .claude is never synced" {
  make_worktree "$PROJECT/.claude/worktrees/x"
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_IGNORES=\r'
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  ! grep -q 'IgnoreB64' "$WORK_LOG"
}

@test "--init in a paired project with a new nested worktree makes its sync again without it" {
  make_worktree "$PROJECT/trees/one"
  answer project-lookup $'PAIRED=my-app\r\nPAIRED_IGNORES=\r'
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  grep -q "^--project my-app sync-create -SyncMode two-way-safe -IgnoreB64 $(b64url_of 'trees/one')$" "$WORK_LOG"
  : >"$WORK_LOG"
  # Already left out: nothing to do.
  answer project-lookup "PAIRED=my-app"$'\r\nPAIRED_IGNORES='"$(b64url_of 'trees/one')"$'\r'
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  ! grep -q 'sync-create' "$WORK_LOG"
}

@test "--unpair removes the pairing; --delete-mirror deletes the working-side folder" {
  answer project-lookup $'PAIRED=my-app\r'
  answer project-remove $'MIRROR_DELETED=D:\\mirror\\my-app\r'
  cd "$PROJECT"
  run "$PAIR" --unpair --delete-mirror
  [ "$status" -eq 0 ]
  [[ "$output" == *'deleted D:\mirror\my-app'* ]]
  grep -q '^project-remove -Project my-app -DeleteMirror$' "$WORK_LOG"
  : >"$WORK_LOG"
  answer project-remove $'done\r'
  run "$PAIR" --unpair
  [ "$status" -eq 0 ]
  grep -q '^project-remove -Project my-app$' "$WORK_LOG"
  run "$PAIR" --status --delete-mirror
  [ "$status" -ne 0 ]
}

@test "--prune unpairs worktree workspaces whose folder is gone and leaves other projects" {
  answer projects "PROJECT=gone-wt"$'\t'"$BATS_TEST_TMPDIR/nope/wt"$'\tD:\\mirror\\gone-wt\t5180\tdev:5180\tmy-app\r\n'"PROJECT=gone-main"$'\t'"$BATS_TEST_TMPDIR/nope/main"$'\tD:\\mirror\\gone-main\t5181\tdev:5181\t-\r\n'"PROJECT=my-app"$'\t'"$PROJECT"$'\tD:\\mirror\\my-app\t5174\tdev:5174\t-\r'
  answer project-remove $'MIRROR_DELETED=D:\\mirror\\gone-wt\r'
  cd "$BATS_TEST_TMPDIR"
  run "$PAIR" --prune
  [ "$status" -eq 0 ]
  [[ "$output" == *'unpaired workspace gone-wt; deleted D:\mirror\gone-wt'* ]]
  [[ "$output" == *"project gone-main"*"not a worktree workspace"* ]]
  [ "$(grep -c '^project-remove' "$WORK_LOG")" -eq 1 ]
  grep -q '^project-remove -Project gone-wt -DeleteMirror$' "$WORK_LOG"
}

@test "--init warns about worktree workspaces whose folder is gone" {
  answer project-lookup $'PAIRED=my-app\r'
  answer projects "PROJECT=my-app"$'\t'"$PROJECT"$'\tD:\\mirror\\my-app\t5174\tdev:5174\t-\r\n'"PROJECT=old-wt"$'\t'"$BATS_TEST_TMPDIR/nope"$'\tD:\\mirror\\old-wt\t5180\tdev:5180\tmy-app\r'
  cd "$PROJECT"
  run "$PAIR" --init
  [ "$status" -eq 0 ]
  [[ "$output" == *"worktree workspaces whose folder is gone: old-wt"*"pair.sh --prune"* ]]
}
