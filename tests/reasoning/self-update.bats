#!/usr/bin/env bats

load helpers

# A bare origin, a source clone that commits and tags, and an install cloned from origin
# (on main at the newest commit). Tags: v1.0.0 (lightweight), v1.1.0 (annotated), then one
# untagged commit on main. The install holds the scripts under test, as a real one does.
setup() {
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
  export GIT_CONFIG_NOSYSTEM=1
  # The bridge is set up (its contents do not matter to the fakes).
  export LOCAL_OFFLOAD_ENV="$BATS_TEST_TMPDIR/reasoning.env"
  : >"$LOCAL_OFFLOAD_ENV"
  ORIGIN="$BATS_TEST_TMPDIR/origin.git"
  SRC="$BATS_TEST_TMPDIR/src"
  INSTALL="$BATS_TEST_TMPDIR/install"
  git init -q --bare -b main "$ORIGIN"
  git init -q -b main "$SRC"
  mkdir -p "$SRC/reasoning"
  cp "$REASONING_DIR/self-update.sh" "$REASONING_DIR/common.sh" "$REASONING_DIR/bridge-users.sh" "$SRC/reasoning/"
  # Stand-ins for the other steps: they log their arguments and answer as the test says.
  export FAKE_LOG="$BATS_TEST_TMPDIR/fake.log"
  cat >"$SRC/reasoning/work-task.sh" <<'EOF'
#!/usr/bin/env bash
echo "work-task $*" >>"$FAKE_LOG"
[[ "$1" == __version__ ]] && { echo "PROTOCOL=5"; echo "REV=${FAKE_WORK_REV:-v9.9.9}"; exit 0; }
exit "${FAKE_WORK_EXIT:-0}"
EOF
  cat >"$SRC/reasoning/setup-claude.sh" <<'EOF'
#!/usr/bin/env bash
echo "setup-claude $*" >>"$FAKE_LOG"
echo "CLAUDE_RESTART=${FAKE_CLAUDE:-not-needed}"
exit "${FAKE_CLAUDE_EXIT:-0}"
EOF
  cat >"$SRC/reasoning/bridge-restart.sh" <<'EOF'
#!/usr/bin/env bash
echo "bridge-restart $*" >>"$FAKE_LOG"
echo "BRIDGE=${FAKE_BRIDGE:-current}"
[[ "${FAKE_BRIDGE:-current}" == failed ]] && { echo "RESCUE_PORT=2322"; exit 1; }
exit 0
EOF
  cat >"$SRC/reasoning/probe.sh" <<'EOF'
#!/usr/bin/env bash
echo "probe $*" >>"$FAKE_LOG"
exit "${FAKE_PROBE_EXIT:-0}"
EOF
  chmod +x "$SRC"/reasoning/*.sh
  echo 3 >"$SRC/PROTOCOL"
  git -C "$SRC" add -A
  git -C "$SRC" commit -q -m first
  [[ "${NO_TAGS:-}" ]] || git -C "$SRC" tag v1.0.0
  add_commit second
  [[ "${NO_TAGS:-}" ]] || git -C "$SRC" tag -a v1.1.0 -m v1.1.0
  add_commit untagged
  git -C "$SRC" remote add origin "$ORIGIN"
  git -C "$SRC" push -q origin main --tags
  git clone -q "$ORIGIN" "$INSTALL"
}

add_commit() {
  echo "$1" >"$SRC/$1.txt"
  git -C "$SRC" add -A
  git -C "$SRC" commit -q -m "$1"
}

update() { run "$INSTALL/reasoning/self-update.sh" --only reasoning "$@"; }
head_of() { git -C "$INSTALL" rev-parse HEAD; }
branch_of() { git -C "$INSTALL" rev-parse --abbrev-ref HEAD; }
commit_of() { git -C "$SRC" rev-parse "$1^{commit}"; }

@test "moves the install to the newest v* tag on the branch release, not to newer untagged commits" {
  update
  [ "$status" -eq 0 ]
  [[ "$output" == *"release v1.1.0"* ]]
  [ "$(branch_of)" = release ]
  [ "$(head_of)" = "$(commit_of v1.1.0)" ]
  [ "$(head_of)" != "$(commit_of main)" ]
  [ "$(git -C "$INSTALL" describe --tags)" = v1.1.0 ]
}

@test "leaves a later commit on main out until it is tagged, then fast-forwards release to the tag" {
  update
  [ "$status" -eq 0 ]
  add_commit later
  git -C "$SRC" push -q origin main
  update
  [ "$status" -eq 0 ]
  [ "$(head_of)" = "$(commit_of v1.1.0)" ]
  git -C "$SRC" tag -a v1.10.0 -m v1.10.0
  git -C "$SRC" tag v1.11.0-rc1
  git -C "$SRC" push -q origin --tags
  update
  [ "$status" -eq 0 ]
  [ "$(branch_of)" = release ]
  # Version sort (v1.10.0 is newer than v1.1.0); pre-release tags are not releases.
  [ "$(head_of)" = "$(commit_of v1.10.0)" ]
}

@test "exits 2 and changes nothing when the checkout has uncommitted changes" {
  before="$(head_of)"
  echo 'local edit' >>"$INSTALL/PROTOCOL"
  update
  [ "$status" -eq 2 ]
  [[ "$output" == *PROTOCOL* ]]
  [ "$(branch_of)" = main ]
  [ "$(head_of)" = "$before" ]
}

@test "follows the main tip with --channel main, also from the branch release" {
  update
  [ "$(branch_of)" = release ]
  add_commit later
  git -C "$SRC" push -q origin main
  update --channel main
  [ "$status" -eq 0 ]
  [ "$(branch_of)" = main ]
  [ "$(head_of)" = "$(commit_of main)" ]
}

@test "a local release that is only behind is switched to and fast-forwarded" {
  update
  git -C "$INSTALL" switch -q main
  add_commit later
  git -C "$SRC" tag -a v1.2.0 -m v1.2.0
  git -C "$SRC" push -q origin main --tags
  update
  [ "$status" -eq 0 ]
  [ "$(branch_of)" = release ]
  [ "$(head_of)" = "$(commit_of v1.2.0)" ]
}

@test "a diverged local release is not switched to: exit 1, still on main" {
  git -C "$INSTALL" branch release v1.0.0
  git -C "$INSTALL" switch -q release
  echo local >"$INSTALL/local.txt"
  git -C "$INSTALL" add -A
  git -C "$INSTALL" commit -q -m local
  git -C "$INSTALL" switch -q main
  before="$(head_of)"
  diverged="$(git -C "$INSTALL" rev-parse release)"
  update
  [ "$status" -eq 1 ]
  [[ "$output" == *"release has diverged from v1.1.0"* ]]
  [ "$(branch_of)" = main ]
  [ "$(head_of)" = "$before" ]
  [ "$(git -C "$INSTALL" rev-parse release)" = "$diverged" ]
}

@test "on release with local commits past the tag: exit 0 with a note, not a release claim" {
  update
  echo local >"$INSTALL/local.txt"
  git -C "$INSTALL" add -A
  git -C "$INSTALL" commit -q -m local
  local before; before="$(head_of)"
  update
  [ "$status" -eq 0 ]
  [[ "$output" != *"release v1.1.0 (branch release)"* ]]
  [[ "$output" == *"1 local commit(s) past v1.1.0"* ]]
  [[ "$output" == *"not at release v1.1.0"* ]]
  [ "$(head_of)" = "$before" ]
}

@test "refuses a checkout on another branch" {
  git -C "$INSTALL" switch -q -c topic
  update
  [ "$status" -eq 1 ]
  [[ "$output" == *"branch topic"* ]]
  [ "$(branch_of)" = topic ]
}

@test "rejects an unknown channel" {
  update --channel nightly
  [ "$status" -eq 1 ]
}

@test "fast-forwards the current branch and says so when the remote has no v* tag yet" {
  rm -rf "$ORIGIN" "$SRC" "$INSTALL"
  NO_TAGS=1 setup
  git -C "$INSTALL" reset -q --hard HEAD~1
  update
  [ "$status" -eq 0 ]
  [[ "$output" == *"no release tag"* ]]
  [ "$(branch_of)" = main ]
  [ "$(head_of)" = "$(commit_of main)" ]
}

@test "refuses a detached HEAD when there is no release tag yet" {
  rm -rf "$ORIGIN" "$SRC" "$INSTALL"
  NO_TAGS=1 setup
  git -C "$INSTALL" switch -q --detach HEAD~1
  before="$(head_of)"
  update
  [ "$status" -eq 1 ]
  [[ "$output" == *"detached HEAD"*"--channel main"* ]]
  [ "$(head_of)" = "$before" ]
}

both() { run "$INSTALL/reasoning/self-update.sh" "$@"; }
steps() { grep -v __version__ "$FAKE_LOG"; }

@test "updates both sides, sets up Claude Code, restarts a stale bridge, probes; KEY=value results" {
  both
  [ "$status" -eq 0 ]
  [ "$(branch_of)" = release ]
  [ "$(steps)" = $'work-task self-update\nsetup-claude \nbridge-restart --if-stale\nprobe ' ]
  [[ "$output" == *$'REASONING=updated\nREASONING_FROM='*$'\nREASONING_TO=v1.1.0\nWORKING=updated\nWORKING_FROM=v9.9.9\nWORKING_TO=v9.9.9\nCLAUDE_RESTART=not-needed\nBRIDGE=current\nPROBE=ok' ]]
}

@test "the steps after the reasoning side run the updated script" {
  # A release whose self-update.sh marks its run: the old install must exec into it.
  sed -i 's|^if \[\[ "\$phase" == rest \]\]; then|&\n  echo "NEW-SCRIPT" >>"$FAKE_LOG"|' "$SRC/reasoning/self-update.sh"
  git -C "$SRC" commit -qam marked
  git -C "$SRC" tag -a v1.2.0 -m v1.2.0
  git -C "$SRC" push -q origin main --tags
  both
  [ "$status" -eq 0 ]
  grep -qx NEW-SCRIPT "$FAKE_LOG"
}

@test "passes --channel main to the working side" {
  both --channel main
  [ "$status" -eq 0 ]
  grep -qx 'work-task self-update -Channel main' "$FAKE_LOG"
}

@test "does not touch the working side when the reasoning side is dirty" {
  echo 'local edit' >>"$INSTALL/PROTOCOL"
  both
  [ "$status" -eq 2 ]
  [ ! -e "$FAKE_LOG" ]
  [[ "$output" == *$'REASONING=dirty\nREASONING_FROM='*$'WORKING=skipped\nCLAUDE_RESTART=skipped\nBRIDGE=skipped\nPROBE=skipped' ]]
}

@test "an unreachable working side stops before setup-claude, the bridge and the probe" {
  FAKE_WORK_EXIT=255 both
  [ "$status" -eq 1 ]
  [ "$(steps)" = 'work-task self-update' ]
  [[ "$output" == *$'WORKING=unreachable\n'*$'CLAUDE_RESTART=skipped\nBRIDGE=skipped\nPROBE=skipped' ]]
}

@test "a dirty working side exits 2" {
  FAKE_WORK_EXIT=2 both
  [ "$status" -eq 2 ]
  [[ "$output" == *WORKING=dirty* ]]
}

@test "CLAUDE_RESTART=needed is passed on and still exits 0" {
  FAKE_CLAUDE=needed both
  [ "$status" -eq 0 ]
  [[ "$output" == *CLAUDE_RESTART=needed* ]]
}

@test "a failed bridge restart reports the rescue port and skips the probe" {
  FAKE_BRIDGE=failed both
  [ "$status" -eq 1 ]
  [[ "$output" == *$'BRIDGE=failed\nRESCUE_PORT=2322\nPROBE=skipped' ]]
  ! grep -q '^probe' "$FAKE_LOG"
}

@test "a bridge left stale still gets probed but fails the update" {
  FAKE_BRIDGE=stale both
  [ "$status" -eq 1 ]
  [[ "$output" == *$'BRIDGE=stale\nPROBE=ok' ]]
}

@test "a failing probe fails the update" {
  FAKE_PROBE_EXIT=1 both
  [ "$status" -eq 1 ]
  [[ "$output" == *PROBE=fail ]]
}

@test "before the bridge is set up only the reasoning side is updated, with exit 0" {
  rm -f "$LOCAL_OFFLOAD_ENV"
  both
  [ "$status" -eq 0 ]
  [[ "$output" == *REASONING=updated* && "$output" == *WORKING=skipped* && "$output" == *PROBE=skipped* ]]
  [ ! -e "$FAKE_LOG" ]
}

@test "another session using the bridge defers the whole update; --force goes ahead" {
  mkdir -p "$HOME/.cache/local-offload/bridge-use"
  touch "$HOME/.cache/local-offload/bridge-use/other.last"
  before="$(head_of)"
  run "$INSTALL/reasoning/self-update.sh"
  [ "$status" -eq 3 ]
  [[ "$output" == *"USER=other"* && "$output" == *"REASONING=busy"* ]]
  [ "$(head_of)" = "$before" ]
  [ ! -e "$FAKE_LOG" ]
  run "$INSTALL/reasoning/self-update.sh" --force
  [ "$status" -eq 0 ]
  [[ "$output" == *"REASONING=updated"* ]]
}
