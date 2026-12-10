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
[[ -f "$FAKE_DIR/$task.out" ]] && cat "$FAKE_DIR/$task.out"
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
  answer project-prepare $'[local-offload] moved\r\nPREPARED=D:\\dev\\my-app\r\nMOVED_TO=D:\\dev\\my-app.local-offload-bak-20261210-120000\r'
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

@test "--status: a non-empty folder of the same name gives exit 10 and says it is moved aside" {
  lookup_not_empty
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 10 ]
  [[ "$output" == *"git repository"*"uncommitted changes"* ]]
  [[ "$output" == *"backup folder"* ]]
  [[ "$output" == *"local-offload-bak-"* ]]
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

# ---------------------------------------------------------------- pairing

@test "--with a non-empty folder: prepare, add, safe sync, sync; prints MOVED_TO" {
  lookup_not_empty
  prepare_moved
  echo '{}' >"$PROJECT/package.json"
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup project-prepare project-add sync-create sync-create " ]
  # the safe sync comes before the plain one
  [ "$(grep 'sync-create' "$WORK_LOG" | head -1)" = "--project my-app sync-create -SyncMode two-way-safe" ]
  [ "$(grep 'sync-create' "$WORK_LOG" | tail -1)" = "--project my-app sync-create" ]
  [[ "$output" == *"[ OK ]"*"D:\\dev\\my-app.local-offload-bak-20261210-120000"* ]]
  [[ "$output" == *"npm install"* ]]
  grep -q "project-prepare -WorkingPathB64 $(b64url_of 'D:\dev\my-app') -ReasoningPathB64 $(b64url_of "$PROJECT")" "$WORK_LOG"
}

@test "--clone pairs into the candidate folder through the same sequence" {
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\my-app\r\nEXISTS=0\r'
  answer project-prepare $'PREPARED=D:\\dev\\my-app\r\nMOVED_TO=\r'
  cd "$PROJECT"
  run "$PAIR" --clone
  [ "$status" -eq 0 ]
  [ "$(tasks_called | tr '\n' ' ')" = "project-lookup project-prepare project-add sync-create sync-create " ]
  [[ "$output" != *"moved"* ]]
}

@test "a REFUSED from prepare gives exit 2 and project-add is never called" {
  lookup_not_empty
  answer project-prepare $'REFUSED=D:\\dev\\my-app overlaps project other\r' 2
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
  [ "$status" -eq 2 ]
  [[ "$output" == *"overlaps project other"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
}

@test "an ERROR from prepare gives exit 1" {
  lookup_not_empty
  answer project-prepare $'ERROR=file in use; close programs using D:\\dev\\my-app (an editor, a dev server) and retry\r' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"close programs using"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
}

@test "conflicts in the first sync give exit 13" {
  lookup_not_empty
  prepare_moved
  answer sync-create-safe $'Conflicts:\n  .env' 2
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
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
  run "$PAIR" --with 'D:\dev\my-app' --keep working
  [ "$status" -eq 2 ]
  [[ "$output" == *"--keep is gone: the working-side folder is moved aside to a backup instead (see references/projects.md)"* ]]
  [ ! -s "$WORK_LOG" ]
}

@test "a folder that is not a git repository, with a Chinese name, pairs (paths as base64url)" {
  local dir="$BATS_TEST_TMPDIR/dev/测试 项目"
  mkdir -p "$dir"
  answer project-lookup $'PAIRED=\r\nCANDIDATE=D:\\dev\\测试 项目\r\nEXISTS=0\r'
  answer project-prepare $'PREPARED=D:\\dev\\测试 项目\r\nMOVED_TO=\r'
  cd "$dir"
  run "$PAIR" --clone --name zh-test
  [ "$status" -eq 0 ]
  local r64 w64
  r64="$(b64url_of "$dir")" w64="$(b64url_of 'D:\dev\测试 项目')"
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
  answer project-prepare $'MOVED_TO=D:\\dev\\my-app.local-offload-bak-20261210-120000\r\nERROR=cannot create D:\\dev\\my-app: denied\r' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"[WARN]"*"old contents are in D:\\dev\\my-app.local-offload-bak-20261210-120000"* ]]
  [[ "$output" == *"cannot create"* ]]
  [ "$(grep -c project-add "$WORK_LOG")" -eq 0 ]
}

@test "project-add failing after a move gives exit 1 and still names the backup" {
  lookup_not_empty
  prepare_moved
  answer project-add 'conflict' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"D:\\dev\\my-app.local-offload-bak-20261210-120000"* ]]
  [[ "$output" == *"could not register"* ]]
  [ "$(grep -c sync-create "$WORK_LOG")" -eq 0 ]
}

@test "a prepare failure without ERROR (an older working side) suggests self-update and probe.sh" {
  lookup_not_empty
  answer project-prepare $'未知任务：project-prepare' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
  [ "$status" -eq 1 ]
  [[ "$output" == *"self-update"* ]]
  [[ "$output" == *"reasoning/probe.sh"* ]]
}

@test "a first-sync failure other than conflicts says how to retry it" {
  lookup_not_empty
  prepare_moved
  answer sync-create-safe 'mutagen error' 1
  cd "$PROJECT"
  run "$PAIR" --with 'D:\dev\my-app'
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
  run "$PAIR" --with 'D:\dev\my-app'
  [ "$status" -eq 0 ]
}
