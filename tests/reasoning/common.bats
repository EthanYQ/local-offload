#!/usr/bin/env bats

load helpers

setup() {
  setup_fake_env
  # shellcheck source=/dev/null
  source "$REASONING_DIR/common.sh"
}

@test "b64url round-trips and uses only URL-safe characters" {
  local input='D:\a b\中文'
  local enc dec
  enc="$(b64url "$input")"
  [[ "$enc" != *[+/=]* ]]
  enc="$(printf '%s' "$enc" | tr '_-' '/+')"
  while ((${#enc} % 4)); do enc+="="; done
  dec="$(printf '%s' "$enc" | base64 -d)"
  [ "$dec" = "$input" ]
}

@test "caller_project_dir returns the git top level from a subfolder" {
  local repo="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$repo/sub/dir"
  git -C "$repo" init -q
  cd "$repo/sub/dir"
  [ "$(caller_project_dir)" = "$(cd "$repo" && pwd -P)" ]
}

@test "caller_project_dir prefers LOCAL_OFFLOAD_PROJECT_DIR" {
  mkdir -p "$BATS_TEST_TMPDIR/chosen" "$BATS_TEST_TMPDIR/other"
  cd "$BATS_TEST_TMPDIR/other"
  LOCAL_OFFLOAD_PROJECT_DIR="$BATS_TEST_TMPDIR/chosen" run caller_project_dir
  [ "$status" -eq 0 ]
  [ "$output" = "$(cd "$BATS_TEST_TMPDIR/chosen" && pwd -P)" ]
}

@test "caller_project_dir falls back to PWD outside git" {
  mkdir -p "$BATS_TEST_TMPDIR/plain"
  cd "$BATS_TEST_TMPDIR/plain"
  GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR" run caller_project_dir
  [ "$output" = "$(pwd -P)" ]
}

@test "work_run_task_cmdline builds the cmd.exe command line" {
  load_env
  run work_run_task_cmdline -Task x
  [ "$output" = '"C:\pwsh\pwsh.exe" -NoProfile -NonInteractive -File "C:\skill\working\run-task.ps1" -Task x' ]
}

@test "load_env maps a legacy remote.env to the new names" {
  rm -f "$LOCAL_OFFLOAD_ENV"
  printf 'WIN_ALIAS=old\n' >"$BATS_TEST_TMPDIR/remote.env"
  LOCAL_OFFLOAD_LEGACY_ENV="$BATS_TEST_TMPDIR/remote.env"
  unset WORK_ALIAS
  WORK_ALIAS=working-side
  load_env
  [ "$WORK_ALIAS" = old ]
}

@test "local_protocol prints the number from the PROTOCOL file" {
  [ "$(local_protocol)" = "$(tr -d '[:space:]' <"$REPO_ROOT/PROTOCOL")" ]
  [[ "$(local_protocol)" =~ ^[0-9]+$ ]]
}

# A fake ssh for work_forwarding_state: prints $1 to stdout and $2 to stderr.
fake_forward_ssh() {
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<SSH
#!/usr/bin/env bash
printf '%s' "$1"
printf '%s' "$2" >&2
exit ${3:-0}
SSH
  chmod +x "$BATS_TEST_TMPDIR/bin/ssh"
}

@test "work_forwarding_state: open when the sshd banner comes back" {
  setup_fake_env
  fake_forward_ssh $'SSH-2.0-OpenSSH_for_Windows_9.5\r\n' ''
  source "$REASONING_DIR/common.sh"
  [ "$(work_forwarding_state)" = open ]
}

@test "work_forwarding_state: restricted when the channel is refused" {
  setup_fake_env
  fake_forward_ssh '' $'channel 0: open failed: administratively prohibited: open failed\nstdio forwarding failed\n' 255
  source "$REASONING_DIR/common.sh"
  [ "$(work_forwarding_state)" = restricted ]
}

@test "work_forwarding_state: unknown when ssh cannot connect" {
  setup_fake_env
  fake_forward_ssh '' $'ssh: connect to host 127.0.0.1 port 2222: Connection refused\n' 255
  source "$REASONING_DIR/common.sh"
  [ "$(work_forwarding_state)" = unknown ]
}
