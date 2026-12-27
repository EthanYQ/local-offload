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
#   3. a new session in --dir (default: the current folder): --command, then a login shell.
#      Without --command, Claude Code with the folder's most recent conversation; when that
#      one is open in another terminal, a new conversation and a line that says where it is.
#      (One conversation open twice is written to one transcript: a later resume shows only
#      one of the two continuations.)
# A session left at that shell with nothing running and no terminal is removed.
# --dir-b64 and --command-b64 take the same values as base64url.
# New sessions run in a pasta network namespace (reasoning/pasta-netns.sh): ss -tn and
# /proc/net/tcp inside show only the namespace, not this host's connection tables, while
# the bridge's 127.0.0.1 ports stay reachable. LOCAL_OFFLOAD_NO_PASTA=1 or missing pasta
# falls back to the host network namespace.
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
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
client=""
new=0
dir="$PWD"
command=""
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

# Where conversation $1 is open now, as a phrase for the user; fails when it is not open.
# Claude Code keeps one <pid>.json per running session.
conversation_open_at() {
  local file pid id tmux_at claimed resume
  for file in "$CLAUDE_DIR"/sessions/*.json; do
    [[ -r "$file" ]] || continue
    IFS=$'\t' read -r pid id tmux_at < <(jq -r '[.pid, .sessionId, (.tmux // "")] | @tsv' "$file" 2>/dev/null) || continue
    [[ "$id" == "$1" && "$pid" =~ ^[0-9]+$ ]] && pid_running "$pid" || continue
    if [[ "$tmux_at" ]]; then echo "tmux 会话 ${tmux_at%%:*}"; else echo "一个未使用 tmux 的终端（PID $pid）"; fi
    return 0
  done
  # A terminal opened a moment ago whose Claude Code has not registered yet.
  while IFS='|' read -r resume claimed file; do
    if [[ "$resume" == "$1" ]] && ((EPOCHSECONDS - ${claimed:-0} < 60)); then echo "tmux 会话 $file"; return 0; fi
  done < <(t list-sessions -F '#{@lo_resume}|#{@lo_claimed}|#{session_name}' 2>/dev/null || true)
  return 1
}
# The most recent conversation of folder $1: the newest transcript with a prompt in it that
# was not made by claude -p or an SDK. Prints its id; fails when there is none.
latest_conversation() {
  local file
  while IFS= read -r file; do
    grep -q '"type":"user"' "$file" || continue
    ! grep -m 1 -o '"entrypoint":"[^"]*"' "$file" | grep -q '"sdk' || continue
    basename "$file" .jsonl
    return 0
  done < <(find "$CLAUDE_DIR/projects/${1//[^A-Za-z0-9]/-}" -maxdepth 1 -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d ' ' -f 2-)
  return 1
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
  resume=""
  if [[ -z "$command" ]]; then
    command=claude
    if id="$(latest_conversation "$dir")" && [[ "$id" =~ ^[A-Za-z0-9-]+$ ]]; then
      if at="$(conversation_open_at "$id")"; then
        printf -v command 'printf "%%s\\n" %q; claude' "[local-offload] 最近的对话已在${at}中打开，这里开始新对话。"
      else
        command="claude --resume $id"
        resume="$id"
      fi
    fi
  fi
  # bash -i reads ~/.bashrc: PATH and the claude wrapper that lets Claude Code restart itself.
  # shellcheck disable=SC2016  # expanded inside the session
  session_shell=(bash -ic 'c="$LO_COMMAND"; unset LO_COMMAND; eval "$c"; tmux set-option @lo_done 1; exec bash -l')
  if [[ "${LOCAL_OFFLOAD_NO_PASTA:-0}" != 1 && -x "$HERE/pasta-netns.sh" ]] && command -v pasta >/dev/null 2>&1; then
    if "$HERE/pasta-netns.sh" --check; then
      session_shell=("$HERE/pasta-netns.sh" -- "${session_shell[@]}")
    else
      echo "local-offload: pasta cannot create a user namespace; this session runs in the host network namespace. Run reasoning/setup-pasta.sh as root, then restart the session." >&2
    fi
  elif [[ "${LOCAL_OFFLOAD_NO_PASTA:-0}" != 1 ]]; then
    echo "local-offload: pasta (passt) is not installed; this session runs in the host network namespace. Run reasoning/setup-pasta.sh as root, then restart the session." >&2
  fi
  # The two variables: a running tmux server would give the session its own values.
  t new-session -d -s "$target" -c "$dir" -e COLORTERM=truecolor -e "LO_COMMAND=$command" \
    -e "LOCAL_OFFLOAD_NO_PASTA=${LOCAL_OFFLOAD_NO_PASTA:-0}" -e LOCAL_OFFLOAD_PASTA_ACTIVE= \
    "${session_shell[@]}" ||
    die "tmux could not start a session"
  t set-option -t "=$target:" @lo_resume "$resume"
else
  # The server may have started with an older release's settings.
  t source-file "$CONF" || true
fi
# tmux prints a job that fails or is killed over the pane, and a new watcher kills the old one:
# the shell stays around it (no exec) and always succeeds.
printf -v titles '%q %q >/dev/null 2>&1 || :' "$HERE/agent-titles.sh" "$CLAUDE_DIR"
t run-shell -b "$titles" || true
t set-option -t "=$target:" @lo_client "$client"
t set-option -t "=$target:" @lo_claimed "$EPOCHSECONDS"
exec 9>&-

t attach-session -d -t "=$target" || die "could not attach to the session $target"
