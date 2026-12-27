#!/usr/bin/env bash
# Restart the working side's bridge so it runs the code self-update fetched, and wait until
# it is back. self-update.sh runs it with --if-stale; nothing else needs to.
#
#   reasoning/bridge-restart.sh [--if-stale] [--timeout <seconds>] [--via <port>]
#
# The working side restarts in its desktop session (run-task.ps1 -Task bridge-restart starts
# the scheduled task LocalOffload-BridgeRestart): it opens a rescue tunnel (SSH only, on the
# rescue port, closes by itself after 10 minutes), stops the bridge and starts it again.
# Project sync and the debug Chrome keep running. This script follows the restart through
# the main tunnel, or through the rescue tunnel while the main one is down; once the main
# tunnel answers with the restart done, it ends the rescue tunnel.
# --if-stale: restart only when the bridge runs older code than the working side's checkout.
# --via <port>: send the request through that port, such as a rescue tunnel still open after
# a failed restart (the main tunnel is down then); the restart opens a new rescue tunnel.
# Results: BRIDGE= current | restarted | stale (the rescue tunnel could not open, so the
# bridge was left running as it was) | failed. After a failure the rescue tunnel stays
# open (RESCUE_PORT=): LOCAL_OFFLOAD_SSH_PORT=<port> work-task.sh bridge-restart-status -Lines 80
# Exit: 0 current or restarted; 1 stale or failed (failed: the bridge may be down; read the
# log above).
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"
load_env
require_env WORK_ALIAS

WORK="${LOCAL_OFFLOAD_WORK_TASK:-$HERE/work-task.sh}"
if_stale=0
via=""
timeout_sec=180
poll_sec="${LOCAL_OFFLOAD_POLL_SEC:-3}"
while (($#)); do
  case "$1" in
    --if-stale) if_stale=1; shift ;;
    --via)
      [[ "${2:-}" =~ ^[0-9]{1,5}$ ]] || die "--via takes a port"
      via="$2"
      shift 2
      ;;
    --timeout)
      [[ "${2:-}" =~ ^[1-9][0-9]{0,3}$ ]] || die "--timeout takes 1-9999 seconds"
      timeout_sec="$2"
      shift 2
      ;;
    -h|--help) sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

# The value of KEY= in the text $2 (last match).

# One call to the working side, bounded: a dead tunnel must not hang this script.
# $1: the port to reach it on (empty: the alias's, the main tunnel).
ask() {
  local port="$1"; shift
  if [[ -n "$port" ]]; then
    LOCAL_OFFLOAD_SSH_PORT="$port" timeout 30 "$WORK" "$@" 2>&1
  else
    WORK_SSH_MUX=0 timeout 30 "$WORK" "$@" 2>&1
  fi
}

# The rescue tunnel's remote command runs on this host and ends when this file appears. Not by
# PID: this script may run in a session's PID namespace. An older working side starts a sleep
# named local-offload-rescue instead.
end_rescue() {
  { mkdir -p "$HOME/.cache/local-offload" && : >"$HOME/.cache/local-offload/rescue-end"; } 2>/dev/null || true
  pkill -f '^local-offload-rescue( |$)' 2>/dev/null || true
}

args=(bridge-restart)
((if_stale)) && args+=(-IfStale)
rc=0
out="$(ask "$via" "${args[@]}")" || rc=$?
printf '%s\n' "$out" >&2
case "$(value_of BRIDGE_RESTART "$out")" in
  not-needed) echo "BRIDGE=current"; exit 0 ;;
  started) ;;
  *)
    if ((rc == 1)) && grep -q '未知任务' <<<"$out"; then
      err "the working side does not know bridge-restart (protocol < 5): update it first (self-update.sh)"
    fi
    echo "BRIDGE=failed"
    exit 1
    ;;
esac
rescue="$(value_of RESCUE_PORT "$out")"
[[ "$rescue" =~ ^[0-9]+$ ]] || die "the working side gave no RESCUE_PORT"
info "the working side is restarting the bridge (rescue tunnel on port $rescue)"
# The multiplexing master runs over the main tunnel, which is about to drop: a master left
# holding a dead connection would stall the next calls.
mapfile -t mux_path < <(mux_path_opts)
ssh -O exit "${mux_path[@]}" "$WORK_ALIAS" >/dev/null 2>&1 || true

deadline=$((SECONDS + timeout_sec))
seen_down=0
while ((SECONDS < deadline)); do
  sleep "$poll_sec"
  if out="$(ask "" bridge-restart-status -Lines 1)"; then
    status="$(value_of STATUS "$out")"
    if [[ "$status" == "done" ]]; then
      if [[ "$(value_of OK "$out")" == True ]]; then
        end_rescue
        ok "the bridge restarted; the main tunnel answers"
        echo "BRIDGE=restarted"
        exit 0
      fi
      break
    fi
    if [[ "$status" == rescue-failed ]]; then
      printf '%s\n' "$out" >&2
      err "the working side could not open the rescue tunnel, so it did not restart the bridge (still up, older code)"
      echo "BRIDGE=stale"
      exit 1
    fi
    continue
  fi
  seen_down=1
  # The main tunnel is down: is the restart over (and failed)?
  if out="$(ask "$rescue" bridge-restart-status -Lines 1)"; then
    status="$(value_of STATUS "$out")"
    [[ "$status" == "done" && "$(value_of OK "$out")" != True ]] && break
  fi
done

err "the bridge restart did not complete (main tunnel $( ((seen_down)) && echo 'down at least once' || echo 'never went down'))"
for port in "" "$rescue"; do
  if out="$(ask "$port" bridge-restart-status -Lines 60)"; then
    printf '%s\n' "$out" >&2
    break
  fi
done
echo "BRIDGE=failed"
echo "RESCUE_PORT=$rescue"
exit 1
