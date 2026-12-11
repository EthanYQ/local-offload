#!/usr/bin/env bats
# session-start.sh: SessionStart hook printing the bridge and pairing status in one line.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  HOOK="$REASONING_DIR/hooks/session-start.sh"
  export HOME="$BATS_TEST_TMPDIR/home"
  DEV_ROOT="$BATS_TEST_TMPDIR/dev"
  PROJECT="$DEV_ROOT/my-app"
  mkdir -p "$HOME" "$PROJECT/src" "$BATS_TEST_TMPDIR/elsewhere"
  export LOCAL_OFFLOAD_ENV="$BATS_TEST_TMPDIR/reasoning.env"
  # Ports nothing listens on, unless a test opens a listener.
  write_env "$(free_port)" "$(free_port)" "REASONING_DEV_ROOT=$DEV_ROOT"
  CACHE="$HOME/.cache/local-offload/paired-projects"
  LISTENERS=()
}

teardown() {
  local pid
  for pid in "${LISTENERS[@]}"; do kill "$pid" 2>/dev/null || true; done
}

# write_env <ssh port> <cdp port> [extra KEY=value line]
write_env() {
  printf 'WORK_ALIAS=fake\nWORK_SSH_PORT=%s\nCDP_PORT=%s\n%s\n' "$1" "$2" "${3:-}" >"$LOCAL_OFFLOAD_ENV"
}

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

# Opens a TCP listener on 127.0.0.1 and prints its port.
listen() {
  local portfile="$BATS_TEST_TMPDIR/port.$RANDOM"
  python3 -c '
import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen()
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
time.sleep(30)' "$portfile" </dev/null >/dev/null 2>&1 &
  LISTENERS+=("$!")
  local i
  for i in $(seq 50); do [[ -s $portfile ]] && break; sleep 0.05; done
  cat "$portfile"
}

# session <cwd>: runs the hook as Claude Code does, limited to 1 s.
session() {
  jq -cn --arg c "$1" '{session_id:"s1",cwd:$c,hook_event_name:"SessionStart",source:"startup"}' \
    | timeout 1 "$HOOK"
}

context() { jq -r '.hookSpecificOutput.additionalContext' <<<"$output"; }

@test "tunnel port closed: the line says tunnel DOWN" {
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$output")" = SessionStart ]
  [[ "$(context)" == "local-offload: tunnel DOWN"* ]]
  [[ "$(context)" == *'"local-offload bridge"'* ]]
}

@test "tunnel and CDP listening, cwd in the paired cache: the line says paired" {
  write_env "$(listen)" "$(listen)" "REASONING_DEV_ROOT=$DEV_ROOT"
  mkdir -p "$(dirname "$CACHE")"
  printf '%s\t%s\n' "$DEV_ROOT/other" other >"$CACHE"
  printf '%s\t%s\n' "$PROJECT" my-app >>"$CACHE"
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(context)" = "local-offload: tunnel up, CDP up; this folder is paired (project my-app) — run pair.sh --init (starts its sync) before the first \$WORK call." ]
}

@test "a subfolder of a paired project counts as paired; a bare path line works" {
  write_env "$(listen)" "$(free_port)" "REASONING_DEV_ROOT=$DEV_ROOT"
  mkdir -p "$(dirname "$CACHE")"
  printf '%s\n' "$PROJECT" >"$CACHE"
  run --separate-stderr session "$PROJECT/src"
  [ "$status" -eq 0 ]
  [[ "$(context)" == "local-offload: tunnel up, CDP down; this folder is paired (project my-app)"*"pair.sh --init"* ]]
}

@test "tunnel up, folder not in the cache: the line says to run pair.sh --init" {
  write_env "$(listen)" "$(listen)" "REASONING_DEV_ROOT=$DEV_ROOT"
  mkdir -p "$(dirname "$CACHE")"
  printf '%s\n' "$PROJECT-two" >"$CACHE"
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [[ "$(context)" == *"this folder is not known to be paired"*"pair.sh --init"* ]]
}

@test "no cache file: the folder is not known to be paired" {
  write_env "$(listen)" "$(listen)" "REASONING_DEV_ROOT=$DEV_ROOT"
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [[ "$(context)" == *"not known to be paired"* ]]
}

@test "cwd outside the dev root: empty output" {
  run --separate-stderr session "$BATS_TEST_TMPDIR/elsewhere"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "without REASONING_DEV_ROOT the parent of REASONING_PROJECT is the dev root" {
  write_env "$(free_port)" "$(free_port)" "REASONING_PROJECT=$DEV_ROOT/first"
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [[ "$(context)" == "local-offload: tunnel DOWN"* ]]
  run --separate-stderr session "$BATS_TEST_TMPDIR/elsewhere"
  [ -z "$output" ]
}

@test "neither REASONING_DEV_ROOT nor REASONING_PROJECT: empty output" {
  write_env "$(free_port)" "$(free_port)"
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "missing reasoning.env: empty output, exit 0" {
  rm -f "$LOCAL_OFFLOAD_ENV"
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
}

@test "malformed stdin: empty output, exit 0" {
  run --separate-stderr bash -c 'echo "not json" | timeout 1 "$0"' "$HOOK"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
