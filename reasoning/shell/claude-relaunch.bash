# shellcheck shell=bash
# Sourced from ~/.bashrc (reasoning/setup-claude.sh adds the line). Wraps `claude` so that
# Claude Code can restart itself, for example after self-update changed its hooks:
# reasoning/relaunch-claude.sh writes a request file and ends the process; this function
# then starts `claude --resume <session> "<prompt>"` in the same terminal, so the same
# conversation goes on with the new settings. Without a request it returns as before.
claude() {
  local file="$HOME/.claude/relaunch/$$" code id prompt
  mkdir -p "${file%/*}" && rm -f "$file"
  LOCAL_OFFLOAD_RELAUNCH_FILE="$file" command claude "$@"
  code=$?
  while [[ -f "$file" ]]; do
    { IFS= read -r id; prompt="$(cat)"; } <"$file"
    rm -f "$file"
    [[ "$id" =~ ^[A-Za-z0-9-]+$ ]] || break
    printf '\n[local-offload] restarting Claude Code (session %s)\n' "$id" >&2
    LOCAL_OFFLOAD_RELAUNCH_FILE="$file" command claude --resume "$id" "$prompt"
    code=$?
  done
  return "$code"
}
