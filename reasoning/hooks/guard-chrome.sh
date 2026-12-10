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
# Reads the hook JSON on stdin. Always exits 0; any internal error allows.
# LOCAL_OFFLOAD_CHROME_READY overrides the chrome-ready.sh path (tests).

main() {
  local fields tool front sid ready dir marker failed mtime
  command -v jq >/dev/null || return 0
  fields=$(jq -r '[.tool_name // "", (.tool_input.bringToFront == true), .session_id // ""] | @tsv' 2>/dev/null) || return 0
  [[ -n $fields ]] || return 0
  IFS=$'\t' read -r tool front sid <<<"$fields"

  if [[ $tool == *__select_page && $front == true ]]; then
    jq -cn --arg r "local-offload: never bring the debug Chrome to the front (it takes the user's focus); call select_page without bringToFront." \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    return 0
  fi

  sid=${sid//[^A-Za-z0-9._-]/_}
  dir="${XDG_RUNTIME_DIR:-/tmp}/local-offload"
  marker="$dir/chrome-ready-${sid:-unknown}"
  failed="$dir/chrome-failed-${sid:-unknown}"
  [[ -e $marker ]] && return 0
  if [[ -e $failed ]] && mtime=$(stat -c %Y "$failed") && ((EPOCHSECONDS - mtime < 60)); then
    return 0
  fi
  ready=${LOCAL_OFFLOAD_CHROME_READY:-$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")/chrome-ready.sh}
  mkdir -p "$dir" && : >"$failed"
  if timeout 50 "$ready" --timeout 40 </dev/null >&2; then
    : >"$marker"
    rm -f "$failed"
  fi
  return 0
}

main
exit 0
