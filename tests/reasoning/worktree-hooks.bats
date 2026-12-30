#!/usr/bin/env bats
# worktree-create.sh / worktree-remove.sh: Claude Code's WorktreeCreate / WorktreeRemove hooks
# put worktrees next to the repository.

bats_require_minimum_version 1.5.0

load helpers

setup() {
  CREATE="$REASONING_DIR/hooks/worktree-create.sh"
  REMOVE="$REASONING_DIR/hooks/worktree-remove.sh"
  REPO="$BATS_TEST_TMPDIR/dev/app"
  mkdir -p "$REPO/src"
  git -C "$REPO" init -q -b main
  git -C "$REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  REPO="$(cd "$REPO" && pwd -P)"
}

create() { jq -n --arg d "$1" --arg n "$2" '{hook_event_name:"WorktreeCreate",cwd:$d,name:$n}' | "$CREATE"; }

@test "creates <parent>/<repo>-<name> on branch worktree-<name> and prints only the path on stdout" {
  run --separate-stderr create "$REPO/src" bold-oak
  [ "$status" -eq 0 ]
  [ "$output" = "$(dirname "$REPO")/app-bold-oak" ]
  [ "$(git -C "$output" branch --show-current)" = worktree-bold-oak ]
  [[ "$stderr" == *"next to the repository"* ]]
}

@test "from inside a worktree, the new one is still named after the main repository" {
  run --separate-stderr create "$REPO" one
  run --separate-stderr create "$(dirname "$REPO")/app-one" two
  [ "$status" -eq 0 ]
  [ "$output" = "$(dirname "$REPO")/app-two" ]
}

@test "fails when the folder exists or the folder is not in a repository" {
  mkdir -p "$(dirname "$REPO")/app-taken"
  run --separate-stderr create "$REPO" taken
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  mkdir -p "$BATS_TEST_TMPDIR/plain"
  run --separate-stderr create "$BATS_TEST_TMPDIR/plain" x
  [ "$status" -eq 1 ]
}

@test "remove deletes a merged worktree branch and keeps one with unmerged commits" {
  export HOME="$BATS_TEST_TMPDIR/home"; mkdir -p "$HOME"
  run --separate-stderr create "$REPO" merged
  local path=$output
  run --separate-stderr bash -c "jq -n --arg p '$path' '{worktree_path:\$p}' | '$REMOVE'"
  [ "$status" -eq 0 ]
  ! git -C "$REPO" rev-parse -q --verify refs/heads/worktree-merged
  run --separate-stderr create "$REPO" ahead
  path=$output
  git -C "$path" -c user.name=t -c user.email=t@t commit -q --allow-empty -m work
  run --separate-stderr bash -c "jq -n --arg p '$path' '{worktree_path:\$p}' | '$REMOVE'"
  [ "$status" -eq 0 ]
  [ ! -e "$path" ]
  git -C "$REPO" rev-parse -q --verify refs/heads/worktree-ahead
  [[ "$stderr" == *"kept branch worktree-ahead"* ]]
}

@test "remove deletes the merged branch when it runs from inside the worktree" {
  export HOME="$BATS_TEST_TMPDIR/home"; mkdir -p "$HOME"
  run --separate-stderr create "$REPO" within
  local path=$output
  run --separate-stderr bash -c "cd '$path' && jq -n --arg p '$path' '{worktree_path:\$p}' | '$REMOVE'"
  [ "$status" -eq 0 ]
  [ ! -e "$path" ]
  [[ "$stderr" != *"kept branch"* ]]
  run ! git -C "$REPO" rev-parse -q --verify refs/heads/worktree-within
}

@test "remove deletes a clean worktree and keeps one with changes" {
  export HOME="$BATS_TEST_TMPDIR/home"; mkdir -p "$HOME"
  run --separate-stderr create "$REPO" gone
  local path=$output
  run --separate-stderr bash -c "jq -n --arg p '$path' '{worktree_path:\$p}' | '$REMOVE'"
  [ "$status" -eq 0 ]
  [ ! -e "$path" ]
  run --separate-stderr create "$REPO" dirty
  path=$output
  echo x >"$path/new.txt"
  run --separate-stderr bash -c "jq -n --arg p '$path' '{worktree_path:\$p}' | '$REMOVE'"
  [ "$status" -ne 0 ]
  [ -e "$path/new.txt" ]
}
