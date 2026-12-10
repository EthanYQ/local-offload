#!/usr/bin/env bash
# Update the reasoning-side install (the checkout this script is in, normally
# ~/.claude/skills/local-offload) to the newest release.
#
#   reasoning/self-update.sh [--channel release|main]
#
# release (default): fetch the tags and fast-forward the branch release to the newest vX.Y.Z
#   tag. The branch is created from the tag if missing; a checkout on main (or a detached
#   HEAD) is switched to it. Until the first tag exists: git pull --ff-only of main.
# main: switch to main and git pull --ff-only (follows the main tip; for testing).
# Exit codes: 0 updated or already current; 2 uncommitted changes (listed, nothing touched);
# 1 git failed, or the checkout is on another branch.
# The working side has the same logic: reasoning/work-task.sh self-update.
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"
REPO="$(cd "$HERE/.." && pwd -P)"

channel=release
while (($#)); do
  case "$1" in
    --channel)
      [[ "${2:-}" =~ ^(release|main)$ ]] || die "--channel takes release or main"
      channel="$2"
      shift 2
      ;;
    -h|--help) sed -n '2,14s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

g() { git -C "$REPO" "$@"; }

dirty="$(g status --porcelain)" || die "git status failed in $REPO"
if [[ -n "$dirty" ]]; then
  err "$REPO has uncommitted changes; not updated:"
  printf '%s\n' "$dirty" >&2
  exit 2
fi
branch="$(g symbolic-ref --short -q HEAD || true)"

if [[ "$channel" == release ]]; then
  g fetch --tags --quiet || die "git fetch failed in $REPO"
  tag="$(g tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
  if [[ -n "$tag" ]]; then
    if [[ "$branch" != release ]]; then
      [[ -z "$branch" || "$branch" == main ]] ||
        die "$REPO is on the branch $branch (not main or release); not updated. Switch to main and retry, or use --channel main."
      if g show-ref --verify --quiet refs/heads/release; then
        g switch --quiet release || die "git switch release failed in $REPO"
      else
        g switch --quiet --no-track -c release "$tag" || die "git switch -c release $tag failed in $REPO"
      fi
      info "switched from ${branch:-a detached HEAD} to the branch release"
    fi
    g merge --ff-only --quiet "$tag^{commit}" || die "the branch release cannot fast-forward to $tag in $REPO"
    ok "release $tag (branch release): $(g log --oneline -1)"
    exit 0
  fi
  info "no release tag (vX.Y.Z) yet: fast-forwarding the branch ${branch:-?} instead"
elif [[ "$branch" != main ]]; then
  g switch --quiet main || die "git switch main failed in $REPO"
fi
g pull --ff-only --quiet || die "git pull --ff-only failed in $REPO"
ok "$(g log --oneline -1)"
