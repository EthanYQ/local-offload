#!/usr/bin/env bats

load helpers

# A bare origin and a checkout of it that holds tools/release.sh with its helpers, on a clean
# main equal to origin/main, ready to release v1.1.0 after v1.0.0 (a minor release, so a PROTOCOL change is allowed). bats, shellcheck, the
# portable pwsh run and tools/test-working.sh are stand-ins that log their calls and pass.
setup() {
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME" "$BATS_TEST_TMPDIR/bin"
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
  export GIT_CONFIG_NOSYSTEM=1
  export LOCAL_OFFLOAD_PESTER_CACHE="$BATS_TEST_TMPDIR/cache"
  export FAKE_LOG="$BATS_TEST_TMPDIR/fake.log"
  : >"$FAKE_LOG"
  for tool in bats shellcheck; do
    printf '#!/usr/bin/env bash\necho "%s" >>"$FAKE_LOG"\n' "$tool" >"$BATS_TEST_TMPDIR/bin/$tool"
    chmod +x "$BATS_TEST_TMPDIR/bin/$tool"
  done
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

  ORIGIN="$BATS_TEST_TMPDIR/origin.git"
  R="$BATS_TEST_TMPDIR/repo"
  git init -q --bare -b main "$ORIGIN"
  git init -q -b main "$R"
  mkdir -p "$R/reasoning" "$R/tools" "$R/tests/working" "$R/working"
  cp "$REPO_ROOT/reasoning/common.sh" "$REPO_ROOT/reasoning/bridge-users.sh" "$R/reasoning/"
  cp "$REPO_ROOT/tools/release.sh" "$REPO_ROOT/tools/pester-cache.sh" "$R/tools/"
  printf '#!/usr/bin/env bash\necho portable >>"$FAKE_LOG"\n' >"$R/tests/run-working-portable.sh"
  printf '#!/usr/bin/env bash\necho test-working >>"$FAKE_LOG"\n' >"$R/tools/test-working.sh"
  chmod +x "$R/tests/run-working-portable.sh" "$R/tools/test-working.sh"
  echo 5 >"$R/PROTOCOL"
  echo 'Write-Output 1' >"$R/working/run-task.ps1"
  echo 'Describe x {}' >"$R/tests/working/x.Tests.ps1"
  printf '# Changelog\n\n## v1.0.0 — 2026-12-01\n' >"$R/CHANGELOG.md"
  git -C "$R" add -A
  git -C "$R" commit -qm init
  git -C "$R" tag -a v1.0.0 -m v1.0.0
  printf '# Changelog\n\n## v1.1.0 — 2026-12-14\n\n## v1.0.0 — 2026-12-01\n' >"$R/CHANGELOG.md"
  git -C "$R" commit -qam "changelog"
  git -C "$R" remote add origin "$ORIGIN"
  git -C "$R" push -q origin main v1.0.0
}

# Commit a change to the given file and push it.
commit_change() {
  echo "# $RANDOM" >>"$R/$1"
  git -C "$R" commit -qam "change $1"
  git -C "$R" push -q origin main
}

# Record a pass for the current HEAD, as test-working.sh does after a run.
record_pass() {
  # shellcheck source=/dev/null
  (source "$R/reasoning/common.sh" && source "$R/tools/pester-cache.sh" && pester_record "$R" 42)
}

pester_ran() { grep -qx test-working "$FAKE_LOG"; }

@test "release runs Pester on the working side when no pass is recorded" {
  run "$R/tools/release.sh" v1.1.0 --dry-run
  [ "$status" -eq 0 ]
  pester_ran
  [[ "$output" == *"v1.1.0 would be tagged now"* ]]
}

@test "release reuses a recorded pass for the same working-side code" {
  record_pass
  run "$R/tools/release.sh" v1.1.0 --dry-run
  [ "$status" -eq 0 ]
  ! pester_ran
  [[ "$output" == *"reusing the pass from "*", 42 passed)"* ]]
  grep -qx bats "$FAKE_LOG"
  grep -qx portable "$FAKE_LOG"
}

@test "release reuses the pass after a commit that touches only other files" {
  record_pass
  commit_change CHANGELOG.md
  run "$R/tools/release.sh" v1.1.0 --dry-run
  [ "$status" -eq 0 ]
  ! pester_ran
}

@test "release runs Pester again when working-side code changed" {
  for path in working/run-task.ps1 tests/working/x.Tests.ps1 PROTOCOL tools/test-working.sh; do
    record_pass
    commit_change "$path"
    : >"$FAKE_LOG"
    run "$R/tools/release.sh" v1.1.0 --dry-run
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    pester_ran || { echo "no run after changing $path"; false; }
  done
}

@test "release runs Pester again when the recorded pass is older than 7 days" {
  record_pass
  f="$(echo "$LOCAL_OFFLOAD_PESTER_CACHE"/*)"
  sed -i "s/^epoch=.*/epoch=$(($(date +%s) - 8 * 24 * 3600))/" "$f"
  run "$R/tools/release.sh" v1.1.0 --dry-run
  [ "$status" -eq 0 ]
  pester_ran
}

@test "release --retest runs Pester despite a recorded pass" {
  record_pass
  run "$R/tools/release.sh" v1.1.0 --dry-run --retest
  [ "$status" -eq 0 ]
  pester_ran
}

@test "a failed Pester run stops the release" {
  printf '#!/usr/bin/env bash\nexit 1\n' >"$R/tools/test-working.sh"
  git -C "$R" commit -qam "failing fake"
  git -C "$R" push -q origin main
  run "$R/tools/release.sh" v1.1.0 --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"Pester on the working side failed"* ]]
}

@test "no pass is recorded while working-side files have uncommitted or untracked changes" {
  echo '# edit' >>"$R/working/run-task.ps1"
  run record_pass
  [[ "$output" == *"not recorded"* ]]
  [ -z "$(ls -A "$LOCAL_OFFLOAD_PESTER_CACHE" 2>/dev/null)" ]
  git -C "$R" checkout -q -- working
  touch "$R/tests/working/new.Tests.ps1"
  run record_pass
  [[ "$output" == *"not recorded"* ]]
  [ -z "$(ls -A "$LOCAL_OFFLOAD_PESTER_CACHE" 2>/dev/null)" ]
}

@test "a pass is recorded with the commit and the count" {
  record_pass
  f="$(echo "$LOCAL_OFFLOAD_PESTER_CACHE"/*)"
  grep -qx "commit=$(git -C "$R" rev-parse --short HEAD)" "$f"
  grep -qx "passed=42" "$f"
}

@test "a bridge in use publishes the release but updates neither install: exit 3" {
  record_pass
  mkdir -p "$BATS_TEST_TMPDIR/installed/reasoning" "$HOME/.cache/local-offload/bridge-use"
  printf '#!/usr/bin/env bash\necho self-update >>"$FAKE_LOG"\n' >"$BATS_TEST_TMPDIR/installed/reasoning/self-update.sh"
  chmod +x "$BATS_TEST_TMPDIR/installed/reasoning/self-update.sh"
  touch "$HOME/.cache/local-offload/bridge-use/other.last"
  LOCAL_OFFLOAD_INSTALLED="$BATS_TEST_TMPDIR/installed" run "$R/tools/release.sh" v1.1.0
  [ "$status" -eq 3 ]
  [[ "$output" == *"UPDATE=deferred"* ]]
  git -C "$ORIGIN" rev-parse -q --verify refs/tags/v1.1.0
  ! grep -q self-update "$FAKE_LOG"
}
