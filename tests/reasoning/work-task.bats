#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load helpers

setup() {
  setup_fake_env
  WORK_TASK="$REASONING_DIR/work-task.sh"
  REPO="$BATS_TEST_TMPDIR/x/a b"
  mkdir -p "$REPO"
  git -C "$REPO" init -q
  cd "$REPO"
}

b64url_of() { printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }

@test "a task sends -Task and the project path as base64url, and no -ReasoningHead" {
  git -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  run "$WORK_TASK" typecheck
  [ "$status" -eq 0 ]
  local cmd
  cmd="$(last_ssh_cmdline)"
  [[ "$cmd" == *" -Task typecheck"* ]]
  [[ "$cmd" == *" -ReasoningPathB64 $(b64url_of "$(pwd -P)")"* ]]
  [[ "$cmd" != *"-ReasoningHead"* ]]
}

@test "--cmd sends the text as -CommandBase64" {
  run "$WORK_TASK" --cmd 'Get-ChildItem'
  [ "$status" -eq 0 ]
  local cmd b64
  cmd="$(last_ssh_cmdline)"
  [[ "$cmd" == *" -CommandBase64 $(printf '%s' 'Get-ChildItem' | base64 -w0)"* ]]
  b64="$(sed -E 's/.*-CommandBase64 ([^ ]+).*/\1/' <<<"$cmd")"
  [ "$(printf '%s' "$b64" | base64 -d)" = 'Get-ChildItem' ]
}

@test "--cmd - reads stdin and round-trips a single quote" {
  run "$WORK_TASK" --cmd - <<<"a'b"
  [ "$status" -eq 0 ]
  local b64
  b64="$(sed -E 's/.*-CommandBase64 ([^ ]+).*/\1/' <<<"$(last_ssh_cmdline)")"
  [ "$(printf '%s' "$b64" | base64 -d)" = "a'b" ]
}

@test "--cmd - with an empty script fails without calling ssh" {
  run "$WORK_TASK" --cmd - </dev/null
  [ "$status" -ne 0 ]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "--cmd with an empty argument fails without calling ssh" {
  run "$WORK_TASK" --cmd ''
  [ "$status" -ne 0 ]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "an unsafe task argument is rejected" {
  run "$WORK_TASK" build 'a b'
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unsafe argument"* ]]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "a bad project name is rejected" {
  run "$WORK_TASK" --project 'x;y' build
  [ "$status" -ne 0 ]
  [[ "$output" == *"Bad project name"* ]]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "self-update sends neither -ReasoningPathB64 nor -Project" {
  run "$WORK_TASK" self-update
  [ "$status" -eq 0 ]
  local cmd
  cmd="$(last_ssh_cmdline)"
  [[ "$cmd" == *" -Task self-update"* ]]
  [[ "$cmd" != *-ReasoningPathB64* ]]
  [[ "$cmd" != *-Project* ]]
}

@test "--project sends -Project and no path" {
  run "$WORK_TASK" --project demo dev-start
  [ "$status" -eq 0 ]
  local cmd
  cmd="$(last_ssh_cmdline)"
  [[ "$cmd" == *" -Project demo"* ]]
  [[ "$cmd" != *-ReasoningPathB64* ]]
}

@test "--project with a project-* task sends -Project once and no path" {
  run "$WORK_TASK" --project demo project-detach-git
  [ "$status" -eq 0 ]
  local cmd
  cmd="$(last_ssh_cmdline)"
  [[ "$cmd" == *" -Task project-detach-git -Project demo"* ]]
  [[ "$cmd" != *-ReasoningPathB64* ]]
  run "$WORK_TASK" --project demo project-remove -Project other
  [ "$(grep -o -- '-Project' <<<"$(last_ssh_cmdline)" | wc -l)" -eq 1 ]
  run "$WORK_TASK" --project demo self-update
  [[ "$(last_ssh_cmdline)" != *-Project* ]]
}

@test "the exit code of the working side is passed through" {
  fake_ssh_exit 7
  run "$WORK_TASK" projects
  [ "$status" -eq 7 ]
}

@test "--list treats exit 1 as success" {
  fake_ssh_exit 1
  run "$WORK_TASK" --list
  [ "$status" -eq 0 ]
  [[ "$(last_ssh_cmdline)" == *"-Task __list__"* ]]
}

@test "an unknown-parameter error from the working side adds an older-protocol hint" {
  fake_ssh_stderr "A parameter cannot be found that matches parameter name 'X'."
  fake_ssh_exit 1
  run "$WORK_TASK" typecheck
  [ "$status" -eq 1 ]
  [[ "$output" == *"A parameter cannot be found"* ]]
  [[ "$output" == *"older protocol: run reasoning/probe.sh"* ]]
  [ "$(ssh_call_count)" -eq 1 ]
}

@test "other errors from the working side get no older-protocol hint" {
  fake_ssh_stderr "something else failed"
  fake_ssh_exit 1
  run "$WORK_TASK" typecheck
  [ "$status" -eq 1 ]
  [[ "$output" != *"older protocol"* ]]
}

@test "tasks and --cmd send -WatchCaller; self-update does not" {
  run "$WORK_TASK" --cmd 'x'
  [[ "$(last_ssh_cmdline)" == *" -WatchCaller"* ]]
  run "$WORK_TASK" chrome-status
  [[ "$(last_ssh_cmdline)" == *" -WatchCaller"* ]]
  run "$WORK_TASK" self-update
  [[ "$(last_ssh_cmdline)" != *"-WatchCaller"* ]]
}

@test "--timeout sends -TimeoutSec, before or after --project" {
  run "$WORK_TASK" --timeout 30 build
  [ "$status" -eq 0 ]
  [[ "$(last_ssh_cmdline)" == *" -TimeoutSec 30"* ]]
  run "$WORK_TASK" --project p --timeout 5 --cmd 'x'
  [ "$status" -eq 0 ]
  [[ "$(last_ssh_cmdline)" == *" -TimeoutSec 5"* ]]
  [[ "$(last_ssh_cmdline)" == *" -Project p"* ]]
  run "$WORK_TASK" --timeout 7 --project p build
  [[ "$(last_ssh_cmdline)" == *" -TimeoutSec 7"* && "$(last_ssh_cmdline)" == *" -Project p"* ]]
}

@test "--timeout rejects bad values without calling ssh" {
  for v in 0 -1 abc 604801 1.5; do
    run "$WORK_TASK" --timeout "$v" build
    [ "$status" -ne 0 ]
    [[ "$output" == *"--timeout takes"* ]]
  done
  run "$WORK_TASK" --timeout 5
  [ "$status" -ne 0 ]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "the exit code 124 of a timed-out run is passed through" {
  fake_ssh_exit 124
  run "$WORK_TASK" --timeout 1 build
  [ "$status" -eq 124 ]
}

@test "an older working side without -WatchCaller gets the call again without it" {
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
[[ "${1:-}" == -O ]] && exit 0
printf '%s\n' "${!#}" >>"$FAKE_SSH_LOG"
if [[ "${!#}" == *-WatchCaller* ]]; then
  echo "A parameter cannot be found that matches parameter name 'WatchCaller'." >&2
  exit 1
fi
echo ran
SSH
  run "$WORK_TASK" build
  [ "$status" -eq 0 ]
  [ "$(ssh_call_count)" -eq 2 ]
  [[ "$(last_ssh_cmdline)" != *"-WatchCaller"* ]]
  [[ "$output" == *"no caller watchdog"* ]]
  [[ "$output" == *"ran"* ]]
  [[ "$output" != *"run reasoning/probe.sh"* ]]
}

@test "ssh's standard input stays open while work-task.sh runs and closes when it is killed" {
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
[[ "${1:-}" == -O ]] && exit 0
# No end of file within 1 s: the input is held open.
read -r -t 1 _; echo "first-read=$?" >"$BATS_TEST_TMPDIR/stdin.state"
cat >/dev/null
echo eof >>"$BATS_TEST_TMPDIR/stdin.state"
sleep 5
SSH
  export BATS_TEST_TMPDIR
  "$WORK_TASK" build >/dev/null 2>&1 &
  local pid=$!
  for _ in $(seq 30); do [[ -s "$BATS_TEST_TMPDIR/stdin.state" ]] && break; sleep 0.1; done
  sleep 0.2
  [[ "$(cat "$BATS_TEST_TMPDIR/stdin.state")" == "first-read=142" ]]
  kill -9 "$pid"
  for _ in $(seq 30); do grep -q eof "$BATS_TEST_TMPDIR/stdin.state" && break; sleep 0.1; done
  pkill -f "$BATS_TEST_TMPDIR/bin/ssh" || true
  grep -q eof "$BATS_TEST_TMPDIR/stdin.state"
}

# ---------------------------------------------------------------- workspaces (git worktrees)

worktree_setup() {
  git -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  TREE="$BATS_TEST_TMPDIR/x/tree one"
  git worktree add -q "$TREE" -b tree-one
  TREE="$(cd "$TREE" && pwd -P)"
  CACHE="$HOME/.cache/local-offload/paired-projects"
  mkdir -p "$(dirname "$CACHE")"
  printf '%s\t%s\n' "$(pwd -P)" main-proj >"$CACHE"
  # A fake pair.sh: logs its call and adds the worktree to the cache.
  export PAIR_LOG="$BATS_TEST_TMPDIR/pair.log"
  cat >"$BATS_TEST_TMPDIR/bin/fake-pair" <<'PAIR'
#!/usr/bin/env bash
printf '%s %s\n' "$PWD" "$*" >>"$PAIR_LOG"
[[ -n "${FAKE_PAIR_EXIT:-}" ]] && exit "$FAKE_PAIR_EXIT"
printf '%s\t%s\n' "$PWD" tree-ws >>"$HOME/.cache/local-offload/paired-projects"
echo "paired"
PAIR
  chmod +x "$BATS_TEST_TMPDIR/bin/fake-pair"
  export LOCAL_OFFLOAD_PAIR="$BATS_TEST_TMPDIR/bin/fake-pair"
}

@test "in an unpaired worktree the first task pairs it, then runs in its own project" {
  worktree_setup
  cd "$TREE"
  run --separate-stderr "$WORK_TASK" build
  [ "$status" -eq 0 ]
  [ "$(cat "$PAIR_LOG")" = "$TREE --init" ]
  [[ "$(last_ssh_cmdline)" == *" -Task build -Project tree-ws"* ]]
  [[ "$(last_ssh_cmdline)" != *"-ReasoningPathB64"* ]]
  [[ "$stderr" == *"git worktree without a pairing of its own"* ]]
  # Next time the cache names it: no second pairing.
  run "$WORK_TASK" build
  [ "$(wc -l <"$PAIR_LOG")" -eq 1 ]
}

@test "a pair.sh failure in a worktree is returned and nothing runs" {
  worktree_setup
  export FAKE_PAIR_EXIT=14
  cd "$TREE"
  run "$WORK_TASK" --cmd 'npm install'
  [ "$status" -eq 14 ]
  [ "$(ssh_call_count)" -eq 0 ]
}

@test "global tasks, --project and LOCAL_OFFLOAD_NO_AUTOPAIR do not pair a worktree" {
  worktree_setup
  cd "$TREE"
  run "$WORK_TASK" projects
  run "$WORK_TASK" --project other build
  [[ "$(last_ssh_cmdline)" == *" -Project other"* ]]
  LOCAL_OFFLOAD_NO_AUTOPAIR=1 run "$WORK_TASK" svc-start -Port 5180
  [[ "$(last_ssh_cmdline)" == *" -ReasoningPathB64 $(b64url_of "$TREE")"* ]]
  [ ! -e "$PAIR_LOG" ]
}

@test "the main worktree is not a linked one: no pairing" {
  worktree_setup
  run "$WORK_TASK" build
  [ ! -e "$PAIR_LOG" ]
  [[ "$(last_ssh_cmdline)" == *" -ReasoningPathB64 "* ]]
}
