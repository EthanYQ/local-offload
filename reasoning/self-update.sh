#!/usr/bin/env bash
# Update both installs to the newest release and bring everything that runs them up to
# date. Made for Claude to run and read: the last lines are KEY=value results.
#
#   reasoning/self-update.sh [--channel release|main] [--only reasoning|working] [--force]
#
# Steps: this reasoning-side checkout (normally ~/.claude/skills/local-offload); the working
# side's checkout (work-task.sh self-update); setup-claude.sh (hooks, browser MCP, the claude
# shell wrapper); bridge-restart.sh --if-stale (restarts the working side's bridge when its
# code changed, through a rescue tunnel); probe.sh. Everything after the first step runs the
# freshly updated scripts. A step runs only when the ones before it succeeded, so the two
# sides never drift further apart.
# While another session uses the bridge (bridge-users.sh) nothing is updated: REASONING=busy,
# exit 3. Run it again later; --force updates anyway.
# --only updates that side's checkout and does nothing else. Before the bridge is set up
# (no reasoning.env) only this side is updated, with exit 0.
#
# Results:
#   REASONING= / WORKING=  updated | dirty | failed | unreachable | skipped | busy (REASONING)
#   REASONING_FROM= REASONING_TO= WORKING_FROM= WORKING_TO=  versions (git describe), for
#                          reading the CHANGELOG entries in between
#   CLAUDE_RESTART=        needed (hooks or MCP changed: reasoning/relaunch-claude.sh) |
#                          not-needed | failed | skipped
#   BRIDGE=                current | restarted | stale | failed | skipped (bridge-restart.sh;
#                          after failed, RESCUE_PORT= names the rescue tunnel still open)
#   PROBE=                 ok | fail | skipped
# Exit code: 0 everything succeeded (CLAUDE_RESTART=needed included); 3 busy; 2 a side has
# uncommitted changes (nothing touched there); 1 anything else failed.
#
# Each side:
# release (default): fetch the tags and fast-forward the branch release to the newest vX.Y.Z
#   tag. The branch is created from the tag if missing; a checkout on main (or a detached
#   HEAD) is switched to it. Until the first tag exists: git pull --ff-only of main.
# main: switch to main and git pull --ff-only (follows the main tip; for testing).
# Exit codes: 0 updated or already current; 2 uncommitted changes (listed, nothing touched);
# 1 git failed, the checkout is on another branch, the local branch release has diverged from
# the tag, or (no tag yet) the checkout is on a detached HEAD.
# The working side has the same logic (run-task.ps1 -Task self-update).
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"
proxy_apply
REPO="$(cd "$HERE/.." && pwd -P)"

channel=release
only=""
force=0
phase=""
reasoning_from=""
while (($#)); do
  case "$1" in
    --channel)
      [[ "${2:-}" =~ ^(release|main)$ ]] || die "--channel takes release or main"
      channel="$2"
      shift 2
      ;;
    --only)
      [[ "${2:-}" =~ ^(reasoning|working)$ ]] || die "--only takes reasoning or working"
      only="$2"
      shift 2
      ;;
    --force) force=1; shift ;;
    # Internal: the steps after the reasoning side's update, run by the updated script.
    --after-reasoning)
      phase=rest
      reasoning_from="${2:-}"
      shift 2
      ;;
    -h|--help) sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

word() { case "$1" in 0) echo updated ;; 2) echo dirty ;; 255) echo unreachable ;; *) echo failed ;; esac; }
rev_of() { git -C "$REPO" describe --tags --always --match 'v[0-9]*' 2>/dev/null || echo unknown; }
# The working side's version (REV= of __version__), unknown when it cannot be asked.
working_rev() {
  local out
  out="$(timeout 60 "$HERE/work-task.sh" __version__ 2>/dev/null)" || true
  sed -n 's/^REV=//p' <<<"$out" | tr -d '\r' | tail -n 1 | grep . || echo unknown
}

if [[ -z "$only" && -z "$phase" ]]; then
  if ((!force)) && ! users="$("$HERE/bridge-users.sh")"; then
    printf '%s\n' "$users"
    err "another session is using the bridge; nothing was updated. Run this again when it is done (--force: update now)."
    printf '%s\n' REASONING=busy WORKING=skipped CLAUDE_RESTART=skipped BRIDGE=skipped PROBE=skipped
    exit 3
  fi
  # The reasoning side first, in its own process: its update replaces these scripts. The
  # rest then runs in the updated script, so a release's new steps apply at once.
  from="$(rev_of)"
  r=0; "$HERE/self-update.sh" --only reasoning --channel "$channel" || r=$?
  if ((r == 0)); then
    exec "$HERE/self-update.sh" --after-reasoning "$from" --channel "$channel"
  fi
  echo "REASONING=$(word "$r")"
  echo "REASONING_FROM=$from"
  echo "REASONING_TO=$(rev_of)"
  echo "WORKING=skipped"
  echo "CLAUDE_RESTART=skipped"
  echo "BRIDGE=skipped"
  echo "PROBE=skipped"
  ((r == 2)) && exit 2
  exit 1
fi

if [[ "$phase" == rest ]]; then
  # Not set up yet (the first install, before setup-ssh-alias.sh): only this side exists.
  if [[ ! -f "$LOCAL_OFFLOAD_ENV" && ! -f "$LOCAL_OFFLOAD_LEGACY_ENV" ]]; then
    echo "REASONING=updated"
    echo "REASONING_FROM=$reasoning_from"
    echo "REASONING_TO=$(rev_of)"
    printf '%s\n' WORKING=skipped CLAUDE_RESTART=skipped BRIDGE=skipped PROBE=skipped
    info "No $LOCAL_OFFLOAD_ENV yet: only this side was updated (set up the bridge first)."
    exit 0
  fi
  working_from="$(working_rev)"
  w=0; "$HERE/self-update.sh" --only working --channel "$channel" || w=$?
  working_to="$([[ $w == 0 ]] && working_rev || echo "$working_from")"
  claude=skipped; bridge=skipped; probe=skipped; rescue=""
  if ((w == 0)); then
    out="$("$HERE/setup-claude.sh" 2>&1)" && claude="$(value_of CLAUDE_RESTART "$out")" || claude=failed
    printf '%s\n' "$out" >&2
    [[ -n "$claude" ]] || claude=failed
    out="$("$HERE/bridge-restart.sh" --if-stale)" || true
    bridge="$(value_of BRIDGE "$out")"
    [[ -n "$bridge" ]] || bridge=failed
    rescue="$(value_of RESCUE_PORT "$out")"
    if [[ "$bridge" =~ ^(current|restarted|stale)$ ]]; then
      probe=ok; "$HERE/probe.sh" >&2 || probe=fail
    fi
  fi
  echo "REASONING=updated"
  echo "REASONING_FROM=$reasoning_from"
  echo "REASONING_TO=$(rev_of)"
  echo "WORKING=$(word "$w")"
  echo "WORKING_FROM=$working_from"
  echo "WORKING_TO=$working_to"
  echo "CLAUDE_RESTART=$claude"
  echo "BRIDGE=$bridge"
  [[ -z "$rescue" ]] || echo "RESCUE_PORT=$rescue"
  echo "PROBE=$probe"
  ((w == 2)) && exit 2
  [[ $w == 0 && $claude =~ ^(needed|not-needed)$ && $bridge =~ ^(current|restarted)$ && $probe == ok ]] && exit 0
  exit 1
fi

if [[ "$only" == working ]]; then
  args=(self-update)
  [[ "$channel" == main ]] && args+=(-Channel main)
  exec "$HERE/work-task.sh" "${args[@]}"
fi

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
        # Check before switching: a diverged release must not become the checked-out branch.
        g merge-base --is-ancestor refs/heads/release "$tag^{commit}" ||
          die "the local branch release has diverged from $tag (commits not in the tag) in $REPO; not updated, still on ${branch:-a detached HEAD}. Inspect it with: git -C $REPO log $tag..release"
        g switch --quiet release || die "git switch release failed in $REPO"
      else
        g switch --quiet --no-track -c release "$tag" || die "git switch -c release $tag failed in $REPO"
      fi
      info "switched from ${branch:-a detached HEAD} to the branch release"
    fi
    g merge --ff-only --quiet "$tag^{commit}" || die "the branch release cannot fast-forward to $tag in $REPO"
    ahead="$(g rev-list --count "$tag^{commit}..HEAD")"
    if ((ahead)); then
      ok "branch release: $(g log --oneline -1)"
      warn "the branch release has $ahead local commit(s) past $tag, so this install is not at release $tag. Inspect them with: git -C $REPO log $tag..release"
    else
      ok "release $tag (branch release): $(g log --oneline -1)"
    fi
    exit 0
  fi
  [[ -n "$branch" ]] ||
    die "$REPO is on a detached HEAD and there is no release tag (vX.Y.Z) yet; not updated. Use --channel main."
  info "no release tag (vX.Y.Z) yet: fast-forwarding the branch $branch instead"
elif [[ "$branch" != main ]]; then
  g switch --quiet main || die "git switch main failed in $REPO"
fi
g pull --ff-only --quiet || die "git pull --ff-only failed in $REPO"
ok "$(g log --oneline -1)"
