#!/usr/bin/env bats

load helpers

setup() {
  setup_fake_env
  # A stand-in for Claude Code: its process name is claude (a #!/bin/bash script keeps it).
  cat >"$BATS_TEST_TMPDIR/bin/claude" <<'SH'
#!/bin/bash
if [[ "$1" == --help ]]; then
  printf '%s\n' 'Options:' '  --add-dir <directories...>  dirs' '  --model <model>  model' \
    '  -r, --resume [value]  resume' '  -c, --continue  continue' '  --dangerously-skip-permissions  yolo'
  exit 0
fi
[[ -n "${FAKE_REFUSE_OPTIONS:-}" && "$*" == *--resume*--model* ]] && { echo "claude $* (refused)" >>"$BATS_TEST_TMPDIR/claude.log"; exit 1; }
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
  [ "$(cat "$BATS_TEST_TMPDIR/claude.log")" = $'claude --first\nclaude line one\nline two --resume sess-1 --first' ]
  [ -z "$(ls -A "$HOME/.claude/relaunch")" ]
}

@test "the wrapper without a request runs claude once" {
  run bash -c 'source "$1"; claude -p hi; echo "rc=$?"' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  [[ "$output" == *rc=7* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/claude.log")" = 'claude -p hi' ]
}

@test "the restart keeps the first start's options and drops its prompt and session choice" {
  run bash -c 'source "$1"; FAKE_RELAUNCH_ONCE=1 claude --dangerously-skip-permissions "old task" --model opus --add-dir /a /b -c; echo "rc=$?"' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  [[ "$output" == *rc=7* ]]
  [ "$(sed -n 2,3p "$BATS_TEST_TMPDIR/claude.log")" = $'claude line one\nline two --resume sess-1 --dangerously-skip-permissions --model opus --add-dir /a /b' ]
}

@test "options the restart refuses are dropped on a second try" {
  run bash -c 'source "$1"; FAKE_REFUSE_OPTIONS=1 FAKE_RELAUNCH_ONCE=1 claude --model opus; echo "rc=$?"' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  [ "$(sed -n 2,5p "$BATS_TEST_TMPDIR/claude.log")" = $'claude line one\nline two --resume sess-1 --model opus (refused)\nclaude line one\nline two --resume sess-1' ]
}

@test "an existing claude alias is replaced, and the wrapper runs what it ran" {
  mkdir -p "$BATS_TEST_TMPDIR/aliased"
  cp "$BATS_TEST_TMPDIR/bin/claude" "$BATS_TEST_TMPDIR/aliased/claude"
  sed -i 's/echo "claude /echo "aliased /' "$BATS_TEST_TMPDIR/aliased/claude"
  run bash -c 'shopt -s expand_aliases; alias claude="$2/aliased/claude"; source "$1"
    [[ "$(type -t claude)" == function ]] || exit 9
    FAKE_RELAUNCH_ONCE=1 claude --first; echo "rc=$?"' _ "$REASONING_DIR/shell/claude-relaunch.bash" "$BATS_TEST_TMPDIR"
  [[ "$output" == *rc=7* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/claude.log")" = $'aliased --first\naliased line one\nline two --resume sess-1 --first' ]
}

@test "without CLAUDE_PID it ends the nearest claude parent" {
  cat >"$BATS_TEST_TMPDIR/bin/claude" <<'SH'
#!/bin/bash
"$@"
sleep 30
SH
  export LOCAL_OFFLOAD_RELAUNCH_FILE="$BATS_TEST_TMPDIR/relaunch/9" CLAUDE_CODE_SESSION_ID=abc
  unset CLAUDE_PID
  "$BATS_TEST_TMPDIR/bin/claude" "$REASONING_DIR/relaunch-claude.sh" --delay 0 "go on" >"$BATS_TEST_TMPDIR/out" 2>&1 &
  pid=$!
  for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  ! kill -0 "$pid" 2>/dev/null
  grep -q "PID $pid" "$BATS_TEST_TMPDIR/out"
}

@test "without a session ID it exits 3" {
  export LOCAL_OFFLOAD_RELAUNCH_FILE="$BATS_TEST_TMPDIR/relaunch/8"
  unset CLAUDE_CODE_SESSION_ID
  run "$REASONING_DIR/relaunch-claude.sh" "go on"
  [ "$status" -eq 3 ]
}

@test "each start gets a request file of its own" {
  printf '#!/bin/bash\necho "$LOCAL_OFFLOAD_RELAUNCH_FILE"\n' >"$BATS_TEST_TMPDIR/bin/claude"
  run bash -c 'source "$1"; claude; claude' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" != "${lines[1]}" ]
  [[ "${lines[0]}" == "$HOME/.claude/relaunch/"* ]]
}

# The installed skill with a pasta-netns.sh that runs the command without a namespace.
fake_netns() {
  local dir="$HOME/.claude/skills/local-offload/reasoning"
  mkdir -p "$dir"
  ln -s "$REASONING_DIR/shell" "$dir/shell"
  cat >"$dir/pasta-netns.sh" <<'SH'
#!/bin/bash
[[ "$1" == --check ]] && exit "${FAKE_CHECK:-0}"
echo entered >>"$BATS_TEST_TMPDIR/netns.log"
shift
LOCAL_OFFLOAD_PASTA_ACTIVE=1 exec "$@"
SH
  chmod +x "$dir/pasta-netns.sh"
}

@test "through the namespace: same arguments, the replaced alias, back in the shell" {
  fake_netns
  printf '#!/bin/bash\necho "aliased $*"\nexit 7\n' >"$BATS_TEST_TMPDIR/aliased"
  chmod +x "$BATS_TEST_TMPDIR/aliased"
  run bash -c 'shopt -s expand_aliases; alias claude="$2 --opt"; source "$1"
    claude "a b" c; echo "rc=$?"' _ "$REASONING_DIR/shell/claude-relaunch.bash" "$BATS_TEST_TMPDIR/aliased"
  [ "$output" = $'aliased --opt a b c\nrc=7' ]
  [ "$(cat "$BATS_TEST_TMPDIR/netns.log")" = entered ]
}

@test "no namespace when it cannot start here or the user opted out" {
  fake_netns
  FAKE_CHECK=1 run bash -c 'source "$1"; claude x' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  LOCAL_OFFLOAD_NO_PASTA=1 run bash -c 'source "$1"; claude x' _ "$REASONING_DIR/shell/claude-relaunch.bash"
  [ "$(cat "$BATS_TEST_TMPDIR/claude.log")" = $'claude x\nclaude x' ]
  [ ! -e "$BATS_TEST_TMPDIR/netns.log" ]
}
