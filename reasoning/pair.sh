#!/usr/bin/env bash
# Pair the reasoning-side project in the current directory with a working-side folder, so
# the bridge syncs it (one Mutagen session per project) and runs its tasks there.
# See references/projects.md.
#
#   pair.sh --status              exit 0 paired; 10 a folder of the same name exists under the
#                                 working side's dev folder (ask the user what to do);
#                                 11 there is none (pair.sh --clone makes one)
#   pair.sh --clone               clone into <workingDevRoot>\<name>, then pair
#   pair.sh --with '<path>'       pair with that working-side folder (cloned into if missing)
#   pair.sh --with '<path>' --keep reasoning|working
#                                 when the two folders' files differ: whose to keep. The other
#                                 side's uncommitted work is stashed and a branch tip that would
#                                 be lost keeps a local-offload-backup/* branch.
#   --name <name>                 project name (default: the folder name)
#
# Exit codes: 0 paired; 10, 11 see --status; 12 the files differ, rerun with --keep;
# 13 the first sync found conflicts (listed; the session stays in two-way-safe mode);
# 2 refused (different repositories, folder used by another project, name taken...); 1 error.
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"
load_env
require_env WORK_ALIAS WORK_PWSH WORK_RUN_TASK
WORK="$HERE/work-task.sh"

MODE="" WITH="" KEEP="" NAME=""
while (($#)); do
  case "$1" in
    --status) MODE=status; shift ;;
    --clone) MODE=clone; shift ;;
    --with) (($# >= 2)) || die "--with takes a working-side path."; MODE=with WITH="$2"; shift 2 ;;
    --keep) (($# >= 2)) || die "--keep takes reasoning or working."; KEEP="$2"; shift 2 ;;
    --name) (($# >= 2)) || die "--name takes a name."; NAME="$2"; shift 2 ;;
    -h|--help) sed -n '2,21s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1 (see --help)" ;;
  esac
done
[[ -n "$MODE" ]] || { sed -n '2,21s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2; }
[[ -z "$KEEP" || "$KEEP" == reasoning || "$KEEP" == working ]] || die "--keep takes reasoning or working."

DIR="$(caller_project_dir)"
[[ -d "$DIR" ]] || die "$DIR does not exist."
NAME="${NAME:-$(basename "$DIR")}"
[[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "The project name '$NAME' has characters the bridge does not accept; pass --name."
R64="$(b64url "$DIR")"
export LOCAL_OFFLOAD_PROJECT_DIR="$DIR"  # work-task.sh and git-align.sh: this project
g() { git -C "$DIR" "$@"; }

# ---------------------------------------------------------------- talking to the working side
# Run a working-side task; its KEY=value lines land in KV, other lines are printed.
declare -A KV
work_kv() {
  local out code line
  set +e; out="$("$WORK" "$@" 2>&1)"; code=$?; set -e
  KV=()
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]]; then KV["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    elif [[ -n "$line" ]]; then printf '  %s\n' "$line"; fi
  done <<<"$out"
  return "$code"
}

# Rewrite the paired-projects cache (common.sh) from `work-task.sh projects`: one line
# "<reasoning path><TAB><name>" per project. The SessionStart hook reads it. Best effort:
# a failed call leaves the old cache.
refresh_paired_cache() {
  local out cache tmp
  out="$("$WORK" projects 2>/dev/null | tr -d '\r')" || return 0
  cache="$(paired_cache_file)"
  mkdir -p "$(dirname "$cache")" 2>/dev/null || return 0
  tmp="$(mktemp "$cache.XXXXXX" 2>/dev/null)" || return 0
  if sed -n 's/^PROJECT=\([^\t]*\)\t\([^\t]*\)\t.*$/\2\t\1/p' <<<"$out" >"$tmp"; then
    mv -f "$tmp" "$cache" || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
}

kv12() { local v="${KV[$1]:-}"; printf '%s' "${v:0:12}"; }

lookup() {
  local args=(project-lookup -ReasoningPathB64 "$R64")
  [[ -n "${1:-}" ]] && args+=(-WorkingPathB64 "$(b64url "$1")")
  work_kv "${args[@]}" || die "project-lookup failed on the working side."
}

# ---------------------------------------------------------------- the reasoning side's repository
IS_GIT=0 R_HEAD="" R_BRANCH="" R_ORIGIN="" R_DIRTY=0
if [[ "$(g rev-parse --show-toplevel 2>/dev/null)" == "$DIR" ]]; then
  IS_GIT=1
  R_HEAD="$(g rev-parse -q --verify HEAD || true)"
  R_BRANCH="$(g symbolic-ref -q --short HEAD || true)"
  R_ORIGIN="$(g remote get-url origin 2>/dev/null || true)"
  [[ -n "$(g status --porcelain)" ]] && R_DIRTY=1
fi

# host/path, lower case, for comparing remote URLs written in different forms.
norm_url() {
  local u="${1%/}"; u="${u%.git}"; u="${u#*://}"; u="${u#*@}"; u="${u/://}"
  printf '%s' "${u,,}"
}

# same / different / unknown: are the reasoning repository and the working-side one the same project?
relation() {
  local w_origin="$1" w_head="$2"
  if [[ -n "$R_ORIGIN" && -n "$w_origin" ]]; then
    [[ "$(norm_url "$R_ORIGIN")" == "$(norm_url "$w_origin")" ]] && { echo same; return; }
    echo different; return
  fi
  if [[ -n "$w_head" ]] && g cat-file -e "$w_head^{commit}" 2>/dev/null; then echo same; return; fi
  echo unknown
}

describe_reasoning() {
  if ((IS_GIT)); then
    info "reasoning side: $DIR  (${R_BRANCH:-detached} @ ${R_HEAD:0:12}$( ((R_DIRTY)) && echo ', uncommitted changes')${R_ORIGIN:+, origin $R_ORIGIN})"
  else
    info "reasoning side: $DIR  (not a git repository)"
  fi
}

describe_candidate() {
  local where="${KV[CANDIDATE]:-}"
  if [[ "${KV[EXISTS]:-}" != 1 ]]; then info "working side:   $where  (does not exist)"; return; fi
  if [[ "${KV[EMPTY]:-}" == 1 ]]; then info "working side:   $where  (empty folder)"; return; fi
  if [[ "${KV[IS_GIT]:-}" != 1 ]]; then info "working side:   $where  (exists, not a git repository)"; return; fi
  info "working side:   $where  (${KV[BRANCH]:-detached} @ $(kv12 HEAD)$([[ "${KV[DIRTY]:-}" == 1 ]] && echo ', uncommitted changes')${KV[ORIGIN]:+, origin ${KV[ORIGIN]:-}})"
  case "$(relation "${KV[ORIGIN]:-}" "${KV[HEAD]:-}")" in
    same) info "same repository as the reasoning side" ;;
    different) warn "a different repository (origin ${KV[ORIGIN]:-})" ;;
    *) info "not known whether it is the same repository (no common origin; its HEAD is not here)" ;;
  esac
}

# ---------------------------------------------------------------- snapshots
# commit-tree and stash need a committer; a repository without user.email gets a neutral one.
fallback_identity() {
  g config --get user.email >/dev/null 2>&1 && return 0
  export GIT_AUTHOR_NAME=local-offload GIT_AUTHOR_EMAIL=local-offload@localhost
  export GIT_COMMITTER_NAME=local-offload GIT_COMMITTER_EMAIL=local-offload@localhost
}

# The working tree (tracked plus untracked, not ignored files, byte for byte) as a commit
# whose parent is HEAD, made with a temporary index: the real index and the files stay as they are.
snapshot_reasoning() {
  local index tree
  index="$(g rev-parse --absolute-git-dir)/local-offload-snapshot.index"
  rm -f "$index"
  GIT_INDEX_FILE="$index" g read-tree HEAD
  GIT_INDEX_FILE="$index" g -c core.autocrlf=false -c core.safecrlf=false add -A
  tree="$(GIT_INDEX_FILE="$index" g write-tree)"
  rm -f "$index"
  fallback_identity
  R_TREE="$tree"
  R_SNAP="$(g commit-tree "$tree" -p HEAD -m 'local-offload: working-tree snapshot')"
  g update-ref refs/local-offload/reasoning/snapshot "$R_SNAP"
}

# Make this repository match the working side's snapshot (pushed here as
# refs/local-offload/working/snapshot): stash, backup branch, move HEAD, write the files.
apply_working_snapshot() {
  local sha="$1" branch="$2" target keep="" backup="" stamp msg='local-offload: pair with the working side'
  [[ "$(g rev-parse -q --verify refs/local-offload/working/snapshot)" == "$sha" ]] \
    || die "the working side's snapshot did not arrive."
  target="$(g rev-parse -q --verify "$sha^1")" || die "snapshot $sha has no parent commit."
  fallback_identity
  stamp="$(date +%Y%m%d-%H%M%S)"
  if [[ -n "$(g status --porcelain)" ]]; then
    g stash push -q -u -m 'local-offload: before pairing'
    ok "reasoning side: uncommitted work stashed (git stash list: 'local-offload: before pairing')"
  fi
  if [[ -n "$branch" ]]; then keep="$(g rev-parse -q --verify "refs/heads/$branch" || true)"
  elif ! g symbolic-ref -q HEAD >/dev/null; then keep="$(g rev-parse -q --verify HEAD || true)"; fi
  if [[ -n "$keep" && "$keep" != "$target" ]] && ! g merge-base --is-ancestor "$keep" "$target"; then
    backup="local-offload-backup/${branch:-detached}-$stamp"
    g branch "$backup" "$keep"
    ok "reasoning side: the old ${branch:-HEAD} is kept as branch $backup"
  fi
  if [[ -n "$branch" ]]; then
    g update-ref -m "$msg" "refs/heads/$branch" "$target"
    g symbolic-ref -m "$msg" HEAD "refs/heads/$branch"
  else
    g update-ref -m "$msg" --no-deref HEAD "$target"
  fi
  g -c core.autocrlf=false read-tree -u --reset "$sha"
  g reset -q
}

# Files reported modified only because of their line endings: re-adding records their size
# and time; the blob is unchanged (same as git-align.sh --eol).
eol_reasoning() {
  local f
  g config core.autocrlf input
  g update-index -q --refresh >/dev/null 2>&1 || true
  while IFS= read -r -d '' f; do
    [[ -f "$DIR/$f" && "$(g hash-object -- "$f" 2>/dev/null)" == "$(g rev-parse -q --verify ":$f" 2>/dev/null)" ]] && g add -- "$f" 2>/dev/null || true
  done < <(g diff-files --name-only -z)
}

# ---------------------------------------------------------------- the last steps of every pairing
finish() {
  local working="$1" code
  work_kv project-add -Project "$NAME" -WorkingPathB64 "$(b64url "$working")" -ReasoningPathB64 "$R64" \
    || die "could not register the project on the working side."
  ok "registered project $NAME: $DIR <-> $working"
  refresh_paired_cache
  if ((IS_GIT)); then
    "$WORK" --project "$NAME" git-eol -NoFlush >/dev/null || warn "git-eol failed on the working side"
  fi
  # First sync in two-way-safe mode: a file that differs on both sides (an ignored one such as
  # .env, say) is reported instead of being overwritten by the working side's copy.
  info "creating the Mutagen session (two-way-safe for the first sync) ..."
  set +e; out="$("$WORK" --project "$NAME" sync-create -SyncMode two-way-safe 2>&1 | tr -d '\r')"; code=$?; set -e
  if ((code == 2)); then
    printf '%s\n' "$out" | sed -n '/Conflicts:/,$p'
    err "the first sync found files that differ on both sides (listed above). Nothing was overwritten."
    err "(alpha) is the working side's copy, (beta) this side's. Ask the user which to keep, delete"
    err "the other (Mutagen then copies the kept one over), then: work-task.sh --project $NAME sync-create"
    exit 13
  elif ((code != 0)); then
    printf '%s\n' "$out" | tail -20
    die "the Mutagen session did not reach 'watching'."
  fi
  set +e; out="$("$WORK" --project "$NAME" sync-create 2>&1 | tr -d '\r')"; code=$?; set -e
  ((code == 0)) || { printf '%s\n' "$out" | tail -20; die "could not switch the session to two-way-resolved."; }
  ok "Mutagen session watching (two-way-resolved: the working side wins later conflicts)"
  if ((IS_GIT)); then
    "$HERE/git-align.sh" --check >/dev/null 2>&1 && ok "git: both repositories on the same commit" \
      || warn "git: the two repositories are on different commits; run reasoning/git-align.sh"
  fi
  if [[ -f "$DIR/package.json" ]]; then
    info "next: dependencies on the working side (node_modules is not synced):"
    info "  $WORK --project $NAME --cmd 'npm install'"
  fi
  exit 0
}

# Clone (or create) the working-side folder, make it match this side, pair.
clone_into() {
  local target="$1"
  if ((IS_GIT)); then
    [[ -n "$R_HEAD" ]] || die "$DIR has no commits yet: commit once, then pair."
    local args=(project-clone -WorkingPathB64 "$(b64url "$target")" -ReasoningPathB64 "$R64")
    [[ -n "$R_ORIGIN" ]] && args+=(-CloneUrlB64 "$(b64url "$R_ORIGIN")")
    info "cloning on the working side ..."
    work_kv "${args[@]}" || die "clone failed on the working side."
    ok "cloned from ${KV[CLONED_FROM]:-}"
    eol_reasoning
    snapshot_reasoning
    local apply=(project-apply -WorkingPathB64 "$(b64url "$target")" -ReasoningPathB64 "$R64" -Sha "$R_SNAP")
    [[ -n "$R_BRANCH" ]] && apply+=(-Branch "$R_BRANCH")
    work_kv "${apply[@]}" || die "could not bring the clone to this side's state."
    ok "working side now matches this side: ${R_BRANCH:-detached} @ ${R_HEAD:0:12}, uncommitted changes included"
  else
    local quoted="${target//\'/\'\'}"
    "$WORK" --cmd "New-Item -ItemType Directory -Force -LiteralPath '$quoted' | Out-Null" -NoFlush >/dev/null \
      || die "could not create $target on the working side."
    ok "created $target (not a git repository: Mutagen copies the files)"
  fi
  finish "$target"
}

# ---------------------------------------------------------------- main
lookup "$WITH"
if [[ -n "${KV[PAIRED]:-}" ]]; then
  refresh_paired_cache
  ok "paired: project ${KV[PAIRED]:-}  ${KV[PAIRED_REASONING]:-} <-> ${KV[PAIRED_WORKING]:-}"
  [[ "$MODE" == status ]] || info "nothing to do"
  exit 0
fi
TARGET="${KV[CANDIDATE]:-}"

if [[ "$MODE" == status ]]; then
  refresh_paired_cache
  describe_reasoning
  if [[ -z "$TARGET" ]]; then
    warn "not paired, and the working side has no dev folder configured (workingDevRoot)."
    info "pair with an explicit folder: pair.sh --with '<working-side path>'"
    exit 11
  fi
  describe_candidate
  [[ -n "${KV[USED_BY]:-}" ]] && warn "that folder is already paired with project ${KV[USED_BY]:-}"
  [[ "${KV[NAME_TAKEN]:-}" == 1 ]] && warn "the name $NAME is taken by another project: pass --name"
  if [[ "${KV[EXISTS]:-}" == 1 && "${KV[EMPTY]:-}" != 1 ]]; then
    warn "not paired; a working-side folder of the same name exists. Ask the user: pair with it"
    info "  (pair.sh --with '$TARGET'), clone into another folder (pair.sh --with '<path>'), or leave it."
    exit 10
  fi
  warn "not paired; no working-side folder of that name. pair.sh --clone clones into $TARGET"
  exit 11
fi

[[ -n "$TARGET" ]] || die "no working-side dev folder configured: pass --with '<working-side path>'."
[[ -z "${KV[USED_BY]:-}" ]] || { err "$TARGET is already paired with project ${KV[USED_BY]:-}."; exit 2; }
[[ "${KV[NAME_TAKEN]:-}" != 1 ]] || { err "the name $NAME is taken by another project: pass --name <name>."; exit 2; }
describe_reasoning

if [[ "${KV[EXISTS]:-}" != 1 || "${KV[EMPTY]:-}" == 1 ]]; then
  clone_into "$TARGET"
fi
if [[ "$MODE" == clone ]]; then
  err "$TARGET already exists. Pair with it: pair.sh --with '$TARGET', or pick another folder."
  exit 2
fi

# --with an existing, non-empty folder.
describe_candidate
if ((IS_GIT)) && [[ "${KV[IS_GIT]:-}" != 1 ]]; then
  err "$TARGET is not a git repository but this project is. Move that folder away, or pick another one."
  exit 2
fi
if ((!IS_GIT)) && [[ "${KV[IS_GIT]:-}" == 1 ]]; then
  err "$TARGET is a git repository but this project is not. Pick another folder."
  exit 2
fi
if ((!IS_GIT)); then
  finish "$TARGET"  # Two folders without git: the two-way-safe first sync reports any difference.
fi
[[ -n "$R_HEAD" ]] || die "$DIR has no commits yet: commit once, then pair."
if [[ "$(relation "${KV[ORIGIN]:-}" "${KV[HEAD]:-}")" == different ]]; then
  err "$TARGET is a different repository (origin ${KV[ORIGIN]:-}, here $R_ORIGIN). Pick another folder."
  exit 2
fi

W_BRANCH="${KV[BRANCH]:-}"
eol_reasoning
snapshot_reasoning
work_kv project-snapshot -WorkingPathB64 "$(b64url "$TARGET")" -ReasoningPathB64 "$R64" -Push \
  || die "could not snapshot the working-side folder."
W_TREE="${KV[TREE]:-}" W_SNAP="${KV[SNAPSHOT]:-}" W_HEAD="${KV[HEAD]:-}"
[[ -n "$W_SNAP" ]] && g cat-file -e "$W_SNAP^{commit}" 2>/dev/null || die "the working side's snapshot did not arrive."
if ! g merge-base "$W_SNAP" "$R_HEAD" >/dev/null 2>&1; then
  err "$TARGET shares no history with this repository: a different project. Pick another folder."
  exit 2
fi

if [[ "$W_TREE" == "$R_TREE" ]]; then
  ok "the two folders hold the same files"
  finish "$TARGET"
fi

if [[ -z "$KEEP" ]]; then
  warn "the files differ between the two folders (working side -> reasoning side):"
  g diff --stat "$W_SNAP" "$R_SNAP" | tail -25
  [[ "$W_HEAD" == "$R_HEAD" ]] || info "commits: working ${W_BRANCH:-detached} @ ${W_HEAD:0:12}, reasoning ${R_BRANCH:-detached} @ ${R_HEAD:0:12}"
  warn "Ask the user whose files to keep, then: pair.sh --with '$TARGET' --keep reasoning|working"
  info "the other side's uncommitted work is stashed first; nothing is deleted."
  exit 12
fi

if [[ "$KEEP" == reasoning ]]; then
  apply=(project-apply -WorkingPathB64 "$(b64url "$TARGET")" -ReasoningPathB64 "$R64" -Sha "$R_SNAP")
  [[ -n "$R_BRANCH" ]] && apply+=(-Branch "$R_BRANCH")
  work_kv "${apply[@]}" || die "could not bring the working side to this side's state."
  [[ "${KV[STASHED]:-}" == 1 ]] && ok "working side: uncommitted work stashed (git stash list: 'local-offload: before pairing')"
  [[ -n "${KV[BACKUP]:-}" ]] && ok "working side: the old branch tip is kept as branch ${KV[BACKUP]:-}"
  ok "working side now matches this side"
else
  apply_working_snapshot "$W_SNAP" "$W_BRANCH"
  R_HEAD="$W_HEAD" R_BRANCH="$W_BRANCH"
  ok "this side now matches the working side"
fi
finish "$TARGET"
