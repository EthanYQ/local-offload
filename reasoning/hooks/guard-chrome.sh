#!/usr/bin/env bash
# Claude Code PreToolUse hook (matcher: ^mcp__chrome-devtools__.*$) for the reasoning side.
#
# 1. Denies select_page with bringToFront: true (the debug Chrome must never take the
#    user's focus on the working side).
# 2. Before the first browser call of a session, runs chrome-ready.sh --timeout 40 (output
#    to stderr; at most 50 s, inside the 60 s hook timeout). It first writes
#    ${XDG_RUNTIME_DIR:-/tmp}/local-offload/chrome-failed-<session_id>, so a failure, or a
#    hook killed mid-run, leaves it; on success it removes that file and writes the marker
#    ${XDG_RUNTIME_DIR:-/tmp}/local-offload/chrome-ready-<session_id>. While the failed
#    marker is under 60 s old, calls skip the check; after that the next call retries.
#    Readiness never denies a call.
# 3. new_page / navigate_page to http(s)://127.0.0.1:<port> or localhost:<port> starts the
#    service on that port on demand: work-task.sh svc-start -Port <port>, run in the hook's
#    cwd (so the caller's project comes first), output to stderr. At most once per session
#    and port every 15 s (marker svc-<session_id>-<port>); skipped when less than 15 s of the
#    60 s hook timeout are left after step 2. Never denies a call.
# It also records that this session uses the bridge (bridge-users.sh).
# Reads the hook JSON on stdin. Always exits 0; any internal error allows.
# LOCAL_OFFLOAD_CHROME_READY and LOCAL_OFFLOAD_WORK_TASK override the chrome-ready.sh and
# work-task.sh paths (tests).

main() {
  local fields tool front sid url cwd ready dir marker failed mtime
  command -v jq >/dev/null || return 0
  # Unit separator, not tab: IFS whitespace would merge empty fields.
  fields=$(jq -r '[.tool_name // "", (.tool_input.bringToFront == true | tostring), .session_id // "", (.tool_input.url // "" | tostring), .cwd // ""] | map(gsub("[\u001f\n]"; " ")) | join("\u001f")' 2>/dev/null) || return 0
  [[ -n $fields ]] || return 0
  IFS=$'\x1f' read -r tool front sid url cwd <<<"$fields"

  if [[ $tool == *__select_page && $front == true ]]; then
    jq -cn --arg r "local-offload: never bring the debug Chrome to the front (it takes the user's focus); call select_page without bringToFront." \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    return 0
  fi

  sid=${sid//[^A-Za-z0-9._-]/_}
  # shellcheck disable=SC2016  # expanded by the inner bash
  bash -c 'source "$1" && mark_bridge_use "$2"' _ "$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")/common.sh" "$sid" >/dev/null 2>&1
  dir="${XDG_RUNTIME_DIR:-/tmp}/local-offload"
  marker="$dir/chrome-ready-${sid:-unknown}"
  failed="$dir/chrome-failed-${sid:-unknown}"
  if [[ ! -e $marker ]] && ! { [[ -e $failed ]] && mtime=$(stat -c %Y "$failed") && ((EPOCHSECONDS - mtime < 60)); }; then
    ready=${LOCAL_OFFLOAD_CHROME_READY:-$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")/chrome-ready.sh}
    mkdir -p "$dir" && : >"$failed"
    if timeout 50 "$ready" --timeout 40 </dev/null >&2; then
      : >"$marker"
      rm -f "$failed"
    fi
  fi

  [[ $tool == *__new_page || $tool == *__navigate_page ]] && start_service "$url" "$cwd" "$dir" "${sid:-unknown}"
  return 0
}

# start_service <url> <cwd> <marker dir> <session id>
start_service() {
  local url=$1 cwd=$2 dir=$3 sid=$4 port left work svc_marker mtime
  [[ $url =~ ^https?://(127\.0\.0\.1|localhost)(:([0-9]{1,5}))([/?#]|$) ]] || return 0
  port=$((10#${BASH_REMATCH[3]}))
  ((port > 0 && port <= 65535)) || return 0
  svc_marker="$dir/svc-$sid-$port"
  if [[ -e $svc_marker ]] && mtime=$(stat -c %Y "$svc_marker") && ((EPOCHSECONDS - mtime < 15)); then
    return 0
  fi
  # The hook has 60 s in all; chrome-ready may have used up to 50 of them.
  left=$((55 - SECONDS))
  ((left >= 15)) || return 0
  work=${LOCAL_OFFLOAD_WORK_TASK:-$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")/work-task.sh}
  [[ -x $work ]] || return 0
  mkdir -p "$dir" && : >"$svc_marker"
  [[ -n $cwd && -d $cwd ]] || cwd=.
  (cd "$cwd" && LOCAL_OFFLOAD_NO_AUTOPAIR=1 timeout "$left" "$work" svc-start -Port "$port" -WaitSec $((left - 10 < 30 ? left - 10 : 30))) </dev/null >&2 || true
}

main
exit 0
