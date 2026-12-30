#!/usr/bin/env bash
# Claude Code WorktreeRemove hook: removes a worktree that worktree-create.sh made.
#
# Reads .worktree_path from the hook JSON on stdin and runs `git worktree remove` (without
# --force: a worktree with changes stays, and removal fails). Then its branch worktree-<name>
# is deleted with `git branch -d`, which git refuses while the branch has commits not merged
# into the repository's HEAD or upstream: such a branch stays, with a line on stderr. Afterwards
# local-offload's pairing of the worktree, if any, is cleaned up in the background
# (pair.sh --prune: its services, sync and working-side folder). Exit 1 when the folder is
# still there.

main() {
  local path here branch common err
  command -v jq >/dev/null || { echo "local-offload worktree-remove: jq is missing" >&2; return 1; }
  path=$(jq -r '.worktree_path // empty')
  [[ -n $path ]] || { echo "local-offload worktree-remove: no worktree_path" >&2; return 1; }
  [[ -e $path ]] || return 0
  branch=$(git -C "$path" symbolic-ref -q --short HEAD 2>/dev/null)
  common=$(git -C "$path" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
  git -C "$path" worktree remove "$path" >&2 || return 1
  if [[ $branch == worktree-* && -n $common ]]; then
    # -C /: the hook may run inside the worktree, and git fails in a folder that is gone.
    err=$(git -C / --git-dir="$common" branch -d "$branch" 2>&1 >/dev/null) \
      || echo "local-offload: kept branch $branch: git branch -d refused: $err" >&2
  fi
  here=$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")
  if [[ -x $here/pair.sh ]]; then
    (cd / && nohup "$here/pair.sh" --prune >/dev/null 2>&1 &)
  fi
  [[ ! -e $path ]]
}

main
