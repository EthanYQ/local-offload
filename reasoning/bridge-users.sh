#!/usr/bin/env bash
# Is another session using the bridge? Updating both sides restarts the bridge, which breaks
# whatever runs through it; self-update.sh and tools/release.sh ask this first.
#
#   reasoning/bridge-users.sh
#
# A session uses the bridge while one of its work-task.sh calls runs, and for
# LOCAL_OFFLOAD_USE_MINUTES (default 10) after its last call or browser action. The caller's
# own session (CLAUDE_CODE_SESSION_ID) does not count. work-task.sh and the guard-chrome hook
# record the use (mark_bridge_use in common.sh). Terminals and Mutagen have ssh connections of
# their own, which a bridge restart leaves alone.
# Output: one line "USER=<session> <running | N s ago>" each, then IN_USE=<count>.
# Exit: 0 nobody else; 3 in use; 1 an error.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
[[ "${1:-}" != -h && "${1:-}" != --help ]] || { sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit 0; }

dir="$(bridge_use_dir)"
own="$(bridge_session_id "${CLAUDE_CODE_SESSION_ID:-}")"
window=$((${LOCAL_OFFLOAD_USE_MINUTES:-10} * 60))
declare -A state=()
shopt -s nullglob
for file in "$dir"/*.last; do
  id="$(basename "$file" .last)"
  mtime="$(stat -c %Y "$file" 2>/dev/null)" || continue
  age=$((EPOCHSECONDS - mtime))
  if ((age < window)); then
    state[$id]="$age s ago"
  elif ((age > 86400)); then
    rm -f "$file"
  fi
done
for file in "$dir"/*.run.*; do
  pid="${file##*.}"
  id="$(basename "$file" ".run.$pid")"
  # A lock nobody holds: the call was killed, or began this moment and takes the lock next.
  mtime="$(stat -c %Y "$file" 2>/dev/null)" || continue
  if flock -n "$file" true 2>/dev/null && ((EPOCHSECONDS - mtime >= 5)); then rm -f "$file"; else state[$id]=running; fi
done
count=0
for id in "${!state[@]}"; do
  [[ "$id" != "$own" ]] || continue
  echo "USER=$id ${state[$id]}"
  count=$((count + 1))
done
echo "IN_USE=$count"
((count == 0)) || exit 3
