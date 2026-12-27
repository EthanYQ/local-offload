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
  # Its PID means nothing here (another PID namespace): the lock tells.
  touch -d '-20 minutes' "$USE/other.run.999999999"
  exec 7>>"$USE/other.run.999999999"
  flock -n 7
  run "$REASONING_DIR/bridge-users.sh"
  exec 7>&-
  [ "$status" -eq 3 ]
  [[ "$output" == *"USER=other running"* ]]
}

@test "the record of a call that was killed is dropped" {
  bash -c 'exit 0' & pid=$!
  wait "$pid"
  touch -d '-20 minutes' "$USE/other.run.$pid" "$USE/other.run.$$"
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$USE/other.run.$pid" ]
  # Neither does a live process that now has the call's PID.
  [ ! -e "$USE/other.run.$$" ]
}

@test "a call that began this moment counts before it holds its lock" {
  touch "$USE/other.run.1"
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 3 ]
  [ -e "$USE/other.run.1" ]
}

@test "work-task.sh holds the lock while its call runs" {
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
[[ "${1:-}" == -O ]] && exit 0
touch "$BATS_TEST_TMPDIR/started"
sleep 3
SSH
  export BATS_TEST_TMPDIR
  CLAUDE_CODE_SESSION_ID=other "$REASONING_DIR/work-task.sh" projects >/dev/null 2>&1 3>&- &
  for _ in $(seq 50); do [ -e "$BATS_TEST_TMPDIR/started" ] && break; sleep 0.1; done
  touch -d '-20 minutes' "$USE"/other.*
  run "$REASONING_DIR/bridge-users.sh"
  [ "$status" -eq 3 ]
  [[ "$output" == *"USER=other running"* ]]
  wait
}

@test "work-task.sh records the session and leaves no running record" {
  run "$REASONING_DIR/work-task.sh" projects
  [ "$status" -eq 0 ]
  [ -e "$USE/me.last" ]
  [ -z "$(ls "$USE" | grep run || true)" ]
}
