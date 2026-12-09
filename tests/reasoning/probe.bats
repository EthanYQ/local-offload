#!/usr/bin/env bats

load helpers

setup() {
  setup_fake_env
  PROBE="$REASONING_DIR/probe.sh"
  # probe.sh needs a listening tunnel and the managed ssh alias block.
  cat >"$BATS_TEST_TMPDIR/bin/ss" <<'SS'
#!/usr/bin/env bash
echo LISTEN
SS
  chmod +x "$BATS_TEST_TMPDIR/bin/ss"
  export SSH_CONFIG="$BATS_TEST_TMPDIR/ssh_config"
  printf '# >>> local-offload fake >>>\nHost fake\n# <<< local-offload fake <<<\n' >"$SSH_CONFIG"
  # Fake ssh: only `-Task __version__` is answered specially (FAKE_VERSION_OUT / _EXIT);
  # every other call gets the harmless output the other checks need.
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
[[ "${1:-}" == -O ]] && exit 0
cmd="${!#}"
if [[ "$cmd" == *"-Task __version__"* ]]; then
  printf '%s\n' "$FAKE_VERSION_OUT"
  exit "${FAKE_VERSION_EXIT:-0}"
fi
echo run-task-ok
SSH
  chmod +x "$BATS_TEST_TMPDIR/bin/ssh"
  export LOCAL_PROTOCOL
  LOCAL_PROTOCOL="$(tr -d '[:space:]' <"$REPO_ROOT/PROTOCOL")"
}

protocol_line() { grep -A1 'protocol' <<<"$output"; }

@test "equal protocols give [ OK ] protocol" {
  export FAKE_VERSION_OUT=$'PROTOCOL='"$LOCAL_PROTOCOL"$'\nREV=abc1234'
  run "$PROBE"
  [[ "$output" == *"[ OK ] protocol"* ]]
  [[ "$output" == *"abc1234"* ]]
}

@test "a lower working-side protocol fails and says self-update" {
  export FAKE_VERSION_OUT=$'PROTOCOL=0\nREV=abc1234'
  run "$PROBE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"[FAIL] protocol"* ]]
  [[ "$(protocol_line)" == *"self-update"* ]]
}

@test "a higher working-side protocol fails and says to pull here" {
  export FAKE_VERSION_OUT=$'PROTOCOL=99\nREV=abc1234'
  run "$PROBE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"[FAIL] protocol"* ]]
  [[ "$(protocol_line)" == *"pull --ff-only"* ]]
}

@test "a working side that does not know __version__ warns, with self-update" {
  export FAKE_VERSION_OUT='未知任务：__version__'
  export FAKE_VERSION_EXIT=1
  run "$PROBE"
  [[ "$output" == *"[WARN] protocol"* ]]
  [[ "$(protocol_line)" == *"self-update"* ]]
  [[ "$output" != *"[FAIL] protocol"* ]]
}
