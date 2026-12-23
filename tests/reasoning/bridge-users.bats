#!/usr/bin/env bats
# bridge-users.sh and the use records work-task.sh and guard-chrome.sh write.

load helpers

setup() {
  setup_fake_env
  export CLAUDE_CODE_SESSION_ID=me
  USE="$HOME/.cache/local-offload/bridge-use"
  mkdir -p "$USE"
}

@test "free when nobody used the bridge" {
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "IN_USE=0" ]
}

@test "another session's recent call counts; the caller's own does not" {
  touch "$USE/me.last" "$USE/other.last"
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 3 ]
  [[ "$output" == *"USER=other"* && "$output" != *"USER=me"* && "$output" == *"IN_USE=1" ]]
}

@test "an old call does not count, a call still running does" {
  touch -d '-20 minutes' "$USE/other.last"
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 0 ]
  touch "$USE/other.run.$$"
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 3 ]
  [[ "$output" == *"USER=other running"* ]]
}

@test "the record of a call that was killed is dropped" {
  bash -c 'exit 0' & pid=$!
  wait "$pid"
  touch "$USE/other.run.$pid"
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$USE/other.run.$pid" ]
}

@test "work-task.sh records the session and leaves no running record" {
  run "$REASONING_DIR/work-task.sh" projects
  [ "$status" -eq 0 ]
  [ -e "$USE/me.last" ]
  [ -z "$(ls "$USE" | grep run || true)" ]
}
