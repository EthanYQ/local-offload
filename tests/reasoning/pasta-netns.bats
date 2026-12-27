#!/usr/bin/env bats
# pasta-netns.sh for real, and what the other scripts rely on inside and outside a session's
# namespaces. Skipped where pasta cannot start; CI prepares it with setup-pasta.sh.

load helpers
bats_require_minimum_version 1.5.0

setup() {
  setup_fake_env
  source "$REASONING_DIR/common.sh"
  N="$REASONING_DIR/pasta-netns.sh"
  if ! "$N" --check; then
    [ -z "${CI:-}" ] || { echo "pasta must work in CI"; return 1; }
    skip "pasta cannot start here"
  fi
}

@test "the command keeps its user, arguments and exit code" {
  run --separate-stderr "$N" -- bash -c 'id -u; id -g; printf "%s|" "$@"; exit 7' _ "a b" c
  [ "$status" -eq 7 ]
  [ "$output" = "$(id -u)"$'\n'"$(id -g)"$'\n'"a b|c|" ]
}

@test "ssh reads the user's own config" {
  home="$(getent passwd "$(id -u)" | cut -d: -f6)"
  run "$N" -- /usr/bin/ssh -G example.invalid
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"userknownhostsfile $home/.ssh/known_hosts"* ]]
}

@test "the address of the user's machine is not in the environment" {
  SSH_CLIENT="192.0.2.7 1 2" SSH_CONNECTION="192.0.2.7 1 192.0.2.8 2" run "$N" -- env
  [ "$status" -eq 0 ]
  [[ "$output" != *192.0.2.* ]]
  [[ "$output" == *LOCAL_OFFLOAD_PASTA_ACTIVE=1* ]]
}

@test "PIDs differ between sessions, and the host finds them" {
  first="$("$N" -- bash -c 'sleep 0 & echo $!')"
  "$N" -- bash -c 'sleep 30 & echo $! >"$1"; until [[ -e "$1.end" ]]; do sleep 0.1; done' _ "$BATS_TEST_TMPDIR/pid" 3>&- &
  outer=$!
  for _ in $(seq 50); do [ -s "$BATS_TEST_TMPDIR/pid" ] && break; sleep 0.1; done
  pid="$(cat "$BATS_TEST_TMPDIR/pid")"
  [ "$pid" -ge 300 ]
  [ "$pid" != "$first" ]
  pid_running "$pid"
  touch "$BATS_TEST_TMPDIR/pid.end"
  wait "$outer"
  run pid_running "$pid"
  [ "$status" -ne 0 ]
}

@test "each namespace has an ssh master of its own; outside, the alias's" {
  [ -z "$(mux_path_opts)" ]
  a="$("$N" -- bash -c 'source "$1"; mux_path_opts' _ "$REASONING_DIR/common.sh")"
  [[ "$a" == *"ControlPath=~/.ssh/lo-"[0-9]*"-%C" ]]
}
