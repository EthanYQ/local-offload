#!/usr/bin/env bats
# chrome-ready.sh: the timeout covers chrome-start and the wait for CDP together.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  setup_fake_env
  # A copy of the script in a fake skill tree whose work-task.sh hangs, as a slow
  # chrome-start would; CDP never answers; the tunnel port is listening.
  TREE="$BATS_TEST_TMPDIR/skill/reasoning"
  mkdir -p "$TREE"
  cp "$REASONING_DIR/chrome-ready.sh" "$REASONING_DIR/common.sh" "$TREE/"
  printf '#!/usr/bin/env bash\nexec sleep 20\n' >"$TREE/work-task.sh"
  printf '#!/usr/bin/env bash\nexit 7\n' >"$BATS_TEST_TMPDIR/bin/curl"
  printf '#!/usr/bin/env bash\necho LISTEN\n' >"$BATS_TEST_TMPDIR/bin/ss"
  chmod +x "$TREE/work-task.sh" "$BATS_TEST_TMPDIR/bin/curl" "$BATS_TEST_TMPDIR/bin/ss"
}

@test "a slow chrome-start counts against the timeout" {
  local start=$SECONDS
  run --separate-stderr "$TREE/chrome-ready.sh" --timeout 2
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"within 2s"* ]]
  ((SECONDS - start <= 5))
}

@test "tunnel down: exit 3 without running chrome-start" {
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BATS_TEST_TMPDIR/bin/ss"
  run --separate-stderr "$TREE/chrome-ready.sh" --timeout 2
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"Tunnel is down"* ]]
}
