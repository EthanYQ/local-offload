#!/usr/bin/env bash
# Run a command inside a pasta network namespace: a separate network namespace whose
# connection tables (ss -tn, /proc/net/tcp) show only its own traffic, while outbound
# connections leave through the host network. Host loopback listeners (the bridge's
# 127.0.0.1:2222, 9222, 9876, 8790, ...) stay reachable on 127.0.0.1 inside the
# namespace (pasta forwards them with its default -T auto).
#
#   reasoning/pasta-netns.sh -- <command> [args...]
#   reasoning/pasta-netns.sh --check      # exit 0: a command can run this way here
#
# Needs the pasta binary (passt package) and permission to create an unprivileged user
# namespace: on Ubuntu 24.04+ run reasoning/setup-pasta.sh as root once (it adds the
# AppArmor profile that allows pasta its user namespace).
#
# What the command sees:
#   user  its own uid and gid. pasta maps them to 0; a nested user namespace maps them back,
#         because OpenSSH takes the home folder from the uid (0: /root/.ssh, so no
#         working-side alias and no keys) and Claude Code refuses some options to root.
#   PIDs  a PID namespace of its own (pasta always makes one). Its PIDs start at a random
#         number, so that files named after a PID (Claude Code's sessions/<pid>.json) differ
#         between sessions. The host finds such a process with pid_running in common.sh.
#   env   LOCAL_OFFLOAD_PASTA_ACTIVE=1; SSH_CLIENT and SSH_CONNECTION, which hold the
#         address of the user's machine, are removed.
#   DNS   the host /etc/resolv.conf points at systemd-resolved on 127.0.0.53, which the
#         namespace cannot reach. A resolv.conf naming pasta's --dns-forward address is
#         bind-mounted over it in a private mount namespace.
#
# LOCAL_OFFLOAD_NO_PASTA=1 is honoured by the callers (agent-session.sh, claude-relaunch.bash).
# Exit: the command's exit code; 127 when pasta or unshare is missing.
set -euo pipefail

if [[ "${1:-}" == --inner ]]; then
  # Inside pasta (root in the new user namespace): resolv.conf path, uid, gid, command.
  resolv=$2 uid=$3 gid=$4
  shift 4
  export LOCAL_OFFLOAD_PASTA_ACTIVE=1
  unset SSH_CLIENT SSH_CONNECTION
  pid_max=$(cat /proc/sys/kernel/pid_max 2>/dev/null || echo 32768)
  { echo $((300 + RANDOM * (pid_max / 32768))) >/proc/sys/kernel/ns_last_pid; } 2>/dev/null || true
  # shellcheck disable=SC2016  # expanded by the inner sh, not here
  exec unshare --mount --propagation private sh -c '
    mount --bind "$1" /etc/resolv.conf 2>/dev/null || echo "local-offload: cannot bind $1 over /etc/resolv.conf; DNS may fail" >&2
    uid=$2 gid=$3
    shift 3
    # Files of the host root have an unknown owner in here, and ssh refuses such files when
    # ssh_config includes them: put a copy that belongs to the user in their place.
    d=/etc/ssh/ssh_config.d
    if ls "$d"/*.conf >/dev/null 2>&1 && tmp=$(mktemp -d); then
      if mount -t tmpfs -o mode=755 tmpfs "$tmp" 2>/dev/null; then
        (umask 022; cp -L "$d"/*.conf "$tmp"/ 2>/dev/null)
        chmod go-w "$tmp"/* 2>/dev/null
        mount --bind "$tmp" "$d" 2>/dev/null || echo "local-offload: cannot replace $d; ssh may refuse to start" >&2
        umount "$tmp"
      fi
      rmdir "$tmp"
    fi
    exec unshare --user --map-user="$uid" --map-group="$gid" -- "$@"
  ' pasta-netns "$resolv" "$uid" "$gid" "$@"
fi

# Run the inner phase through bash with an absolute path: $0 may be relative, and some
# environments (CI workspaces on noexec mounts, for one) cannot exec the script directly.
bash_bin=$(command -v bash || echo /bin/bash)
self=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)
self=${self:-${BASH_SOURCE[0]}}

if [[ "${1:-}" == --check ]]; then
  # shellcheck disable=SC2016  # expanded by the inner sh, not here
  exec "$bash_bin" "$self" -- sh -c '[ "$(id -u)" = "$1" ]' _ "$(id -u)" </dev/null >/dev/null 2>&1
fi
[[ "${1:-}" == -- ]] && shift
(($#)) || { echo "usage: pasta-netns.sh -- <command> [args...]" >&2; exit 2; }
if ! command -v pasta >/dev/null 2>&1; then
  echo "local-offload: pasta (passt package) is not installed; run reasoning/setup-pasta.sh as root" >&2
  exit 127
fi
if ! command -v unshare >/dev/null 2>&1; then
  echo "local-offload: unshare (util-linux) is not installed" >&2
  exit 127
fi

cache="${XDG_CACHE_HOME:-$HOME/.cache}/local-offload"
mkdir -p "$cache"
resolv="$cache/pasta-resolv.conf"
# Keep the host's search domains when present; comments and options are dropped.
search=$(awk '$1 == "search" { sub(/^[[:space:]]*search[[:space:]]+/, ""); print; exit }' /etc/resolv.conf 2>/dev/null || true)
{
  printf 'nameserver 169.254.1.1\n'
  [[ -n $search ]] && printf 'search %s\n' "$search"
} >"$resolv"
exec pasta --config-net --dns-forward 169.254.1.1 -- "$bash_bin" "$self" --inner "$resolv" "$(id -u)" "$(id -g)" "$@"
