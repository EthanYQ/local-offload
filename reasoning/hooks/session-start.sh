#!/usr/bin/env bash
# Claude Code SessionStart hook for the reasoning side.
#
# When the session's cwd is under the reasoning-side dev folder (REASONING_DEV_ROOT in
# reasoning.env, else the parent folder of REASONING_PROJECT), prints one status line as
# additionalContext: is the tunnel up (WORK_SSH_PORT, CDP_PORT listening here), and is this
# folder paired (the cache pair.sh writes). Prints nothing outside the dev folder, without
# reasoning.env or on any error. Never uses ssh; finishes well within 1 s. Always exits 0.
#
# The line also names a newer release of the installed skill when its local tags know one
# (on the branch main: commits on origin/main not yet pulled). The tags come from a
# `git fetch --tags` this hook starts in the background at most once a day, so a release
# shows from the session after the fetch. LOCAL_OFFLOAD_UPDATE_CHECK=0 turns both off.

main() {
  local cwd root cache line path name paired="" best="" top main_wt cdp msg update pasta_note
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

  update=$(update_note)
  pasta_note=""
  if [[ ${LOCAL_OFFLOAD_PASTA_ACTIVE:-} != 1 && ${LOCAL_OFFLOAD_NO_PASTA:-0} != 1 ]]; then
    pasta_note=' WARNING: this session is not inside a pasta network namespace: ss -tn here shows this host'\''s connections; run reasoning/setup-pasta.sh as root, then restart Claude Code.'
  fi
  if ! tcp_listening "$WORK_SSH_PORT"; then
    emit "local-offload: tunnel DOWN — ask the user to start \"local-offload bridge\" on the working side, or wait for it to reconnect; never connect to the working side another way without the user's consent.$update$pasta_note"
    return 0
  fi
  tcp_listening "$CDP_PORT" && cdp=up || cdp=down

  # The project whose folder holds cwd, the deepest one (a worktree nested in a project is a
  # project of its own).
  cache=$(paired_cache_file)
  if [[ -r $cache ]]; then
    while IFS= read -r line; do
      path=${line%%$'\t'*}
      [[ -n $path ]] || continue
      if [[ $cwd == "$path" || $cwd == "$path"/* ]] && ((${#path} > ${#best})); then
        name=${line#"$path"}; name=${name#$'\t'}; name=${name%%$'\t'*}
        paired=${name:-$(basename "$path")}
        best=$path
      fi
    done <"$cache"
  fi
  top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || top=""
  main_wt=""
  [[ -n $top ]] && main_wt=$(main_worktree_of "$top")
  if [[ -n $main_wt && $top == "$main_wt"/* ]]; then
    msg="local-offload: tunnel up, CDP $cdp; this git worktree lies inside its repository — worktrees live next to it: git worktree move it to $(dirname "$main_wt")/$(basename "$main_wt")-$(basename "$top"), then run pair.sh --init there."
  elif [[ -n $top && $top != "$best" && -n $main_wt ]]; then
    msg="local-offload: tunnel up, CDP $cdp; this folder is a git worktree without a pairing of its own — run pair.sh --init (pairs it as a workspace: own mirror, own ports) before the first \$WORK call."
  elif [[ -n $paired ]]; then
    msg="local-offload: tunnel up, CDP $cdp; this folder is paired (project $paired) — run pair.sh --init (starts its sync) before the first \$WORK call."
  else
    msg="local-offload: tunnel up, CDP $cdp; this folder is not known to be paired — run pair.sh --init before the first \$WORK call."
  fi
  emit "$msg$update$pasta_note"
}

# " <notice>" when the installed skill is behind, else empty. Starts the daily fetch.
update_note() {
  [[ ${LOCAL_OFFLOAD_UPDATE_CHECK:-1} != 0 ]] || return 0
  local repo stamp branch current newest behind
  repo=${LOCAL_OFFLOAD_SKILL_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd -P)}
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || return 0
  stamp="${XDG_CACHE_HOME:-$HOME/.cache}/local-offload/last-fetch"
  if [[ -z $(find "$stamp" -mmin -1440 2>/dev/null) ]]; then
    mkdir -p "$(dirname "$stamp")" 2>/dev/null && touch "$stamp" 2>/dev/null
    # Through the proxy when one is set; an invalid proxy file skips the fetch.
    (proxy_apply >/dev/null 2>&1 || exit 0; setsid git -C "$repo" fetch --tags --quiet origin </dev/null >/dev/null 2>&1 &)
  fi
  branch=$(git -C "$repo" symbolic-ref --short -q HEAD)
  if [[ $branch == main ]]; then
    behind=$(git -C "$repo" rev-list --count HEAD..origin/main 2>/dev/null) || return 0
    ((behind > 0)) && printf ' The skill follows main and origin/main has %s new commit(s): offer reasoning/self-update.sh --channel main.' "$behind"
    return 0
  fi
  newest=$(git -C "$repo" tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
  [[ -n $newest ]] || return 0
  git -C "$repo" merge-base --is-ancestor "$newest^{commit}" HEAD 2>/dev/null && return 0
  current=$(git -C "$repo" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || echo 'an older version')
  printf ' local-offload %s is available (installed: %s): tell the user, and on their go-ahead run reasoning/self-update.sh.' "$newest" "$current"
}

emit() {
  jq -cn --arg c "$1" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
}

main
exit 0
