#!/usr/bin/env bats
# pair.sh: the paired-projects cache the SessionStart hook reads.

load helpers

setup() {
  setup_fake_env
  PAIR="$REASONING_DIR/pair.sh"
  PROJECT="$BATS_TEST_TMPDIR/dev/my-app"
  mkdir -p "$PROJECT"
  CACHE="$HOME/.cache/local-offload/paired-projects"
  # Fake ssh: answers project-lookup with FAKE_LOOKUP_OUT and projects with
  # FAKE_PROJECTS_OUT / FAKE_PROJECTS_EXIT.
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
[[ "${1:-}" == -O ]] && exit 0
cmd="${!#}"
case "$cmd" in
  *"-Task projects"*) printf '%s\n' "$FAKE_PROJECTS_OUT"; exit "${FAKE_PROJECTS_EXIT:-0}" ;;
  *"-Task project-lookup"*) printf '%s\n' "$FAKE_LOOKUP_OUT" ;;
esac
exit 0
SSH
  chmod +x "$BATS_TEST_TMPDIR/bin/ssh"
  export FAKE_PROJECTS_OUT
  FAKE_PROJECTS_OUT=$'WORKING_DEV_ROOT=D:\\dev\r\nREASONING_DEV_ROOT=/dev-root\r\n'
  FAKE_PROJECTS_OUT+=$'PROJECT=my-app\t'"$PROJECT"$'\tD:\\dev\\my-app\t5173\r\n'
  FAKE_PROJECTS_OUT+=$'PROJECT=other\t/srv/other dir\tD:\\dev\\other\t5174\r'
}

@test "--status on a paired project writes the cache from projects" {
  export FAKE_LOOKUP_OUT="PAIRED=my-app"
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [ "$(cat "$CACHE")" = "$PROJECT"$'\tmy-app\n/srv/other dir\tother' ]
}

@test "--status on an unpaired project writes the cache too" {
  export FAKE_LOOKUP_OUT="CANDIDATE=D:\\dev\\my-app"
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 11 ]
  grep -qxF "$PROJECT"$'\tmy-app' "$CACHE"
}

@test "a failed projects call keeps the old cache" {
  export FAKE_LOOKUP_OUT="PAIRED=my-app" FAKE_PROJECTS_EXIT=255
  mkdir -p "$(dirname "$CACHE")"
  echo "/old/path" >"$CACHE"
  cd "$PROJECT"
  run "$PAIR" --status
  [ "$status" -eq 0 ]
  [ "$(cat "$CACHE")" = /old/path ]
}
