#!/usr/bin/env bash
# Mark the tmux panes whose Claude Code is working, for the window title (set-titles-string in
# shell/agent-tmux.conf). In tmux Claude Code itself shows the idle mark ✳ all the time.
#
#   reasoning/agent-titles.sh <Claude Code's config folder>
#
# Started by agent-session.sh through tmux run-shell, one per tmux server; a new one replaces
# the old, so an updated script takes over. Ends with the server.
# Once a second it reads the status in Claude Code's record of each running session
# (sessions/<pid>.json) and sets the pane option @lo_busy where it changed.
set -uo pipefail
[[ "${TMUX:-}" && $# -eq 1 ]] || { echo "run by agent-session.sh inside tmux" >&2; exit 1; }
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
server="${TMUX#*,}"
server="${server%%,*}"

old="$(tmux show-options -gqv @lo_titles_pid)"
if [[ "$old" =~ ^[0-9]+$ && "$old" != "$$" ]] && tr '\0' ' ' 2>/dev/null <"/proc/$old/cmdline" | grep -q 'agent-titles\.sh'; then
  kill "$old" 2>/dev/null
fi
tmux set-option -g @lo_titles_pid "$$"
# What an earlier watcher left behind.
while read -r pane; do tmux set-option -pu -t "$pane" @lo_busy; done < <(tmux list-panes -a -F '#{pane_id}')

declare -A shown=() dead=()
while kill -0 "$server" 2>/dev/null; do
  declare -A busy=()
  for file in "$1"/sessions/*.json; do
    { record="$(<"$file")"; } 2>/dev/null || continue
    [[ "$record" =~ \"status\":[[:space:]]*\"busy\" ]] || continue
    # Sessions of another tmux server have other names.
    [[ "$record" =~ \"tmux\":[[:space:]]*\"(agent-[0-9]+-[0-9]+:@[0-9]+\.%[0-9]+)\" ]] || continue
    pane="${BASH_REMATCH[1]}"
    # The record of a killed process stays behind; it is looked up once.
    [[ -z "${dead[$record]:-}" ]] || continue
    [[ "$record" =~ \"pid\":[[:space:]]*([0-9]+) ]] && pid_running "${BASH_REMATCH[1]}" || { dead[$record]=1; continue; }
    busy[$pane]=1
  done
  for pane in "${!busy[@]}"; do
    [[ "${shown[$pane]:-}" ]] || { tmux set-option -p -t "$pane" @lo_busy 1 2>/dev/null && shown[$pane]=1; }
  done
  for pane in "${!shown[@]}"; do
    [[ "${busy[$pane]:-}" ]] || { tmux set-option -pu -t "$pane" @lo_busy 2>/dev/null; unset "shown[$pane]"; }
  done
  unset busy
  sleep 1
done
