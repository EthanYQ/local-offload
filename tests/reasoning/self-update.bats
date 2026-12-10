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
  ORIGIN="$BATS_TEST_TMPDIR/origin.git"
  SRC="$BATS_TEST_TMPDIR/src"
  INSTALL="$BATS_TEST_TMPDIR/install"
  git init -q --bare -b main "$ORIGIN"
  git init -q -b main "$SRC"
  mkdir -p "$SRC/reasoning"
  cp "$REASONING_DIR/self-update.sh" "$REASONING_DIR/common.sh" "$SRC/reasoning/"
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

update() { run "$INSTALL/reasoning/self-update.sh" "$@"; }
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
