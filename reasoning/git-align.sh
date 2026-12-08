#!/usr/bin/env bash
# Keep the project's two git repositories (one per side; Mutagen syncs the files but not
# .git) on the same commit and branch, without touching any file.
#
#   git-align.sh            align: move the side that is behind to the other side's commit
#   git-align.sh --check    report only. Exit 0 aligned, 1 needs aligning, 2 needs the user
#   git-align.sh --eol      set core.autocrlf=input in both repositories (identical checkout
#                           bytes; CRLF becomes LF on commit), then refresh both indexes
#
# Run it after any git command that moves HEAD (commit, checkout/switch, pull, merge, rebase,
# reset, stash pop) on either side, and before committing here. The side whose HEAD is an
# ancestor of the other's is behind: its branch, HEAD and index move forward; its files are
# already right because Mutagen synced them. It stops (exit 2) instead of guessing when the
# histories diverged, when the behind side's HEAD moved more recently than the ahead side's
# (that looks like a deliberate reset, which aligning would undo), or when the side to move
# has staged changes. Commits travel over the working side's SSH access to this host, as
# refs/local-offload/{working,reasoning}/HEAD in both repositories.
#
# The project is the one the current directory is in (its git top level), or
# $LOCAL_OFFLOAD_PROJECT_DIR; it must be paired (reasoning/pair.sh).
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"
load_env

MODE=align
case "${1:-}" in
  "") ;;
  --check) MODE=check ;;
  --eol) MODE=eol ;;
  -h|--help) sed -n '2,21s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
  *) die "Unknown argument: $1 (see --help)" ;;
esac

REPO="$(caller_project_dir)"
git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$REPO is not a git repository."
export LOCAL_OFFLOAD_PROJECT_DIR="$REPO"  # work-task.sh: the same project on the working side
g() { git -C "$REPO" "$@"; }
WORK="$HERE/work-task.sh"

# Files that git lists as modified only because their line endings differ from the index
# (an earlier CRLF checkout): when the converted content is the index blob, re-adding the
# file just records its current size and time. Nothing new is staged.
refresh_eol_only() {
  local f n=0
  g update-index -q --refresh >/dev/null 2>&1 || true
  while IFS= read -r -d '' f; do
    if [[ -f "$REPO/$f" && "$(g hash-object -- "$f" 2>/dev/null)" == "$(g rev-parse -q --verify ":$f" 2>/dev/null)" ]]; then
      g add -- "$f" 2>/dev/null && n=$((n + 1))
    fi
  done < <(g diff-files --name-only -z)
  ((n)) && info "refreshed $n file(s) that differed only in line endings" || true
}

if [[ "$MODE" == eol ]]; then
  g config core.autocrlf input
  refresh_eol_only
  ok "reasoning side: core.autocrlf=input in $REPO"
  "$WORK" git-eol -NoFlush
  exit
fi

# ---------------------------------------------------------------- both states
r_head="$(g rev-parse -q --verify HEAD || true)"
r_branch="$(g symbolic-ref -q --short HEAD || true)"
# When HEAD last moved here: the reflog entry's time (%gd with --date=unix), not the commit's.
r_moved="$(g log -g -1 --date=unix --format=%gd HEAD 2>/dev/null | tr -dc '0-9')"
r_moved="${r_moved:-0}"
[[ -n "$r_head" ]] || die "$REPO has no commits yet."

state_args=(git-state -NoFlush -ReasoningHead "$r_head")
[[ -n "$r_branch" ]] && state_args+=(-Branch "$r_branch")
out="$("$WORK" "${state_args[@]}" | tr -d '\r')" || die "git-state failed on the working side:"$'\n'"$out"
w_val() { sed -n "s/^$1=//p" <<<"$out" | tail -1; }
w_head="$(w_val HEAD)" w_branch="$(w_val BRANCH)" w_staged="$(w_val STAGED)" w_moved="$(w_val MOVED)"
[[ -n "$w_head" ]] || die "the working-side repository has no commits (or git-state output was unexpected):"$'\n'"$out"

label() { printf '%s @ %s' "${1:-(detached)}" "${2:0:12}"; }
info "reasoning side: $(label "$r_branch" "$r_head")"
info "working side:   $(label "$w_branch" "$w_head")"

if [[ "$r_head" == "$w_head" && "$r_branch" == "$w_branch" ]]; then
  ok "aligned"
  exit 0
fi

# git-state pushed the working side's HEAD here when the two differed.
g cat-file -e "$w_head^{commit}" 2>/dev/null \
  || die "commit ${w_head:0:12} did not arrive from the working side (git-state could not exchange commits)."

# ---------------------------------------------------------------- who is behind
if [[ "$r_head" == "$w_head" ]]; then
  # Same commit, different branch (checkout -b / switch on one side): newer move wins.
  if (( r_moved >= w_moved )); then behind=working; else behind=reasoning; fi
elif g merge-base --is-ancestor "$r_head" "$w_head"; then
  behind=reasoning
elif g merge-base --is-ancestor "$w_head" "$r_head"; then
  behind=working
else
  err "the histories diverged: neither commit contains the other."
  err "Decide with the user which side's commits to keep (merge or rebase on one side, then run this again)."
  exit 2
fi

if [[ "$behind" == reasoning ]]; then
  target_head="$w_head" target_branch="$w_branch" behind_moved="$r_moved" ahead_moved="$w_moved"
else
  target_head="$r_head" target_branch="$r_branch" behind_moved="$w_moved" ahead_moved="$r_moved"
fi

if [[ "$r_head" != "$w_head" ]] && (( behind_moved > ahead_moved )); then
  err "the $behind side is behind, but its HEAD moved more recently ($(date -d "@$behind_moved" '+%F %T')) than the other side's."
  err "That looks like a deliberate reset or checkout of an older commit; aligning would undo it."
  err "Ask the user which commit is right. To keep the older one, reset the other side to it too."
  exit 2
fi

if [[ "$MODE" == check ]]; then
  warn "the $behind side is behind: it would move to $(label "$target_branch" "$target_head")"
  exit 1
fi

# ---------------------------------------------------------------- move the behind side
if [[ "$behind" == working ]]; then
  adopt_args=(git-adopt -NoFlush -Sha "$target_head")
  [[ -n "$target_branch" ]] && adopt_args+=(-Branch "$target_branch")
  set +e; "$WORK" "${adopt_args[@]}"; code=$?; set -e
  case $code in
    0) ok "working side moved to $(label "$target_branch" "$target_head")" ;;
    3) exit 2 ;;  # staged changes on the working side; the message says so
    *) exit 2 ;;
  esac
  exit 0
fi

g diff --cached --quiet || die "this side has staged changes; aligning would unstage them. Commit or unstage first."
msg="local-offload: align with the working side"
if [[ -n "$target_branch" ]]; then
  current="$(g rev-parse -q --verify "refs/heads/$target_branch" || true)"
  if [[ -n "$current" && "$current" != "$target_head" ]] && ! g merge-base --is-ancestor "$current" "$target_head"; then
    err "branch $target_branch here is at ${current:0:12}, which is not an ancestor of ${target_head:0:12}: not a fast-forward."
    exit 2
  fi
  g update-ref -m "$msg" "refs/heads/$target_branch" "$target_head"
  g symbolic-ref -m "$msg" HEAD "refs/heads/$target_branch"
else
  g update-ref -m "$msg" --no-deref HEAD "$target_head"
fi
g reset -q
ok "reasoning side moved to $(label "$target_branch" "$target_head") (files untouched)"
