#!/usr/bin/env bash
# Pair the reasoning-side project in the current directory with a working-side folder, so
# the bridge syncs it (one Mutagen session per project) and runs its tasks there. The git
# repository stays on this side; the working-side folder is a build mirror without .git.
# Every such folder lives in the working side's mirror root (config mirrorRoot, default
# <workingDevRoot>\local-offload-mirror), named after the project: <mirror root>\<name>.
# See references/projects.md.
#
#   pair.sh --init                project init, run when the skill starts work in a project:
#                                 paired -> start its Mutagen session (resume it, or create
#                                 it when missing) and exit 0 once it watches; not paired ->
#                                 exactly as --status (exit 10 or 11). The bridge itself
#                                 starts no project session.
#   pair.sh --status              exit 0 paired; 10 the user's own checkout of the same name
#                                 holds files under the working side's dev folder (pair.sh
#                                 --copy, the default); 11 there is none, or it is empty
#                                 (pair.sh --clone)
#   pair.sh --clone               pair with <mirror root>\<name>
#   pair.sh --copy                pair with <mirror root>\<name> (or --with '<path>'), filled from
#                                 this side, plus the node_modules and dist folders copied from
#                                 <workingDevRoot>\<name>, which stays as it is (its .git included)
#   --copy-from '<path>'          like --copy, from that working-side checkout
#   --large-ok                    with --copy: copy even when node_modules and dist hold more
#                                 than 1 GiB (without it pair.sh stops first and exits 14)
#   pair.sh --with '<path>'       pair with that folder; it must lie in the mirror root
#   pair.sh --relocate            a paired project whose folder is outside the mirror root:
#                                 move it to <mirror root>\<name> and restart its sync
#   --name <name>                 project name (default: the folder name)
#
# --with and --clone move the working-side folder's old contents, if any, to
# <path>.local-offload-bak-<yyyyMMdd-HHmmss> and fill the empty folder from this side.
# --copy moves nothing: the new folder must be missing or empty.
# Exit codes: 0 paired; 10, 11 see --status; 13 the first sync found conflicts (listed;
# the session stays in two-way-safe mode); 14 --copy would copy more than 1 GiB (nothing
# created; ask the user, then --large-ok); 2 refused (folder outside the mirror root or
# overlapping another project, name taken, this folder paired elsewhere...); 1 error.
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"
load_env
require_env WORK_ALIAS WORK_PWSH WORK_RUN_TASK
WORK="${LOCAL_OFFLOAD_WORK_TASK:-$HERE/work-task.sh}"  # tests point this at a fake

usage() { sed -n '2,37s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
# --copy stops above this size (node_modules and dist together) unless --large-ok.
COPY_LIMIT_BYTES=$((1024 * 1024 * 1024))
MODE="" WITH="" NAME="" COPY=0 COPY_FROM="" LARGE_OK=0
RERUN="pair.sh$(printf ' %q' "$@") --large-ok"  # the hint after exit 14
while (($#)); do
  case "$1" in
    --status) MODE=status; shift ;;
    --init) MODE=init; shift ;;
    --clone) MODE=clone; shift ;;
    --with) (($# >= 2)) || die "--with takes a working-side path."; MODE=with WITH="$2"; shift 2 ;;
    --copy) COPY=1; shift ;;
    --copy-from) (($# >= 2)) || die "--copy-from takes a working-side path."; COPY=1 COPY_FROM="$2"; shift 2 ;;
    --large-ok) LARGE_OK=1; shift ;;
    --relocate) MODE=relocate; shift ;;
    --keep)
      err "--keep is gone: the working-side folder is moved aside to a backup instead (see references/projects.md)"
      exit 2 ;;
    --name) (($# >= 2)) || die "--name takes a name."; NAME="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (see --help)" ;;
  esac
done
if ((COPY)); then
  [[ "$MODE" != status && "$MODE" != init && "$MODE" != clone && "$MODE" != relocate ]] || die "--copy pairs with a new folder: use it without --status, --init, --clone or --relocate."
  MODE=copy
fi
((LARGE_OK == 0 || COPY)) || die "--large-ok goes with --copy or --copy-from."

[[ -n "$MODE" ]] || { usage; exit 2; }

DIR="$(caller_project_dir)"
[[ -d "$DIR" ]] || die "$DIR does not exist."
# Never pair / , $HOME, the reasoning dev root, or a folder that contains one of them.
for guarded in / "$HOME" "$REASONING_DEV_ROOT"; do
  [[ -n "$guarded" ]] || continue
  guarded="$( (cd "${guarded/#\~/$HOME}" 2>/dev/null && pwd -P) || printf '%s' "$guarded")"
  if [[ "${guarded%/}/" == "${DIR%/}/"* ]]; then
    err "Refused: $DIR is (or contains) $guarded, which is not a project folder. Run pair.sh from inside the project's own folder."
    exit 2
  fi
done
NAME="${NAME:-$(basename "$DIR")}"
[[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "The project name '$NAME' has characters the bridge does not accept; pass --name."
R64="$(b64url "$DIR")"
export LOCAL_OFFLOAD_PROJECT_DIR="$DIR"  # work-task.sh: this project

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

# Whether $NAME is already a project's name: 0 taken, 1 free, 2 the project list could not
# be read. project-lookup's NAME_TAKEN covers the folder name; a --name that differs is
# checked against the project list. Names compare case-insensitively, as on the working side.
name_taken() {
  if [[ "$NAME" == "$(basename "$DIR")" ]]; then
    [[ "${KV[NAME_TAKEN]:-}" == 1 ]]
    return
  fi
  local out
  out="$("$WORK" projects 2>/dev/null | tr -d '\r')" || return 2
  awk -F'\t' -v name="$NAME" 'tolower($1) == tolower("PROJECT=" name) { found = 1 } END { exit !found }' <<<"$out"
}

lookup() {
  local args=(project-lookup -ReasoningPathB64 "$R64")
  [[ -n "${1:-}" ]] && args+=(-WorkingPathB64 "$(b64url "$1")")
  work_kv "${args[@]}" || die "project-lookup failed on the working side."
}

# What the candidate folder holds, for --status.
describe_candidate() {
  local where="${KV[CANDIDATE]:-}" head="${KV[HEAD]:-}"
  if [[ "${KV[EXISTS]:-}" != 1 ]]; then info "working side: $where  (does not exist)"
  elif [[ "${KV[EMPTY]:-}" == 1 ]]; then info "working side: $where  (empty folder)"
  elif [[ "${KV[IS_GIT]:-}" == 1 ]]; then
    info "working side: $where  (a git repository: ${KV[BRANCH]:-detached} @ ${head:0:12}$([[ "${KV[DIRTY]:-}" == 1 ]] && echo ', uncommitted changes'))"
  else
    info "working side: $where  (holds files, not a git repository)"
  fi
}

# Bytes as "512 MB" / "1.3 GB" (powers of 1024).
human_size() {
  awk -v b="${1:-0}" 'BEGIN { if (b >= 1073741824) printf "%.1f GB", b / 1073741824; else printf "%d MB", b / 1048576 }'
}

# Create the project's Mutagen session: the first sync in two-way-safe mode (a file that
# differs on both sides is reported instead of being overwritten by the working side's copy),
# then the mode every project runs in. Exits 13 on conflicts, 1 on failure.
start_sync() {
  local out code
  info "creating the Mutagen session (two-way-safe for the first sync) ..."
  set +e; out="$("$WORK" --project "$NAME" sync-create -SyncMode two-way-safe 2>&1 | tr -d '\r')"; code=$?; set -e
  if ((code == 2)); then
    report_conflicts "$out"
  elif ((code != 0)); then
    printf '%s\n' "$out" | tail -20
    die "the Mutagen session did not reach 'watching'. Retry: work-task.sh --project $NAME sync-create -SyncMode two-way-safe"
  fi
  set +e; out="$("$WORK" --project "$NAME" sync-create 2>&1 | tr -d '\r')"; code=$?; set -e
  ((code == 0)) || { printf '%s\n' "$out" | tail -20; die "could not switch the session to two-way-resolved. Retry: work-task.sh --project $NAME sync-create"; }
  ok "Mutagen session watching (two-way-resolved: the working side wins later conflicts)"
}

# Print the conflicts in a sync-* output and exit 13.
report_conflicts() {
  printf '%s\n' "$1" | sed -n '/Conflicts:/,$p'
  err "the sync found files that differ on both sides (listed above). Nothing was overwritten."
  err "(alpha) is the working side's copy, (beta) this side's. Ask the user which to keep, delete"
  err "the other (Mutagen then copies the kept one over), then: work-task.sh --project $NAME sync-create"
  exit 13
}

# Project init of a paired project: resume its session (stop-bridge pauses every session),
# or create it when there is none. Starting the bridge starts no project session.
init_sync() {
  local out code
  NAME="$1"
  set +e; out="$("$WORK" --project "$NAME" sync-resume 2>&1 | tr -d '\r')"; code=$?; set -e
  if ((code == 0)); then
    ok "Mutagen session watching"
    return 0
  fi
  ((code != 2)) || report_conflicts "$out"
  if grep -qx 'SESSION=missing' <<<"$out"; then
    info "project $NAME has no Mutagen session yet"
    start_sync
    return 0
  fi
  printf '%s\n' "$out" | tail -20
  die "could not start the Mutagen session of project $NAME. Check: work-task.sh --project $NAME sync-status"
}

# ---------------------------------------------------------------- pairing
pair_with() {
  local target="$1" source="${2:-}" w64 code out deps_copied=0
  w64="$(b64url "$target")"

  # 1. An empty folder on the working side; old contents move to a backup folder. With a
  # source (--copy), the folder must be new or empty, and the source's node_modules and dist
  # are copied into it.
  local prepare=(project-prepare -WorkingPathB64 "$w64" -ReasoningPathB64 "$R64")
  if [[ -n "$source" ]]; then
    prepare+=(-CopyFromB64 "$(b64url "$source")")
    ((LARGE_OK)) || prepare+=(-CopyLimitBytes "$COPY_LIMIT_BYTES")
  fi
  code=0
  work_kv "${prepare[@]}" || code=$?
  if ((code == 3)) && [[ -n "${KV[COPY_TOO_LARGE]:-}" ]]; then
    warn "the copy from $source would be $(human_size "${KV[COPY_BYTES]:-0}") (${KV[COPY_TOO_LARGE]//;/, }), over $(human_size "$COPY_LIMIT_BYTES")."
    info "nothing was created. Ask the user, then one of:"
    info "  $RERUN: copy it anyway"
    info "  pair.sh --clone: pair without the copy, then install the dependencies there"
    exit 14
  elif ((code == 2)) || [[ -n "${KV[REFUSED]:-}" ]]; then
    err "refused: ${KV[REFUSED]:-project-prepare exit $code}"
    exit 2
  elif ((code != 0)); then
    [[ -n "${KV[MOVED_TO]:-}" ]] && warn "the folder's old contents are in ${KV[MOVED_TO]:-}"
    [[ -n "${KV[ERROR]:-}" ]] || die "could not prepare $target: project-prepare exit $code. The working side may lack this task (an older version): run $WORK self-update, then reasoning/probe.sh."
    die "could not prepare $target: ${KV[ERROR]:-}"
  fi
  target="${KV[PREPARED]:-$target}"
  if [[ -n "${KV[MOVED_TO]:-}" ]]; then
    ok "moved the folder's old contents to ${KV[MOVED_TO]:-} (nothing deleted)"
  fi
  if [[ -n "$source" ]]; then
    ok "prepared $target; $source is unchanged"
    if [[ -n "${KV[COPIED]:-}" ]]; then
      ok "copied from $source: ${KV[COPIED]//;/, } ($(human_size "${KV[COPY_BYTES]:-0}"))"
      [[ "${KV[COPIED]}" == *node_modules* ]] && deps_copied=1
    else
      info "$source has no node_modules or dist folder to copy"
    fi
    if [[ -n "${KV[COPY_WARNING]:-}" ]]; then
      warn "copied only in part: ${KV[COPY_WARNING]//;/, }"
      deps_copied=0
    fi
    ok "the first sync fills the rest from this side"
  else
    ok "prepared $target (empty; the first sync fills it from this side)"
  fi

  # 2. Register.
  work_kv project-add -Project "$NAME" -WorkingPathB64 "$w64" -ReasoningPathB64 "$R64" \
    || die "could not register the project on the working side."
  ok "registered project $NAME: $DIR <-> $target"
  refresh_paired_cache

  # 3. The first sync.
  start_sync

  # 4. Dependencies.
  if ((deps_copied)); then
    info "node_modules came with the copy. If a build cannot find a package (links from pnpm or"
    info "workspaces still point into $source), run: $WORK --project $NAME --cmd 'npm install'"
  elif [[ -f "$DIR/package.json" ]]; then
    info "next: dependencies on the working side (node_modules is not synced):"
    info "  $WORK --project $NAME --cmd 'npm install'"
  fi
  exit 0
}

# Whether Windows path $1 lies inside folder $2 (not $2 itself), case-insensitively.
inside_folder() {
  local path="${1%\\}" root="${2%\\}"
  [[ -n "$path" && -n "$root" && "${path,,}" == "${root,,}\\"?* ]]
}

# Move a paired project's folder into the mirror root, then start its sync there.
relocate() {
  local name="$1" code=0
  work_kv --project "$name" project-relocate || code=$?
  if [[ "${KV[RELOCATED]:-}" == already ]]; then
    ok "project $name is already in the mirror root: ${KV[RELOCATED_TO]:-}"
    exit 0
  elif ((code == 2)) || [[ -n "${KV[REFUSED]:-}" ]]; then
    err "refused: ${KV[REFUSED]:-project-relocate exit $code}"
    exit 2
  elif ((code != 0)); then
    [[ -n "${KV[ERROR]:-}" ]] || die "project-relocate failed (exit $code). The working side may lack this task (an older version): run $WORK self-update, then reasoning/probe.sh."
    die "${KV[ERROR]:-}"
  fi
  ok "moved ${KV[RELOCATED_FROM]:-} to ${KV[RELOCATED_TO]:-} (nothing deleted)"
  refresh_paired_cache
  NAME="$name"
  start_sync
  exit 0
}

# ---------------------------------------------------------------- main
lookup ""
if [[ -n "${KV[PAIRED]:-}" ]]; then
  refresh_paired_cache
  ok "paired: project ${KV[PAIRED]:-}  ${KV[PAIRED_REASONING]:-} <-> ${KV[PAIRED_WORKING]:-}"
  if [[ "${KV[PAIRED_HAS_GIT]:-}" == 1 ]]; then
    warn "the working-side folder still has its own .git: $WORK --project ${KV[PAIRED]:-} project-detach-git"
  fi
  [[ "$MODE" == relocate ]] && relocate "${KV[PAIRED]:-}"
  if [[ "${KV[PAIRED_OUTSIDE]:-}" == 1 ]]; then
    warn "the working-side folder is outside the mirror root ${KV[MIRROR_ROOT]:-}: pair.sh --relocate"
  fi
  if [[ "$MODE" == init ]]; then
    init_sync "${KV[PAIRED]:-}"
  elif [[ "$MODE" != status ]]; then
    info "nothing to do"
  fi
  exit 0
fi
[[ "$MODE" != relocate ]] || die "$DIR is not paired: nothing to relocate (pair.sh --status)."

# The mirror root: an older working side does not report it.
[[ -n "${KV[MIRROR_ROOT]+set}" ]] || die "the working side does not report a mirror root (an older version): run $WORK self-update, then reasoning/probe.sh."
MIRROR_ROOT="${KV[MIRROR_ROOT]:-}" MIRROR="${KV[MIRROR]:-}"
NATIVE="${KV[CANDIDATE]:-}"  # the user's own checkout: <workingDevRoot>\<name>

if [[ "$MODE" == status || "$MODE" == init ]]; then
  refresh_paired_cache
  info "reasoning side: $DIR"
  if [[ -z "$MIRROR_ROOT" ]]; then
    warn "not paired, and the working side has no mirror root (mirrorRoot or workingDevRoot in config.local.json)."
    exit 11
  fi
  [[ -n "$NATIVE" ]] && describe_candidate
  taken=0; name_taken || taken=$?
  ((taken == 0)) && warn "the name $NAME is taken by another project: pass --name"
  ((taken == 2)) && warn "could not list the paired projects to check the name $NAME"
  if [[ -n "$NATIVE" && "${KV[EXISTS]:-}" == 1 && "${KV[EMPTY]:-}" != 1 ]]; then
    warn "not paired; a working-side folder of the same name holds files."
    info "  pair.sh --copy (the default): pair with $MIRROR, with node_modules"
    info "    and dist copied from $NATIVE, which stays as it is (its .git too); stops first"
    info "    (exit 14) when those hold more than $(human_size "$COPY_LIMIT_BYTES")"
    info "  pair.sh --clone: pair with $MIRROR, without the copy"
    info "  pair.sh --with '<path>': another folder in $MIRROR_ROOT; or leave the project unpaired"
    exit 10
  fi
  warn "not paired; pair.sh --clone creates and fills $MIRROR"
  exit 11
fi

[[ -n "$MIRROR_ROOT" ]] || die "the working side has no mirror root: set mirrorRoot (or workingDevRoot) in its config.local.json."
SOURCE=""
case "$MODE" in
  clone) TARGET="$MIRROR" ;;
  with) TARGET="$WITH" ;;
  copy)
    SOURCE="${COPY_FROM:-$NATIVE}"
    [[ -n "$SOURCE" ]] || die "no working-side dev folder configured: pass --copy-from '<working-side path>'."
    if [[ -z "$COPY_FROM" && ( "${KV[EXISTS]:-}" != 1 || "${KV[EMPTY]:-}" == 1 ) ]]; then
      die "$SOURCE is missing or empty: nothing to copy. Use pair.sh --clone."
    fi
    SOURCE="${SOURCE%\\}"
    TARGET="${WITH:-$MIRROR}" ;;
esac
if ! inside_folder "$TARGET" "$MIRROR_ROOT"; then
  err "refused: $TARGET is not in the mirror root $MIRROR_ROOT. Paired folders live there, apart from your own checkouts."
  exit 2
fi
lookup "$TARGET"

[[ -z "${KV[USED_BY]:-}" ]] || { err "$TARGET is already paired with project ${KV[USED_BY]:-}."; exit 2; }
taken=0; name_taken || taken=$?
((taken != 0)) || { err "the name $NAME is taken by another project: pass --name <name>."; exit 2; }
((taken != 2)) || die "could not list the paired projects on the working side to check the name $NAME."
pair_with "$TARGET" "$SOURCE"
