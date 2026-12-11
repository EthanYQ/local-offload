#!/usr/bin/env bats

load helpers

# A fake work-task.sh: bridge-restart answers from $FAKE_DIR/start; each bridge-restart-status
# call takes the next line of $FAKE_DIR/main.seq (main tunnel) or rescue.seq (rescue port),
# the last line repeating: "down" (exit 255) or "<status> [ok]".
setup() {
  setup_fake_env
  export FAKE_DIR="$BATS_TEST_TMPDIR/fake" LOCAL_OFFLOAD_POLL_SEC=0
  mkdir -p "$FAKE_DIR"
  export LOCAL_OFFLOAD_WORK_TASK="$FAKE_DIR/work-task.sh"
  cat >"$LOCAL_OFFLOAD_WORK_TASK" <<'SH'
#!/usr/bin/env bash
side="${LOCAL_OFFLOAD_SSH_PORT:+rescue:$LOCAL_OFFLOAD_SSH_PORT}"; side="${side:-main}"
echo "$side $*" >>"$FAKE_DIR/calls"
case "$1" in
  bridge-restart) cat "$FAKE_DIR/start"; exit "$(cat "$FAKE_DIR/start.exit" 2>/dev/null || echo 0)" ;;
  bridge-restart-status)
    seq="$FAKE_DIR/${side%%:*}.seq"
    line="$(head -n 1 "$seq")"
    (($(wc -l <"$seq") > 1)) && sed -i 1d "$seq"
    [[ "$line" == down ]] && exit 255
    read -r st okv <<<"$line"
    echo "STATUS=$st"; [[ -n "$okv" ]] && echo "OK=$okv"
    echo "log line"
    exit 0 ;;
esac
SH
  chmod +x "$LOCAL_OFFLOAD_WORK_TASK"
  printf 'BRIDGE_CODE=stale\nBRIDGE_RESTART=started\nRESCUE_PORT=2322\n' >"$FAKE_DIR/start"
}

seq_main() { printf '%s\n' "$@" >"$FAKE_DIR/main.seq"; }
seq_rescue() { printf '%s\n' "$@" >"$FAKE_DIR/rescue.seq"; }
restart() { run "$REASONING_DIR/bridge-restart.sh" "$@"; }

@test "a current bridge is left alone with --if-stale" {
  printf 'BRIDGE_CODE=current\nBRIDGE_RESTART=not-needed\n' >"$FAKE_DIR/start"
  restart --if-stale
  [ "$status" -eq 0 ]
  [[ "$output" == *BRIDGE=current ]]
  [ "$(cat "$FAKE_DIR/calls")" = 'main bridge-restart -IfStale' ]
}

@test "follows the restart until the main tunnel answers with it done" {
  seq_main 'running' down down 'done True'
  seq_rescue 'running'
  restart --timeout 30
  [ "$status" -eq 0 ]
  [[ "$output" == *BRIDGE=restarted ]]
  grep -q '^rescue:2322 bridge-restart-status' "$FAKE_DIR/calls"
}

@test "a failed restart seen through the rescue tunnel ends the wait early and keeps the port" {
  seq_main down
  seq_rescue 'running' 'done False'
  restart --timeout 60
  [ "$status" -eq 1 ]
  [[ "$output" == *$'BRIDGE=failed\nRESCUE_PORT=2322' ]]
  [[ "$output" == *"log line"* ]]
  ((SECONDS < 30))
}

@test "a refused rescue tunnel leaves the bridge as it was: BRIDGE=stale" {
  seq_main 'rescue-failed False'
  restart
  [ "$status" -eq 1 ]
  [[ "$output" == *BRIDGE=stale ]]
}

@test "gives up after --timeout when the main tunnel never comes back" {
  seq_main down
  seq_rescue 'running'
  restart --timeout 2
  [ "$status" -eq 1 ]
  [[ "$output" == *BRIDGE=failed* ]]
}

@test "an older working side without the task is named" {
  printf '未知任务：bridge-restart\n' >"$FAKE_DIR/start"
  echo 1 >"$FAKE_DIR/start.exit"
  restart --if-stale
  [ "$status" -eq 1 ]
  [[ "$output" == *"protocol < 5"* ]]
  [[ "$output" == *BRIDGE=failed ]]
}

@test "--via sends the request through that port" {
  seq_main 'done True'
  restart --via 2342
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$FAKE_DIR/calls")" = 'rescue:2342 bridge-restart' ]
}
