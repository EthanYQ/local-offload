#!/usr/bin/env bash
# Claude Code WorktreeRemove hook: removes a worktree that worktree-create.sh made.
#
# Reads .worktree_path from the hook JSON on stdin and runs `git worktree remove` (without
# --force: a worktree with changes stays, and removal fails). The branch stays. Afterwards
# local-offload's pairing of the worktree, if any, is cleaned up in the background
# (pair.sh --prune: its services, sync and working-side folder). Exit 1 when the folder is
# still there.

main() {
  local path here
  command -v jq >/dev/null || { echo "local-offload worktree-remove: jq is missing" >&2; return 1; }
  path=$(jq -r '.worktree_path // empty')
  [[ -n $path ]] || { echo "local-offload worktree-remove: no worktree_path" >&2; return 1; }
  [[ -e $path ]] || return 0
  git -C "$path" worktree remove "$path" >&2 || return 1
  here=$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")
  if [[ -x $here/pair.sh ]]; then
    (cd / && nohup "$here/pair.sh" --prune >/dev/null 2>&1 &)
  fi
  [[ ! -e $path ]]
}

main
