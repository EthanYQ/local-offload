#!/usr/bin/env bats
# guard-chrome.sh: PreToolUse hook for the chrome-devtools MCP (focus guard, Chrome readiness).

bats_require_minimum_version 1.5.0

load helpers

setup() {
  GUARD="$REASONING_DIR/hooks/guard-chrome.sh"
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  export XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
  mkdir -p "$XDG_RUNTIME_DIR"
  # Fake chrome-ready.sh: records each run and its arguments, exits FAKE_READY_EXIT (default 0).
  export FAKE_READY_LOG="$BATS_TEST_TMPDIR/ready.log"
  : >"$FAKE_READY_LOG"
  export LOCAL_OFFLOAD_CHROME_READY="$BATS_TEST_TMPDIR/chrome-ready.sh"
  cat >"$LOCAL_OFFLOAD_CHROME_READY" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_READY_LOG"
# FAKE_READY_HANG: write this process's pid there, then hang (a hook killed mid-run).
if [[ -n ${FAKE_READY_HANG:-} ]]; then echo $$ >"$FAKE_READY_HANG"; exec sleep 30; fi
echo "fake chrome-ready output"
exit "${FAKE_READY_EXIT:-0}"
SH
  chmod +x "$LOCAL_OFFLOAD_CHROME_READY"
  # Fake work-task.sh: records "<pwd> <args>" per run, exits FAKE_WORK_EXIT (default 0).
  export FAKE_WORK_LOG="$BATS_TEST_TMPDIR/work.log"
  : >"$FAKE_WORK_LOG"
  export LOCAL_OFFLOAD_WORK_TASK="$BATS_TEST_TMPDIR/work-task.sh"
  cat >"$LOCAL_OFFLOAD_WORK_TASK" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$PWD" "$*" >>"$FAKE_WORK_LOG"
echo "fake work-task output"
exit "${FAKE_WORK_EXIT:-0}"
SH
  chmod +x "$LOCAL_OFFLOAD_WORK_TASK"
  mkdir -p "$BATS_TEST_TMPDIR/proj"
}

# guard <tool suffix> <tool_input JSON> [session id]
guard() {
  jq -n --arg t "mcp__chrome-devtools__$1" --argjson i "$2" --arg s "${3:-sess-1}" \
    --arg c "${GUARD_CWD:-/tmp}" '{tool_name:$t,tool_input:$i,session_id:$s,cwd:$c}' | "$GUARD"
}

work_runs() { wc -l <"$FAKE_WORK_LOG" | tr -d ' '; }

ready_runs() { wc -l <"$FAKE_READY_LOG" | tr -d ' '; }

marker() { printf '%s' "$XDG_RUNTIME_DIR/local-offload/chrome-ready-$1"; }

@test "select_page with bringToFront true is denied" {
  run --separate-stderr guard select_page '{"pageId":1,"bringToFront":true}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$output")" = PreToolUse ]
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = deny ]
  [ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" = \
    "local-offload: never bring the debug Chrome to the front (it takes the user's focus); call select_page without bringToFront." ]
  [ "$(ready_runs)" -eq 0 ]
}

@test "select_page without bringToFront (or with false) is allowed" {
  run --separate-stderr guard select_page '{"pageId":1}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run --separate-stderr guard select_page '{"pageId":1,"bringToFront":false}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "bringToFront on another tool is not denied" {
  run --separate-stderr guard new_page '{"url":"about:blank","bringToFront":true}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "chrome-ready runs once per session, with --timeout 40, output on stderr" {
  run --separate-stderr guard take_screenshot '{}' sess-A
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"fake chrome-ready output"* ]]
  [ "$(ready_runs)" -eq 1 ]
  [ "$(cat "$FAKE_READY_LOG")" = "--timeout 40" ]
  [ -f "$(marker sess-A)" ]
  run --separate-stderr guard list_pages '{}' sess-A
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(ready_runs)" -eq 1 ]
  # A new session checks again.
  run --separate-stderr guard list_pages '{}' sess-B
  [ "$(ready_runs)" -eq 2 ]
}

failed_marker() { printf '%s' "$XDG_RUNTIME_DIR/local-offload/chrome-failed-$1"; }

@test "chrome-ready failure: allowed, no ready marker, a failed marker" {
  export FAKE_READY_EXIT=3
  run --separate-stderr guard list_pages '{}' sess-C
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$(marker sess-C)" ]
  [ -f "$(failed_marker sess-C)" ]
  [ "$(ready_runs)" -eq 1 ]
}

@test "after a failure, an immediate second call does not run chrome-ready" {
  export FAKE_READY_EXIT=3
  run --separate-stderr guard list_pages '{}' sess-F
  run --separate-stderr guard list_pages '{}' sess-F
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(ready_runs)" -eq 1 ]
}

@test "a failed marker older than 60 s is retried; success clears it" {
  export FAKE_READY_EXIT=3
  run --separate-stderr guard list_pages '{}' sess-G
  touch -d '61 seconds ago' "$(failed_marker sess-G)"
  run --separate-stderr guard list_pages '{}' sess-G
  [ "$(ready_runs)" -eq 2 ]
  [ -f "$(failed_marker sess-G)" ]
  touch -d '61 seconds ago' "$(failed_marker sess-G)"
  FAKE_READY_EXIT=0 run --separate-stderr guard list_pages '{}' sess-G
  [ "$(ready_runs)" -eq 3 ]
  [ -f "$(marker sess-G)" ]
  [ ! -e "$(failed_marker sess-G)" ]
}

@test "a hook killed while chrome-ready runs leaves the failed marker" {
  export FAKE_READY_HANG="$BATS_TEST_TMPDIR/hang.pid"
  jq -n '{tool_name:"mcp__chrome-devtools__list_pages",tool_input:{},session_id:"sess-K"}' >"$BATS_TEST_TMPDIR/in.json"
  "$GUARD" <"$BATS_TEST_TMPDIR/in.json" 2>/dev/null &
  local pid=$! i
  for ((i = 0; i < 50; i++)); do [[ -s $FAKE_READY_HANG ]] && break; sleep 0.1; done
  [ -s "$FAKE_READY_HANG" ]
  kill -9 "$pid"
  wait "$pid" || true
  kill "$(cat "$FAKE_READY_HANG")" 2>/dev/null || true
  [ -f "$(failed_marker sess-K)" ]
  [ ! -e "$(marker sess-K)" ]
  # The next call within 60 s backs off.
  unset FAKE_READY_HANG
  run --separate-stderr guard list_pages '{}' sess-K
  [ "$(ready_runs)" -eq 1 ]
}

@test "missing chrome-ready script: allowed, no ready marker" {
  export LOCAL_OFFLOAD_CHROME_READY="$BATS_TEST_TMPDIR/absent.sh"
  run --separate-stderr guard list_pages '{}' sess-D
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$(marker sess-D)" ]
}

@test "session id is made safe for the marker file name" {
  run --separate-stderr guard list_pages '{}' '../../x y'
  [ "$status" -eq 0 ]
  [ -f "$XDG_RUNTIME_DIR/local-offload/chrome-ready-.._.._x_y" ]
  [ -z "$(find "$BATS_TEST_TMPDIR" -maxdepth 1 -name 'x y*')" ]
}

@test "marker defaults to /tmp when XDG_RUNTIME_DIR is unset" {
  unset XDG_RUNTIME_DIR
  local sid="bats-$$-$RANDOM"
  run --separate-stderr guard list_pages '{}' "$sid"
  [ -f "/tmp/local-offload/chrome-ready-$sid" ]
  rm -f "/tmp/local-offload/chrome-ready-$sid"
}

@test "empty or non-JSON input is allowed without running chrome-ready" {
  run --separate-stderr "$GUARD" </dev/null
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run --separate-stderr "$GUARD" <<<'not json'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(ready_runs)" -eq 0 ]
}

@test "default chrome-ready path is chrome-ready.sh next to the hooks folder" {
  # Run a copy of the guard in a fake skill tree, without the override.
  local tree="$BATS_TEST_TMPDIR/skill/reasoning"
  mkdir -p "$tree/hooks"
  cp "$GUARD" "$tree/hooks/"
  cp "$LOCAL_OFFLOAD_CHROME_READY" "$tree/chrome-ready.sh"
  unset LOCAL_OFFLOAD_CHROME_READY
  GUARD="$tree/hooks/guard-chrome.sh"
  run --separate-stderr guard list_pages '{}' sess-E
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(ready_runs)" -eq 1 ]
  [ -f "$(marker sess-E)" ]
}

@test "navigate_page to 127.0.0.1:<port> starts that service in the hook's cwd" {
  GUARD_CWD="$BATS_TEST_TMPDIR/proj" run --separate-stderr guard navigate_page '{"type":"url","url":"http://127.0.0.1:5174/app?x=1"}' sess-S
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"fake work-task output"* ]]
  [ "$(cat "$FAKE_WORK_LOG")" = "$BATS_TEST_TMPDIR/proj svc-start -Port 5174 -WaitSec 30" ]
}

@test "new_page to localhost:<port> starts it too; a failure still allows the call" {
  export FAKE_WORK_EXIT=5
  run --separate-stderr guard new_page '{"url":"https://localhost:3000"}' sess-T
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(work_runs)" -eq 1 ]
  [[ "$(cat "$FAKE_WORK_LOG")" == *"svc-start -Port 3000 "* ]]
}

@test "no service start without an explicit local port, or for other tools" {
  local url
  for url in about:blank http://127.0.0.1/ http://localhost http://example.com:5173/ http://127.0.0.1.evil:5173/ http://127.0.0.1:99999/; do
    run --separate-stderr guard navigate_page "$(jq -n --arg u "$url" '{url:$u}')" sess-U
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  run --separate-stderr guard navigate_page '{"type":"reload"}' sess-U
  run --separate-stderr guard take_screenshot '{"url":"http://127.0.0.1:5173/"}' sess-U
  [ "$(work_runs)" -eq 0 ]
}

@test "a port is started at most once per session every 15 s" {
  run --separate-stderr guard navigate_page '{"url":"http://127.0.0.1:5173/"}' sess-V
  run --separate-stderr guard navigate_page '{"url":"http://127.0.0.1:5173/other"}' sess-V
  [ "$(work_runs)" -eq 1 ]
  # Another port, or another session, is not held back.
  run --separate-stderr guard navigate_page '{"url":"http://127.0.0.1:5175/"}' sess-V
  run --separate-stderr guard navigate_page '{"url":"http://127.0.0.1:5173/"}' sess-W
  [ "$(work_runs)" -eq 3 ]
  touch -d '16 seconds ago' "$XDG_RUNTIME_DIR/local-offload/svc-sess-V-5173"
  run --separate-stderr guard navigate_page '{"url":"http://127.0.0.1:5173/"}' sess-V
  [ "$(work_runs)" -eq 4 ]
}

@test "the service start also runs when chrome-ready failed" {
  export FAKE_READY_EXIT=3
  run --separate-stderr guard new_page '{"url":"http://127.0.0.1:5173/"}' sess-X
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(ready_runs)" -eq 1 ]
  [ "$(work_runs)" -eq 1 ]
}

@test "a missing cwd runs the service start where the hook runs" {
  GUARD_CWD="$BATS_TEST_TMPDIR/absent" run --separate-stderr guard new_page '{"url":"http://127.0.0.1:5173/"}' sess-Y
  [ "$status" -eq 0 ]
  [ "$(work_runs)" -eq 1 ]
}
