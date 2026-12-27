#!/usr/bin/env bash
# Run a command inside a pasta network namespace: a separate network namespace whose
# connection tables (ss -tn, /proc/net/tcp) show only its own traffic, while outbound
# connections leave through the host network. Host loopback listeners (the bridge's
# 127.0.0.1:2222, 9222, 9876, 8790, ...) stay reachable on 127.0.0.1 inside the
# namespace (pasta forwards them with its default -T auto).
#
#   reasoning/pasta-netns.sh -- <command> [args...]
#
# Needs the pasta binary (passt package) and permission to create an unprivileged user
# namespace: on Ubuntu 24.04+ run reasoning/setup-pasta.sh as root once (it adds the
# AppArmor profile that allows pasta its user namespace).
#
# DNS: the host /etc/resolv.conf points at systemd-resolved on 127.0.0.53, which the
# namespace cannot reach. A per-namespace resolv.conf naming pasta's --dns-forward address
# is bind-mounted over /etc/resolv.conf in a private mount namespace.
#
# Env: LOCAL_OFFLOAD_PASTA_ACTIVE=1 is exported to the command; LOCAL_OFFLOAD_NO_PASTA=1
# is honoured by the callers (agent-session.sh, claude-relaunch.bash).
# Exit: the command's exit code; 127 when pasta or unshare is missing.
set -euo pipefail

if [[ "${1:-}" == --inner ]]; then
  # Inside pasta (root in the new user namespace): $2 = resolv.conf path, then command.
  resolv=$2
  shift 2
  export LOCAL_OFFLOAD_PASTA_ACTIVE=1
  # Inside the user namespace the user is uid 0; Claude Code's default temp dir /tmp/claude-0
  # can belong to host root and appear as an unmapped uid, so give it a directory under the
  # home folder instead (owned by the user, seen as 0 in the namespace).
  export CLAUDE_CODE_TMPDIR="${XDG_CACHE_HOME:-$HOME/.cache}/local-offload/claude-tmp"
  mkdir -p "$CLAUDE_CODE_TMPDIR" 2>/dev/null && chmod 700 "$CLAUDE_CODE_TMPDIR" 2>/dev/null || true
  # shellcheck disable=SC2016  # expanded by the inner sh, not here
  exec unshare --mount --propagation private sh -c '
    mount --bind "$1" /etc/resolv.conf 2>/dev/null || echo "local-offload: cannot bind $1 over /etc/resolv.conf; DNS may fail" >&2
    shift
    exec "$@"
  ' pasta-netns "$resolv" "$@"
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

# Run the inner phase through bash with an absolute path: $0 may be relative, and some
# environments (CI workspaces on noexec mounts, for one) cannot exec the script directly.
bash_bin=$(command -v bash || echo /bin/bash)
self=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)
self=${self:-${BASH_SOURCE[0]}}
exec pasta --config-net --dns-forward 169.254.1.1 -- "$bash_bin" "$self" --inner "$resolv" "$@"
