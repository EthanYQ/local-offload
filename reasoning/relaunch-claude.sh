#!/usr/bin/env bash
# Restart this Claude Code session in place: the same conversation resumes in the same
# terminal, with the prompt as its next message. Run it as the last step of a turn.
#
#   reasoning/relaunch-claude.sh [--delay <seconds>] "<prompt>"
#
# Needs the `claude` shell wrapper (reasoning/shell/claude-relaunch.bash, sourced from
# ~/.bashrc by setup-claude.sh): it sets LOCAL_OFFLOAD_RELAUNCH_FILE. Writes the session ID
# and the prompt there, then ends Claude Code (SIGTERM) after --delay seconds (default 5),
# when the turn is over; the wrapper starts `claude --resume <session> "<prompt>"`.
# The process to end is CLAUDE_PID, else the nearest claude process among the parents.
# Exit: 0 scheduled; 3 cannot restart by itself (no wrapper: Claude Code was not started
# through it; or no session ID or claude process found): ask the user to restart Claude
# Code; 1 another error.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

delay=5
while (($#)); do
  case "$1" in
    --delay)
      [[ "${2:-}" =~ ^[0-9]{1,3}$ ]] || die "--delay takes 0-999 seconds"
      delay="$2"
      shift 2
      ;;
    -h|--help) sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) break ;;
  esac
done
(($# == 1)) && [[ -n "${1//[[:space:]]/}" ]] || die "Give the prompt to resume with, as one argument."
prompt="$1"

file="${LOCAL_OFFLOAD_RELAUNCH_FILE:-}"
if [[ -z "$file" ]]; then
  err "Claude Code was not started through the claude shell wrapper; it cannot restart itself."
  err "Install it with reasoning/setup-claude.sh, then the user restarts Claude Code once."
  exit 3
fi
is_claude() { [[ "$1" =~ ^[0-9]+$ && "$(ps -o comm= -p "$1" 2>/dev/null)" == claude ]]; }
manual() { err "$1"; err "Ask the user to restart Claude Code."; exit 3; }
id="${CLAUDE_CODE_SESSION_ID:-}"
[[ "$id" =~ ^[A-Za-z0-9-]+$ ]] || manual "CLAUDE_CODE_SESSION_ID is not set, so the session to resume is unknown."
pid="${CLAUDE_PID:-}"
if [[ -n "$pid" ]]; then
  is_claude "$pid" || die "CLAUDE_PID ($pid) is not a running claude process."
else
  # Claude Code versions that do not export CLAUDE_PID: the nearest claude ancestor.
  pid=$PPID
  while [[ "$pid" =~ ^[0-9]+$ ]] && ((pid > 1)) && ! is_claude "$pid"; do
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
  done
  is_claude "$pid" || manual "No claude process among this script's parents."
fi

mkdir -p "$(dirname "$file")"
printf '%s\n%s\n' "$id" "$prompt" >"$file"
# Detached from this shell and its process group: Claude Code ends the tool's processes
# when the turn ends.
# shellcheck disable=SC2016  # expanded by the inner bash
setsid nohup bash -c 'sleep "$1"; kill -TERM "$2" 2>/dev/null' _ "$delay" "$pid" </dev/null >/dev/null 2>&1 &
ok "Claude Code (PID $pid) ends in ${delay}s and resumes session $id in the same terminal."
