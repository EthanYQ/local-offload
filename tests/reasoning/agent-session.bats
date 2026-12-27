#!/usr/bin/env bats
# agent-session.sh on a real tmux server with a socket of its own.

load helpers

setup() {
  command -v tmux >/dev/null || skip "tmux not installed"
  unset TMUX LOCAL_OFFLOAD_PASTA_ACTIVE LOCAL_OFFLOAD_NO_PASTA
  export TERM=xterm-256color
  export HOME="$BATS_TEST_TMPDIR/home"
  export LOCAL_OFFLOAD_TMUX_SOCKET="lo-test-$BATS_TEST_NUMBER-$$"
  D="$BATS_TEST_TMPDIR/dev 目录"
  mkdir -p "$HOME" "$D"
  S="$REASONING_DIR/agent-session.sh"
}

teardown() { tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" kill-server 2>/dev/null || true; rm -f "/tmp/tmux-$(id -u)/${LOCAL_OFFLOAD_TMUX_SOCKET:?}"; }

# A terminal running agent-session.sh in the background; its pid in $term.
terminal() {
  local q
  printf -v q '%q ' "$S" --dir "$D" "$@"
  # script needs an open stdin; its own process group, so close_terminal ends all of it.
  setsid script -qfc "$q" /dev/null < <(exec sleep 60) >/dev/null 2>&1 3>&- &
  term=$!
}
close_terminal() { kill -KILL -- "-$1" 2>/dev/null || true; }
wait_for() { local i; for i in $(seq 50); do "$@" && return 0; sleep 0.1; done; return 1; }
count_is() { [ "$("$S" --list | grep -c "$1")" -eq "$2" ]; }
# Forget the "picked just now" mark, as if the 15 s had passed.
unclaim() { tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" list-sessions -F '#{session_name}' | while read -r s; do tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" set-option -t "=$s:" @lo_claimed 0; done; }

@test "the command runs in the folder and survives its terminal" {
  terminal --client a --command 'pwd >out; sleep 60'
  wait_for count_is attached 1
  wait_for test -s "$D/out"
  [ "$(cat "$D/out")" = "$D" ]
  close_terminal "$term"
  wait_for count_is detached 1
  [[ "$("$S" --list)" == *running* ]]
}

@test "the same client gets its session back, even while the lost terminal still holds it" {
  terminal --client a --command 'sleep 60'
  wait_for count_is attached 1
  name="$("$S" --list | cut -f 1)"
  terminal --client a --command 'sleep 60'
  sleep 1
  count_is attached 1
  [ "$("$S" --list | cut -f 1)" = "$name" ]
}

@test "a new terminal takes over a session without a terminal, --new does not" {
  terminal --client a --command 'sleep 60'
  wait_for count_is attached 1
  close_terminal "$term"
  wait_for count_is detached 1
  unclaim
  terminal --client b --new --command 'sleep 60'
  wait_for count_is attached 1
  count_is detached 1
  terminal --client c --command 'sleep 60'
  wait_for count_is attached 2
  count_is detached 0
}

@test "a second terminal never shares a session that has a terminal" {
  terminal --client a --command 'sleep 60'
  terminal --client b --command 'sleep 60'
  wait_for count_is attached 2
}

@test "a session left at an idle shell without a terminal is removed" {
  terminal --client a --command true
  wait_for count_is shell 1
  close_terminal "$term"
  wait_for count_is detached 1
  unclaim
  terminal --client b --command 'sleep 60'
  wait_for count_is running 1
  count_is shell 0
}

@test "base64url values, --kill, and errors that are not exit 255" {
  b64() { printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }
  terminal --dir-b64 "$(b64 "$D")" --command-b64 "$(b64 "echo 'a b' >out; sleep 60")"
  wait_for test -s "$D/out"
  [ "$(cat "$D/out")" = "a b" ]
  "$S" --kill "$("$S" --list | cut -f 1)"
  wait_for count_is . 0
  run "$S" --kill nope
  [ "$status" -eq 1 ]
  run "$S" --dir /nonexistent
  [ "$status" -eq 1 ]
}

# A fake claude that records its arguments, and a transcript <id> of $D, <minutes> old.
fake_claude() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/usr/bin/env bash\necho "args:$*" >>"%s"\nexec sleep 60\n' "$HOME/claude.log" >"$BATS_TEST_TMPDIR/bin/claude"
  chmod +x "$BATS_TEST_TMPDIR/bin/claude"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  unset CLAUDE_CONFIG_DIR
  P="$HOME/.claude/projects/$(LC_ALL=C.UTF-8; printf '%s' "${D//[^A-Za-z0-9]/-}")"
  mkdir -p "$P" "$HOME/.claude/sessions"
}
transcript() { printf '{"type":"user","entrypoint":"%s"}\n' "${3:-cli}" >"$P/$1.jsonl"; touch -d "-$2 minutes" "$P/$1.jsonl"; }
logged() { grep -qxF -- "$1" "$HOME/claude.log" 2>/dev/null; }

@test "without --command the most recent conversation goes on, not one of claude -p" {
  fake_claude
  transcript older 20; transcript newest 10; transcript printed 5 sdk-cli
  terminal --client a
  wait_for logged "args:--resume newest"
}

@test "a conversation open elsewhere is not opened twice: a new one starts and says where" {
  fake_claude
  transcript older 20; transcript newest 10
  echo "{\"pid\":$$,\"sessionId\":\"newest\"}" >"$HOME/.claude/sessions/$$.json"
  terminal --client a
  wait_for logged "args:"
  tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" capture-pane -p | grep -q "未使用 tmux 的终端"
}

@test "a session record of a process that is gone does not count as open" {
  fake_claude
  transcript newest 10
  bash -c 'exit 0' & pid=$!; wait "$pid"
  echo "{\"pid\":$pid,\"sessionId\":\"newest\"}" >"$HOME/.claude/sessions/$pid.json"
  terminal --client a
  wait_for logged "args:--resume newest"
}

@test "two terminals opened together do not get the same conversation" {
  fake_claude
  transcript newest 10
  terminal --client a
  terminal --client b
  wait_for logged "args:"
  wait_for logged "args:--resume newest"
  [ "$(grep -c resume "$HOME/claude.log")" -eq 1 ]
}

@test "without any conversation a new one starts" {
  fake_claude
  terminal --client a
  wait_for logged "args:"
}

# The window title of the only session, as tmux sends it to the terminal.
title_is() { [ "$(tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" display-message -p '#{T:set-titles-string}')" = "$1" ]; }
# A session record of a running Claude Code in the only session's pane, with status $1.
record() {
  local at
  at="$(tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" display-message -p '#{session_name}:#{window_id}.#{pane_id}')"
  mkdir -p "$HOME/.claude/sessions"
  echo "{\"pid\":${2:-$$},\"status\":\"$1\",\"tmux\":\"$at\"}" >"$HOME/.claude/sessions/1.json"
}

@test "the title shows ◐ while Claude Code works and ✳ when it is idle" {
  unset CLAUDE_CONFIG_DIR
  terminal --client a --command "printf '\\033]2;✳ topic\\007'; sleep 60"
  wait_for title_is "tmux · ✳ topic"
  record busy
  wait_for title_is "tmux · ◐ topic"
  record waiting
  wait_for title_is "tmux · ✳ topic"
  record busy
  wait_for title_is "tmux · ◐ topic"
  bash -c 'exit 0' & pid=$!; wait "$pid"
  record busy "$pid"
  wait_for title_is "tmux · ✳ topic"
}

@test "one title watcher per tmux server, which ends with it" {
  watchers() { [ "$(pgrep -fc "^bash [^ ]*agent-titles.sh $HOME/")" -eq "$1" ]; }
  unset CLAUDE_CONFIG_DIR
  terminal --client a --command 'sleep 60'
  wait_for watchers 1
  terminal --client b --command 'sleep 60'
  wait_for count_is attached 2
  sleep 0.5
  wait_for watchers 1
  tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" kill-server
  wait_for watchers 0
}

@test "replacing the title watcher prints nothing over the agent" {
  unset CLAUDE_CONFIG_DIR
  watcher() { tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" show-options -gqv @lo_titles_pid 2>/dev/null; }
  replaced() { [ -n "$(watcher)" ] && [ "$(watcher)" != "$1" ]; }
  terminal --client a --command 'sleep 60'
  wait_for replaced ""
  old="$(watcher)"
  terminal --client b --command 'sleep 60'
  wait_for replaced "$old"
  sleep 0.5
  [ ! -e "/proc/$old" ]
  # tmux shows the output of a failed run-shell job in view mode.
  [ "$(tmux -L "$LOCAL_OFFLOAD_TMUX_SOCKET" list-panes -a -F '#{pane_in_mode}' | sort -u)" = 0 ]
}

@test "LOCAL_OFFLOAD_NO_PASTA=1 reaches a session of a running tmux server" {
  terminal --client a --command 'sleep 60'
  wait_for count_is attached 1
  export LOCAL_OFFLOAD_NO_PASTA=1
  terminal --client b --new --command 'echo "$LOCAL_OFFLOAD_NO_PASTA:$LOCAL_OFFLOAD_PASTA_ACTIVE" >out; sleep 60'
  wait_for test -s "$D/out"
  [ "$(cat "$D/out")" = "1:" ]
}
