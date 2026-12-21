#!/usr/bin/env bash
# Claude Code WorktreeCreate hook (EnterWorktree, claude --worktree, isolated subagents).
#
# Worktrees live next to the repository, never inside it: creates the worktree at
# <parent>/<repo>-<name> (the main worktree names <repo>) on a new branch worktree-<name>,
# from the remote's default branch (origin/HEAD) when there is one, else from HEAD, and
# prints its path as the last line of stdout. Everything else goes to stderr.
# Reads the hook JSON on stdin: .cwd and .name. Exit 1 (creation fails) when the folder or
# the branch already exists, or the folder is not in a git repository.

main() {
  local input cwd name main path branch base
  command -v jq >/dev/null || { echo "local-offload worktree-create: jq is missing" >&2; return 1; }
  input=$(cat)
  cwd=$(jq -r '.cwd // empty' <<<"$input")
  name=$(jq -r '.name // empty' <<<"$input")
  [[ -n $cwd && -d $cwd ]] || cwd=$PWD
  name=${name//[^A-Za-z0-9._-]/-}
  [[ -n $name ]] || { echo "local-offload worktree-create: no worktree name" >&2; return 1; }
  main=$(git -C "$cwd" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
  [[ -n $main ]] || { echo "local-offload worktree-create: $cwd is not in a git repository" >&2; return 1; }
  path="$(dirname "$main")/$(basename "$main")-$name"
  branch="worktree-$name"
  [[ ! -e $path ]] || { echo "local-offload worktree-create: $path already exists" >&2; return 1; }
  base=HEAD
  git -C "$main" rev-parse -q --verify origin/HEAD >/dev/null 2>&1 && base=origin/HEAD
  git -C "$main" worktree add -b "$branch" "$path" "$base" >&2 || return 1
  echo "local-offload: worktree $path (branch $branch, from $base), next to the repository" >&2
  printf '%s\n' "$path"
}

main
