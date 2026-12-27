#!/usr/bin/env bats
# session-start.sh: SessionStart hook printing the bridge and pairing status in one line.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  # The tests may themselves run in a session's namespace.
  unset LOCAL_OFFLOAD_PASTA_ACTIVE LOCAL_OFFLOAD_NO_PASTA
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
  # No release check unless a test turns it on (it would fetch from this checkout's origin).
  export LOCAL_OFFLOAD_UPDATE_CHECK=0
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
  [ "$(context)" = "local-offload: tunnel up, CDP up; this folder is paired (project my-app) — run pair.sh --init (starts its sync) before the first \$WORK call. WARNING: this session is not inside a pasta network namespace: ss -tn here shows this host's connections; run reasoning/setup-pasta.sh as root, then restart Claude Code." ]
}

@test "opted out with LOCAL_OFFLOAD_NO_PASTA=1: no isolation warning" {
  write_env "$(listen)" "$(listen)" "REASONING_DEV_ROOT=$DEV_ROOT"
  export LOCAL_OFFLOAD_NO_PASTA=1
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [[ "$(context)" == *"tunnel up"* && "$(context)" != *"not inside a pasta"* ]]
}

@test "inside a pasta network namespace: no isolation warning" {
  write_env "$(listen)" "$(listen)" "REASONING_DEV_ROOT=$DEV_ROOT"
  export LOCAL_OFFLOAD_PASTA_ACTIVE=1
  run --separate-stderr session "$PROJECT"
  [ "$status" -eq 0 ]
  [[ "$(context)" != *"not inside a pasta"* ]]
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

# An installed skill: a clone of a bare origin, on the branch release at v1.0.0; origin also
# has v1.1.0. The daily fetch already ran (fresh stamp) unless a test removes the stamp.
make_install() {
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.invalid
  local src="$BATS_TEST_TMPDIR/src"
  git init -q --bare -b main "$BATS_TEST_TMPDIR/origin.git"
  git init -q -b main "$src"
  git -C "$src" commit -q --allow-empty -m one && git -C "$src" tag v1.0.0
  git -C "$src" commit -q --allow-empty -m two && git -C "$src" tag v1.1.0
  git -C "$src" push -q "$BATS_TEST_TMPDIR/origin.git" main --tags
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/install"
  git -C "$BATS_TEST_TMPDIR/install" switch -q -c release v1.0.0
  export LOCAL_OFFLOAD_SKILL_DIR="$BATS_TEST_TMPDIR/install" LOCAL_OFFLOAD_UPDATE_CHECK=1
  mkdir -p "$HOME/.cache/local-offload" && touch "$HOME/.cache/local-offload/last-fetch"
}

@test "a newer local release tag is named, with the tunnel up or down" {
  make_install
  run session "$PROJECT"
  [[ "$(context)" == *"tunnel DOWN"*"local-offload v1.1.0 is available (installed: v1.0.0)"*"self-update.sh"* ]]
  write_env "$(listen)" "$(free_port)" "REASONING_DEV_ROOT=$DEV_ROOT"
  run session "$PROJECT"
  [[ "$(context)" == *"tunnel up"*"v1.1.0 is available"* ]]
}

@test "no notice at the newest release" {
  make_install
  git -C "$LOCAL_OFFLOAD_SKILL_DIR" merge -q --ff-only v1.1.0
  run session "$PROJECT"
  [[ "$(context)" != *available* ]]
}

@test "on the branch main: names the commits origin/main has" {
  make_install
  git -C "$LOCAL_OFFLOAD_SKILL_DIR" switch -q main
  git -C "$LOCAL_OFFLOAD_SKILL_DIR" reset -q --hard v1.0.0
  run session "$PROJECT"
  [[ "$(context)" == *"origin/main has 1 new commit(s)"*"--channel main"* ]]
}

@test "a stale stamp starts a background fetch of the tags and the hook still returns at once" {
  make_install
  git -C "$LOCAL_OFFLOAD_SKILL_DIR" tag -d v1.1.0 >/dev/null
  rm -f "$HOME/.cache/local-offload/last-fetch"
  run session "$PROJECT"
  [ "$status" -eq 0 ]
  [[ "$(context)" != *available* ]]
  [ -e "$HOME/.cache/local-offload/last-fetch" ]
  for _ in $(seq 50); do git -C "$LOCAL_OFFLOAD_SKILL_DIR" rev-parse -q --verify v1.1.0 >/dev/null && break; sleep 0.1; done
  git -C "$LOCAL_OFFLOAD_SKILL_DIR" rev-parse -q --verify v1.1.0
}

@test "a worktree inside its repository: the line says to move it next to the repository" {
  write_env "$(listen)" "$(listen)" "REASONING_DEV_ROOT=$DEV_ROOT"
  git -C "$PROJECT" init -q
  git -C "$PROJECT" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  git -C "$PROJECT" worktree add -q "$PROJECT/trees/wt" -b wt
  mkdir -p "$(dirname "$CACHE")"
  printf '%s\t%s\n' "$PROJECT" my-app >"$CACHE"
  run --separate-stderr session "$PROJECT/trees/wt"
  [ "$status" -eq 0 ]
  [[ "$(context)" == *"this git worktree lies inside its repository"*"git worktree move it to $DEV_ROOT/my-app-wt"* ]]
}

@test "an unpaired worktree next to its repository: the line says pair.sh --init pairs it" {
  write_env "$(listen)" "$(listen)" "REASONING_DEV_ROOT=$DEV_ROOT"
  git -C "$PROJECT" init -q
  git -C "$PROJECT" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  git -C "$PROJECT" worktree add -q "$DEV_ROOT/my-app-wt" -b wt
  mkdir -p "$(dirname "$CACHE")"
  printf '%s\t%s\n' "$PROJECT" my-app >"$CACHE"
  run --separate-stderr session "$DEV_ROOT/my-app-wt"
  [[ "$(context)" == *"this folder is a git worktree without a pairing of its own"* ]]
  printf '%s\t%s\n' "$DEV_ROOT/my-app-wt" my-app-wt >>"$CACHE"
  run --separate-stderr session "$DEV_ROOT/my-app-wt"
  [[ "$(context)" == *"this folder is paired (project my-app-wt)"* ]]
}
