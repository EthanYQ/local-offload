# shellcheck shell=bash
# Sourced from ~/.bashrc (reasoning/setup-claude.sh adds the line). Wraps `claude` so that
# Claude Code can restart itself, for example after self-update changed its hooks:
# reasoning/relaunch-claude.sh writes a request file and ends the process; this function
# then starts `claude "<prompt>" --resume <session> <the first start's options>` in the same
# terminal, so the same conversation goes on with the new settings and the same permission
# mode, model, directories and so on. Without a request it returns as before.
# An existing `alias claude=...` (the old local install writes one) is replaced by this
# function, which runs what the alias ran.

if [[ -z "${__local_offload_claude_cmd:-}" ]]; then
  # Set when this shell was started by the claude function below, without the user's aliases.
  __local_offload_claude_cmd="${LOCAL_OFFLOAD_CLAUDE_CMD:-command claude}"
  unset LOCAL_OFFLOAD_CLAUDE_CMD
  if __local_offload_alias="$(alias claude 2>/dev/null)"; then
    # alias prints: alias claude='<text>'; eval turns that back into <text>.
    eval "__local_offload_claude_cmd=${__local_offload_alias#alias claude=}"
    unalias claude
  fi
  unset __local_offload_alias
fi

# Runs the real claude with the given arguments (through the replaced alias, if any).
__local_offload_claude_run() { eval "$__local_offload_claude_cmd"' "$@"'; }

# Sets __local_offload_keep to the options of a claude command line, without its prompt
# and without the options that pick a session (-c, -r, --session-id, ...), which the
# restart sets itself. Which options take values comes from `claude --help`.
__local_offload_claude_options() {
  local -A takes=()
  local line opt arg want=0 many=0
  # "  -r, --resume [value]", "  --allowedTools, --allowed-tools <tools...>"
  local re='^[[:space:]]+(-[A-Za-z],[[:space:]]+)?(--[A-Za-z0-9-]+)(,[[:space:]]+(--[A-Za-z0-9-]+))?[[:space:]]+([<[])[^].>]*(\.\.\.)?[]>]'
  while IFS= read -r line; do
    [[ "$line" =~ $re ]] || continue
    local kind=1; [[ -n "${BASH_REMATCH[6]}" ]] && kind=2
    takes[${BASH_REMATCH[2]}]=$kind
    [[ -n "${BASH_REMATCH[4]}" ]] && takes[${BASH_REMATCH[4]}]=$kind
    [[ -n "${BASH_REMATCH[1]}" ]] && takes[${BASH_REMATCH[1]%%,*}]=$kind
  done < <(__local_offload_claude_run --help 2>/dev/null)
  __local_offload_keep=()
  local drop=0 skip=0
  for arg in "$@"; do
    if ((skip)); then break; fi
    if [[ "$arg" == -- ]]; then skip=1; continue; fi
    if [[ "$arg" == -* ]]; then
      opt="${arg%%=*}"
      case "$opt" in
        -c|--continue|-r|--resume|--session-id|--fork-session|-p|--print|--from-pr) drop=1 ;;
        *) drop=0 ;;
      esac
      want=0; many=0
      if [[ "$arg" != *=* ]]; then
        case "${takes[$opt]:-0}" in 1) want=1 ;; 2) want=1; many=1 ;; esac
      fi
      ((drop)) || __local_offload_keep+=("$arg")
    elif ((want)); then
      ((drop)) || __local_offload_keep+=("$arg")
      ((many)) || want=0
    fi
    # Any other word is the prompt: left out.
  done
}

unalias claude 2>/dev/null
function claude {
  # Started outside a pasta network namespace (for example in a plain ssh shell): run in a
  # child through pasta-netns.sh, which starts a bash with this file sourced again and exports
  # LOCAL_OFFLOAD_PASTA_ACTIVE=1 (stopping the recursion). Not exec: when Claude Code exits
  # the interactive shell must come back. Sessions of agent-session.sh are already inside one.
  if [[ -z "${LOCAL_OFFLOAD_PASTA_ACTIVE:-}" && "${LOCAL_OFFLOAD_NO_PASTA:-0}" != 1 ]]; then
    local pasta_netns="$HOME/.claude/skills/local-offload/reasoning/pasta-netns.sh"
    if [[ -x "$pasta_netns" ]] && "$pasta_netns" --check; then
      # shellcheck disable=SC2016  # expanded by the inner bash, not here
      LOCAL_OFFLOAD_CLAUDE_CMD="$__local_offload_claude_cmd" "$pasta_netns" -- "$BASH" -c 'source "$HOME/.claude/skills/local-offload/reasoning/shell/claude-relaunch.bash"; claude "$@"' _ "$@"
      return $?
    fi
  fi
  local file code id prompt started
  local -a args=("$@")
  # A random name: $$ is the same in every PID namespace that starts with this shell.
  mkdir -p "$HOME/.claude/relaunch"
  file="$(mktemp -u "$HOME/.claude/relaunch/XXXXXXXXXX")"
  LOCAL_OFFLOAD_RELAUNCH_FILE="$file" __local_offload_claude_run "$@"
  code=$?
  while [[ -f "$file" ]]; do
    { IFS= read -r id; prompt="$(cat)"; } <"$file"
    rm -f "$file"
    [[ "$id" =~ ^[A-Za-z0-9-]+$ ]] || break
    __local_offload_claude_options "${args[@]}"
    printf '\n[local-offload] restarting Claude Code (session %s)\n' "$id" >&2
    started=$SECONDS
    LOCAL_OFFLOAD_RELAUNCH_FILE="$file" __local_offload_claude_run "$prompt" --resume "$id" "${__local_offload_keep[@]}"
    code=$?
    # Exit 1 at once: the first start's options were refused (a usage error); resume without them.
    if ((code == 1 && SECONDS - started < 5 && ${#__local_offload_keep[@]})) && [[ ! -f "$file" ]]; then
      printf '[local-offload] claude refused the options %s; resuming without them\n' "${__local_offload_keep[*]}" >&2
      __local_offload_keep=()
      LOCAL_OFFLOAD_RELAUNCH_FILE="$file" __local_offload_claude_run "$prompt" --resume "$id"
      code=$?
    fi
    args=("${__local_offload_keep[@]}")
  done
  return "$code"
}
