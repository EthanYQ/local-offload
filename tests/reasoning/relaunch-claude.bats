#!/usr/bin/env bats

load helpers

setup() {
  setup_fake_env
  # A stand-in for Claude Code: its process name is claude (a #!/bin/bash script keeps it).
  cat >"$BATS_TEST_TMPDIR/bin/claude" <<'SH'
#!/bin/bash
echo "claude $*" >>"$BATS_TEST_TMPDIR/claude.log"
if [[ -n "${FAKE_RELAUNCH_ONCE:-}" && ! -e "$BATS_TEST_TMPDIR/relaunched" ]]; then
  touch "$BATS_TEST_TMPDIR/relaunched"
  printf 'sess-1\nline one\nline two\n' >"$LOCAL_OFFLOAD_RELAUNCH_FILE"
fi
[[ -n "${FAKE_CLAUDE_SLEEP:-}" ]] && sleep "$FAKE_CLAUDE_SLEEP"
exit 7
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/claude"
  export BATS_TEST_TMPDIR
}

@test "without the wrapper it exits 3 and changes nothing" {
  unset LOCAL_OFFLOAD_RELAUNCH_FILE
  run "$REASONING_DIR/relaunch-claude.sh" "go on"
  [ "$status" -eq 3 ]
  [[ "$output" == *"shell wrapper"* ]]
}

@test "writes the session and prompt, then ends the claude process after the delay" {
  FAKE_CLAUDE_SLEEP=30 "$BATS_TEST_TMPDIR/bin/claude" &
  pid=$!
  sleep 0.3
  export LOCAL_OFFLOAD_RELAUNCH_FILE="$BATS_TEST_TMPDIR/relaunch/123" CLAUDE_CODE_SESSION_ID=abc-123 CLAUDE_PID=$pid
  run "$REASONING_DIR/relaunch-claude.sh" --delay 1 $'resume:\nnext step'
  [ "$status" -eq 0 ]
  [ "$(cat "$LOCAL_OFFLOAD_RELAUNCH_FILE")" = $'abc-123\nresume:\nnext step' ]
  kill -0 "$pid"
  for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  ! kill -0 "$pid" 2>/dev/null
}

@test "refuses a CLAUDE_PID that is not a claude process" {
  export LOCAL_OFFLOAD_RELAUNCH_FILE="$BATS_TEST_TMPDIR/relaunch/1" CLAUDE_CODE_SESSION_ID=abc CLAUDE_PID=$$
  run "$REASONING_DIR/relaunch-claude.sh" "go on"
  [ "$status" -eq 1 ]
  [ ! -e "$LOCAL_OFFLOAD_RELAUNCH_FILE" ]
}

@test "the wrapper resumes the session with the prompt once, then returns claude's exit code" {
  run bash -c 'source "$1"; FAKE_RELAUNCH_ONCE=1 claude --first; echo "rc=$?"' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  [ "$status" -eq 0 ]
  [[ "$output" == *rc=7* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/claude.log")" = $'claude --first\nclaude --resume sess-1 line one\nline two' ]
  [ -z "$(ls -A "$HOME/.claude/relaunch")" ]
}

@test "the wrapper without a request runs claude once" {
  run bash -c 'source "$1"; claude -p hi; echo "rc=$?"' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  [[ "$output" == *rc=7* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/claude.log")" = 'claude -p hi' ]
}
