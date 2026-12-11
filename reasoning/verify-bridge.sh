#!/usr/bin/env bash
# Five-step health check of the bridge to the working side. Exits non-zero on the first failure.
#
#   verify-bridge.sh [--no-wake] [--sync-timeout SEC] [--no-gpu]
#
#   1. TCP listeners on 127.0.0.1:$WORK_SSH_PORT (SSH) and :$CDP_PORT (CDP)
#   2. ssh working-side -> run-task.ps1 -Task chrome-status (chrome-start if CDP is down);
#      warns when the working side lets this key forward ports (no `restrict`)
#   3. curl /json/version through the tunnel
#   4. Mutagen round trip: reasoning -> working side, working -> reasoning side, delete -> working side,
#      in the paired project of the current directory (else REASONING_PROJECT from reasoning.env)
#   5. chrome-gpu: WebGL in the debug Chrome renders on the hardware GPU, not SwiftShader
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env
require_env WORK_ALIAS WORK_PWSH WORK_RUN_TASK

WAKE=1
GPU=1
SYNC_TIMEOUT=20
while (($#)); do
  case "$1" in
    --no-wake) WAKE=0; shift ;;
    --no-gpu) GPU=0; shift ;;
    --sync-timeout) SYNC_TIMEOUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,13s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done
[[ "$SYNC_TIMEOUT" =~ ^[0-9]+$ ]] || die "--sync-timeout must be a number of seconds."

WORK_TASK="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/work-task.sh"

# The project for step 4: the one this directory is in, else the default from reasoning.env.
if [[ -n "${LOCAL_OFFLOAD_PROJECT_DIR:-}" ]] || git rev-parse --show-toplevel >/dev/null 2>&1; then
  PROJECT_DIR="$(caller_project_dir)"
else
  PROJECT_DIR="${REASONING_PROJECT:-$(pwd -P)}"
fi
export LOCAL_OFFLOAD_PROJECT_DIR="$PROJECT_DIR"
started=$SECONDS

# ------------------------------------------------------------------ 1
echo "== 1/5 Tunnel listeners"
for port in "$WORK_SSH_PORT" "$CDP_PORT"; do
  if tcp_listening "$port"; then
    ok "127.0.0.1:$port is listening"
  else
    die "127.0.0.1:$port is not listening. Ask the user to double-click \"local-offload bridge\" on the Windows desktop (working\\start-bridge.cmd)."
  fi
done

# ------------------------------------------------------------------ 2
echo "== 2/5 ssh $WORK_ALIAS -> run-task.ps1"
if ! status="$("$WORK_TASK" chrome-status 2>&1 | tr -d '\r')"; then
  printf '%s\n' "$status" | tail -8 >&2
  die "run-task.ps1 -Task chrome-status failed (ssh $WORK_ALIAS)."
fi
if grep -q 'CDP *: healthy' <<<"$status"; then
  ok "chrome-status: debug Chrome is healthy"
elif ((WAKE)); then
  info "CDP not healthy; waking Chrome with chrome-start..."
  if ! out="$("$WORK_TASK" chrome-start 2>&1 | tr -d '\r')"; then
    printf '%s\n' "$out" | tail -15 >&2
    die "chrome-start failed. Is the Windows user logged in to the desktop?"
  fi
  ok "chrome-start: debug Chrome is up"
else
  die "Debug Chrome is not running (--no-wake given)."
fi
case "$(work_forwarding_state)" in
  restricted) ok "key restricted: the working side refuses port forwarding" ;;
  open) warn "The working side lets this host's key forward ports: its authorized_keys line has no \`restrict\`. The bridge works; tell the user to run setup-host.ps1 -AuthorizedKeyPath as in docs/setup-working-side.md section 1 (needs UAC)." ;;
  *) info "could not tell whether the key is restricted" ;;
esac

# ------------------------------------------------------------------ 3
echo "== 3/5 CDP /json/version"
if ! version="$(curl -sf -m 5 "http://127.0.0.1:$CDP_PORT/json/version")"; then
  die "http://127.0.0.1:$CDP_PORT/json/version did not answer."
fi
ok "Browser: $(jq -r '.Browser' <<<"$version" 2>/dev/null || grep -o '"Browser"[^,]*' <<<"$version")"

# ------------------------------------------------------------------ 4
echo "== 4/5 Mutagen sync ($PROJECT_DIR)"
[[ -d "$PROJECT_DIR" ]] || die "$PROJECT_DIR does not exist."
set +e; "$WORK_TASK" sync-status >/dev/null 2>&1; code=$?; set -e
((code != 4)) || die "$PROJECT_DIR is not a paired project. Run reasoning/pair.sh there, or run this from a paired project's folder."
((code == 0)) || die "The project's Mutagen session is not watching (sync-status exit $code). The bridge starts no project session: run reasoning/pair.sh --init in $PROJECT_DIR first."
token="$(date +%s)-$$-$RANDOM"
up=".local-offload-probe-up-$token.txt"
down=".local-offload-probe-down-$token.txt"
cleanup() {
  rm -f "$PROJECT_DIR/$up" "$PROJECT_DIR/$down"
}
trap cleanup EXIT

# One PowerShell call per check: poll on the working side instead of paying SSH per tick.
# Commands run in workingProjectPath, so relative names address the synced root.
work_wait() { # work_wait <present|absent> <file> [expected-content]
  local want="$1" file="$2" expect="${3:-}"
  local ps
  ps="\$deadline = (Get-Date).AddSeconds($SYNC_TIMEOUT)
while ((Get-Date) -lt \$deadline) {
  \$exists = Test-Path -LiteralPath '$file'
  if ('$want' -eq 'absent' -and -not \$exists) { Write-Output 'SYNC-OK'; exit 0 }
  if ('$want' -eq 'present' -and \$exists) {
    \$text = (Get-Content -Raw -LiteralPath '$file' -ErrorAction SilentlyContinue)
    if (\$null -ne \$text -and \$text.Trim() -eq '$expect') { Write-Output 'SYNC-OK'; exit 0 }
  }
  Start-Sleep -Milliseconds 250
}
Write-Output 'SYNC-TIMEOUT'; exit 3"
  local out
  out="$("$WORK_TASK" --cmd "$ps" 2>&1 | tr -d '\r')" || true
  grep -q '^SYNC-OK$' <<<"$out"
}

t0=$SECONDS
printf '%s\n' "$token" >"$PROJECT_DIR/$up"
work_wait present "$up" "$token" || die "Reasoning -> working side: $up did not arrive within ${SYNC_TIMEOUT}s. Check 'mutagen sync list' on the working side."
ok "Reasoning -> working side in ~$((SECONDS - t0))s"

t0=$SECONDS
"$WORK_TASK" --cmd "Set-Content -NoNewline -Encoding utf8NoBOM -LiteralPath '$down' -Value '$token'" >/dev/null 2>&1 \
  || die "Could not write $down on the working side."
deadline=$((SECONDS + SYNC_TIMEOUT))
until [[ -f "$PROJECT_DIR/$down" && "$(cat "$PROJECT_DIR/$down" 2>/dev/null)" == "$token" ]]; do
  ((SECONDS < deadline)) || die "Working -> reasoning side: $down did not arrive within ${SYNC_TIMEOUT}s."
  sleep 0.25
done
ok "Working -> reasoning side in ~$((SECONDS - t0))s"

t0=$SECONDS
cleanup
work_wait absent "$up" && work_wait absent "$down" \
  || die "Deleting the probes here did not propagate to the working side within ${SYNC_TIMEOUT}s."
ok "Deletes propagate in ~$((SECONDS - t0))s"

# ------------------------------------------------------------------ 5
echo "== 5/5 WebGL renderer (chrome-gpu)"
if ((GPU)); then
  set +e
  gpu="$("$WORK_TASK" chrome-gpu 2>&1 | tr -d '\r')"
  code=$?
  set -e
  renderer="$(sed -n 's/^Renderer *: //p' <<<"$gpu")"
  case "$code" in
    0) ok "Hardware GPU: $renderer" ;;
    2) die "Software rendering ($renderer). Run: work-task.sh chrome-restart; if it persists the Windows user is not at the desktop." ;;
    *) printf '%s\n' "$gpu" | tail -5 >&2
       die "chrome-gpu failed (exit $code). Is run-task.ps1 on the working side older than this checkout? Run work-task.sh self-update." ;;
  esac
else
  info "skipped (--no-gpu)"
fi

echo
ok "Bridge healthy ($((SECONDS - started))s)."
