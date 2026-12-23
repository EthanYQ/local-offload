#!/usr/bin/env bash
# Run the agent in tmux, so it keeps working when its terminal disconnects. The working
# side's agent terminal (working/agent-terminal.ps1) calls this over ssh, and calls it again
# with the same --client after a lost connection.
#
#   reasoning/agent-session.sh [--client <id>] [--new] [--dir <dir>] [--command <command>]
#   reasoning/agent-session.sh --list
#   reasoning/agent-session.sh --kill <session>
#
# Attaches this terminal to the first of:
#   1. the session --client used before (a terminal still attached to it is detached: after a
#      lost connection sshd may keep the old one for minutes);
#   2. without --new: the most recently used session in --dir that no terminal shows, such as
#      one whose window was closed;
#   3. a new session: --command (default: claude -c) in --dir (default: the current folder),
#      then a login shell.
# A session left at that shell with nothing running and no terminal is removed.
# --dir-b64 and --command-b64 take the same values as base64url.
# The sessions live on a tmux server of their own (socket local-offload, settings in
# shell/agent-tmux.conf). A reboot of this host ends them.
# --list prints: name, attached or detached, running or shell, folder.
# Exit: 0 the session ended or this terminal was detached; 1 an error. Never 255, which ssh
# uses for a lost connection.
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"

SOCKET="${LOCAL_OFFLOAD_TMUX_SOCKET:-local-offload}"
CONF="$HERE/shell/agent-tmux.conf"
client=""
new=0
dir="$PWD"
command="claude -c"
action=attach
kill_name=""
need() { (($# >= 2)) || die "$1 needs a value"; }
while (($#)); do
  case "$1" in
    --client)
      need "$@"
      [[ "$2" =~ ^[A-Za-z0-9-]{1,64}$ ]] || die "--client takes letters, digits and -"
      client="$2"; shift 2 ;;
    --new) new=1; shift ;;
    --dir) need "$@"; dir="$2"; shift 2 ;;
    --dir-b64) need "$@"; dir="$(b64url_decode "$2")"; shift 2 ;;
    --command) need "$@"; command="$2"; shift 2 ;;
    --command-b64) need "$@"; command="$(b64url_decode "$2")"; shift 2 ;;
    --list) action=list; shift ;;
    --kill) need "$@"; action="kill"; kill_name="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done
command -v tmux >/dev/null || die "tmux is not installed on the reasoning side (Debian/Ubuntu: apt install tmux)"

# fd 9 is the lock below: a tmux server started here must not keep it.
t() { tmux -u -L "$SOCKET" -f "$CONF" "$@" 9>&-; }
# One line per session, the most recently used first: name, attached terminals, client id,
# time of the last claim, 1 once --command ended, the pane's program, folder.
sessions() {
  t list-sessions -F '#{session_activity}|#{session_name}|#{session_attached}|#{@lo_client}|#{@lo_claimed}|#{@lo_done}|#{pane_current_command}|#{session_path}' 2>/dev/null |
    sort -t '|' -k1,1nr | cut -d '|' -f 2- || true
}

if [[ "$action" == list ]]; then
  while IFS='|' read -r name attached _ _ finished _ path; do
    printf '%s\t%s\t%s\t%s\n' "$name" "$( ((attached)) && echo attached || echo detached)" "$([[ "$finished" ]] && echo shell || echo running)" "$path"
  done < <(sessions)
  exit 0
fi
if [[ "$action" == kill ]]; then
  t kill-session -t "=$kill_name" || die "no session $kill_name (see --list)"
  exit 0
fi

[[ -d "$dir" ]] || die "no such folder: $dir"
dir="$(cd "$dir" && pwd -P)"
[[ -n "$client" ]] || client="local-$$-$EPOCHSECONDS"

# One terminal at a time picks a session: terminals opened together must not get the same one.
mkdir -p "$HOME/.cache/local-offload"
exec 9>"$HOME/.cache/local-offload/agent-session.lock"
flock -w 10 9 || die "another terminal is still picking its session; try again"

target=""
candidate=""
while IFS='|' read -r name attached owner claimed finished program path; do
  if [[ "$owner" == "$client" ]]; then target="$name"; break; fi
  ((attached)) && continue
  # Picked a moment ago by a terminal that is about to attach.
  ((EPOCHSECONDS - ${claimed:-0} < 15)) && continue
  if [[ "$finished" ]]; then
    [[ "$program" != bash ]] || t kill-session -t "=$name" || true
    continue
  fi
  [[ -n "$candidate" || "$path" != "$dir" ]] || candidate="$name"
done < <(sessions)
((new)) || target="${target:-$candidate}"

if [[ -z "$target" ]]; then
  target="agent-$EPOCHSECONDS-$$"
  # bash -i reads ~/.bashrc: PATH and the claude wrapper that lets Claude Code restart itself.
  # shellcheck disable=SC2016  # expanded inside the session
  t new-session -d -s "$target" -c "$dir" -e COLORTERM=truecolor -e "LO_COMMAND=$command" \
    bash -ic 'c="$LO_COMMAND"; unset LO_COMMAND; eval "$c"; tmux set-option @lo_done 1; exec bash -l' ||
    die "tmux could not start a session"
else
  # The server may have started with an older release's settings.
  t source-file "$CONF" || true
fi
t set-option -t "=$target:" @lo_client "$client"
t set-option -t "=$target:" @lo_claimed "$EPOCHSECONDS"
exec 9>&-

t attach-session -d -t "=$target" || die "could not attach to the session $target"
