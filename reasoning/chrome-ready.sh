#!/usr/bin/env bash
# Make sure the GPU debug Chrome on the working side answers CDP before the browser MCP is used.
#
#   chrome-ready.sh [--timeout SEC]
#
# Already up: returns in milliseconds (one curl through the tunnel, no SSH).
# Not up: runs `work-task.sh chrome-start` (Chrome opens in the Windows desktop session)
# and waits until /json/version answers. The timeout covers chrome-start and the wait
# together. Exit 0 ready, 1 not ready, 3 tunnel down
# (only the Windows user can fix that: double-click "local-offload bridge").
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env

TIMEOUT=30
while (($#)); do
  case "$1" in
    --timeout) TIMEOUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,10s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

cdp_up() { curl -sf -m 3 "http://127.0.0.1:$CDP_PORT/json/version" >/dev/null 2>&1; }

if cdp_up; then ok "Chrome CDP ready on 127.0.0.1:$CDP_PORT"; exit 0; fi

if ! tcp_listening "$WORK_SSH_PORT"; then
  err "Tunnel is down (nothing on 127.0.0.1:$WORK_SSH_PORT)."
  err "Ask the user to double-click \"local-offload bridge\" on the Windows desktop (working\\start-bridge.cmd)."
  exit 3
fi

deadline=$((SECONDS + TIMEOUT))
info "Chrome not running; starting it on the working side..."
timeout "$TIMEOUT" "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/work-task.sh" chrome-start || true

until cdp_up; do
  ((SECONDS < deadline)) || die "Chrome did not answer on 127.0.0.1:$CDP_PORT within ${TIMEOUT}s. Is the Windows user logged in at the desktop? See: work-task.sh chrome-status"
  sleep 1
done
ok "Chrome CDP ready on 127.0.0.1:$CDP_PORT"
