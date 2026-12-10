#!/usr/bin/env bash
# End stale sshd sessions that still hold ports the working side is about to forward.
#
#   clear-stale-listeners.sh <port>...
#
# The working side runs this over its own ssh login (`ssh <reasoningHost>`) before it
# starts `ssh -R` (the main tunnel and the extension tunnel). When the working side goes
# away without closing TCP (sleep, network loss, a path that drops packets), the old sshd
# session keeps listening until sshd's ClientAliveInterval x ClientAliveCountMax ends it,
# and a new `ssh -R` on that port fails with "remote port forwarding failed".
#
# A process is ended only when all of these hold:
#   - it is an sshd session process (not the sshd listener) owned by the calling user;
#   - it listens on 127.0.0.1:<port>;
#   - the peer of its SSH connection has the caller's IP (the first field of $SSH_CLIENT);
#   - it is not the caller's own session or one of its ancestors.
# Anything else listening on the port is left alone and reported.
#
# Output, one KEY=value line each:
#   CALLER=<ip>                      the IP sessions must come from
#   FREE=<port>                      nothing listens on 127.0.0.1:<port>
#   CLEARED=<port> pid <pid>         that stale sshd session was ended
#   KEPT=<port> pid <pid>: <reason>  a listener that does not qualify, left alone
#   BUSY=<port>                      127.0.0.1:<port> still listens afterwards
#   ERROR=<text>
# Exit code: 0 every port is free; 1 some port is still BUSY; 2 usage error, no SSH_CLIENT,
# or no working `ss`.
set -uo pipefail

WAIT_STEPS="${WAIT_STEPS:-15}"        # polls after each signal
WAIT_INTERVAL="${WAIT_INTERVAL:-0.2}" # seconds between polls

# Lookups, one function each so the tests can replace them.
proc_comm() { cat "/proc/$1/comm" 2>/dev/null; }
proc_uid() { awk '/^Uid:/ { print $2 }' "/proc/$1/status" 2>/dev/null; }
proc_ppid() { awk '/^PPid:/ { print $2 }' "/proc/$1/status" 2>/dev/null; }
caller_uid() { id -u; }
signal_pid() { kill -s "$1" "$2" 2>/dev/null; }

# An address from ss without its port, brackets and IPv4-mapped prefix.
bare_ip() {
  local address="${1%:*}"
  address="${address#[}"
  address="${address%]}"
  printf '%s' "${address#::ffff:}"
}

# `ss -Hltnp` lines of listeners on exactly 127.0.0.1:<port>.
listen_lines() {
  ss -Hltnp 2>/dev/null | awk -v want="127.0.0.1:$1" '$4 == want'
}

# PIDs listening on 127.0.0.1:<port> ("?" for a listener whose process is not visible).
listen_pids() {
  local line pids
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    pids="$(grep -o 'pid=[0-9]*' <<<"$line" | cut -d= -f2)"
    if [[ -n "$pids" ]]; then printf '%s\n' "$pids"; else echo '?'; fi
  done < <(listen_lines "$1") | sort -u
}

# Peer IPs of the established connections <pid> holds on the sshd port <server port>:
# the SSH connection of that session.
session_peer_ips() {
  ss -Htnp 2>/dev/null | awk -v pid="pid=$1," -v sport=":$2" '
    $1 == "ESTAB" && index($0, pid) && substr($4, length($4) - length(sport) + 1) == sport { print $5 }' |
    while IFS= read -r peer; do bare_ip "$peer"; echo; done | sort -u
}

# The caller's process and its ancestors, one PID per line.
caller_chain() {
  local pid=$$ guard=0
  while [[ -n "$pid" && "$pid" != 0 ]] && ((guard++ < 64)); do
    echo "$pid"
    [[ "$pid" == 1 ]] && break
    pid="$(proc_ppid "$pid")"
  done
}

# Why <pid> must not be ended, or nothing when it is a stale session of the caller.
reason_to_keep() {
  local pid="$1" comm uid ppid peers
  [[ "$pid" == '?' ]] && { echo 'the process is not visible to this user'; return; }
  grep -qx "$pid" <<<"$CHAIN" && { echo "the caller's own session"; return; }
  comm="$(proc_comm "$pid")"
  [[ "$comm" == sshd || "$comm" == sshd-session ]] || { echo "not an sshd session (${comm:-gone})"; return; }
  ppid="$(proc_ppid "$pid")"
  [[ "$ppid" == 1 || -z "$ppid" ]] && { echo 'the sshd listener'; return; }
  uid="$(proc_uid "$pid")"
  [[ "$uid" == "$UID_SELF" ]] || { echo "owned by uid ${uid:-?}, not the caller (uid $UID_SELF)"; return; }
  peers="$(session_peer_ips "$pid" "$SERVER_PORT")"
  [[ -n "$peers" ]] || { echo "no SSH connection on port $SERVER_PORT"; return; }
  [[ "$peers" == "$CALLER_IP" ]] || echo "SSH peer ${peers//$'\n'/,} is not the caller $CALLER_IP"
}

# Wait until <pid> no longer listens on 127.0.0.1:<port>; false if it still does.
wait_released() {
  local step
  for ((step = 0; step < WAIT_STEPS; step++)); do
    listen_pids "$1" | grep -qx "$2" || return 0
    sleep "$WAIT_INTERVAL"
  done
  ! listen_pids "$1" | grep -qx "$2"
}

clear_port() {
  local port="$1" pid reason
  local -a pids
  mapfile -t pids < <(listen_pids "$port")
  if ((${#pids[@]} == 0)); then
    echo "FREE=$port"
    return 0
  fi
  for pid in "${pids[@]}"; do
    reason="$(reason_to_keep "$pid")"
    if [[ -n "$reason" ]]; then
      echo "KEPT=$port pid $pid: $reason"
      continue
    fi
    signal_pid TERM "$pid"
    if ! wait_released "$port" "$pid"; then
      signal_pid KILL "$pid"
      wait_released "$port" "$pid" || { echo "KEPT=$port pid $pid: still listening after KILL"; continue; }
    fi
    echo "CLEARED=$port pid $pid"
  done
  if [[ -n "$(listen_lines "$port")" ]]; then
    echo "BUSY=$port"
    return 1
  fi
  return 0
}

main() {
  local port code=0
  if (($# == 0)); then
    echo "ERROR=usage: clear-stale-listeners.sh <port>..."
    return 2
  fi
  for port in "$@"; do
    if [[ ! "$port" =~ ^[0-9]+$ ]] || ((port < 1024 || port > 65535)); then
      echo "ERROR=port '$port': use 1024-65535"
      return 2
    fi
  done
  local -a client
  read -r -a client <<<"${SSH_CLIENT:-}"
  if ((${#client[@]} < 3)); then
    echo 'ERROR=SSH_CLIENT is not set: run this over the working side'"'"'s ssh login'
    return 2
  fi
  if ! ss -Hltnp >/dev/null 2>&1; then
    echo 'ERROR=ss (iproute2) is missing or failed: cannot see the listeners'
    return 2
  fi
  CALLER_IP="$(bare_ip "${client[0]}:0")"
  SERVER_PORT="${client[2]}"
  UID_SELF="$(caller_uid)"
  CHAIN="$(caller_chain)"
  echo "CALLER=$CALLER_IP"
  for port in "$@"; do
    clear_port "$port" || code=1
  done
  return "$code"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
  exit $?
fi
