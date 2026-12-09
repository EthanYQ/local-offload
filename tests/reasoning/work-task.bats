#!/usr/bin/env bats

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
