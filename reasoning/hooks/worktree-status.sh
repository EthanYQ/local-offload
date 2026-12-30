#!/usr/bin/env bash
# What removing a worktree would lose, for reasoning/claude-plugin (its vcs.status hook).
#
# Reads .worktree_path from the JSON on stdin and prints
#   {"changes":[{"path":"…","state":"modified|added|deleted|untracked|conflict"}],"unpublished":N}
# changes: what `git status` lists (ignored files are not listed). unpublished: commits of the
# worktree's HEAD that are on no other local branch and no remote-tracking branch.
# Exit 1, with the reason on stderr, when git cannot tell.

main() {
  local path branch changes unpublished
  command -v jq >/dev/null || { echo "local-offload worktree-status: jq is missing" >&2; return 1; }
  path=$(jq -r '.worktree_path // empty')
  [[ -n $path && -d $path ]] || { echo "local-offload worktree-status: no folder ${path:-given}" >&2; return 1; }
  set -o pipefail
  # --no-renames: a rename is one deleted and one added path, so every record is "XY path".
  changes=$(git -C "$path" status --porcelain=v1 -z --no-renames --untracked-files=normal |
    jq -Rsc 'split("\u0000") | map(select(length > 3) | .[0:2] as $s | {
      path: (.[3:] | rtrimstr("/")),
      state: (if $s == "??" then "untracked"
        elif ($s | test("U")) or $s == "AA" or $s == "DD" then "conflict"
        elif ($s | test("D")) then "deleted"
        elif ($s | test("A")) then "added"
        else "modified" end)})') || return 1
  branch=$(git -C "$path" symbolic-ref -q --short HEAD)
  # With --branches, --exclude takes the name without refs/heads/.
  unpublished=$(git -C "$path" rev-list --count HEAD --not ${branch:+--exclude="$branch"} --branches --remotes) || return 1
  jq -cn --argjson c "$changes" --argjson n "$unpublished" '{changes: $c, unpublished: $n}'
}

main
