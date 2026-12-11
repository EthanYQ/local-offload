#!/usr/bin/env bash
# Claude Code SessionStart hook for the reasoning side.
#
# When the session's cwd is under the reasoning-side dev folder (REASONING_DEV_ROOT in
# reasoning.env, else the parent folder of REASONING_PROJECT), prints one status line as
# additionalContext: is the tunnel up (WORK_SSH_PORT, CDP_PORT listening here), and is this
# folder paired (the cache pair.sh writes). Prints nothing outside the dev folder, without
# reasoning.env or on any error. Never uses ssh; finishes well within 1 s. Always exits 0.

main() {
  local cwd root cache line path name paired="" cdp msg
  command -v jq >/dev/null || return 0
  cwd=$(jq -r '.cwd // empty' 2>/dev/null) || return 0
  [[ -n $cwd ]] || return 0

  # shellcheck source=../common.sh
  source "$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")/common.sh" || return 0
  [[ -f $LOCAL_OFFLOAD_ENV || -f $LOCAL_OFFLOAD_LEGACY_ENV ]] || return 0
  load_env 2>/dev/null || return 0

  root=${REASONING_DEV_ROOT:-}
  [[ -n $root ]] || { [[ -n $REASONING_PROJECT ]] && root=$(dirname "$REASONING_PROJECT"); }
  [[ -n $root ]] || return 0
  root=$(cd "$root" 2>/dev/null && pwd -P) || return 0
  cwd=$(cd "$cwd" 2>/dev/null && pwd -P) || return 0
  [[ $cwd == "$root"/* ]] || return 0

  if ! tcp_listening "$WORK_SSH_PORT"; then
    emit 'local-offload: tunnel DOWN — ask the user to start "local-offload bridge" on the working side.'
    return 0
  fi
  tcp_listening "$CDP_PORT" && cdp=up || cdp=down

  cache=$(paired_cache_file)
  if [[ -r $cache ]]; then
    while IFS= read -r line; do
      path=${line%%$'\t'*}
      [[ -n $path ]] || continue
      if [[ $cwd == "$path" || $cwd == "$path"/* ]]; then
        name=${line#"$path"}; name=${name#$'\t'}; name=${name%%$'\t'*}
        paired=${name:-$(basename "$path")}
        break
      fi
    done <"$cache"
  fi

  if [[ -n $paired ]]; then
    msg="local-offload: tunnel up, CDP $cdp; this folder is paired (project $paired) — run pair.sh --init (starts its sync) before the first \$WORK call."
  else
    msg="local-offload: tunnel up, CDP $cdp; this folder is not known to be paired — run pair.sh --init before the first \$WORK call."
  fi
  emit "$msg"
}

emit() {
  jq -cn --arg c "$1" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
}

main
exit 0
