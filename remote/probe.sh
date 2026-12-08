#!/usr/bin/env bash
# Read-only status probe of the remote (Linux) side. Changes nothing.
#
#   probe.sh [--json]
#
# One line per check: [ OK ] / [FAIL] / [WARN] / [ -- ] (skipped) / [INFO], with a
# "fix:" line under failures. --json prints the same as a JSON array (needs jq).
# Exit code: 0 when no check failed, 1 otherwise. Takes ~5 s when the tunnel is up.
set -uo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env
augment_path

JSON=0
case "${1:-}" in
  --json) JSON=1 ;;
  -h|--help) sed -n '2,8s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
  "") ;;
  *) die "Unknown argument: $1" ;;
esac

HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
REPO="$(dirname "$HERE")"
SKILL_DIR="$HOME/.claude/skills/local-offload"
ids=() statuses=() details=() fixes=()
add() { ids+=("$1"); statuses+=("$2"); details+=("${3:-}"); fixes+=("${4:-}"); }

# ------------------------------------------------------------------ this host
add role info "remote ($(uname -sm), user $(id -un), repo $REPO)"

if [[ -f "$SKILL_DIR/SKILL.md" ]]; then
  if [[ "$(readlink -f "$SKILL_DIR")" == "$REPO" ]]; then
    add skill ok "$SKILL_DIR at $(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo '?')"
  else
    add skill info "running from $REPO; the installed copy is $SKILL_DIR at $(git -C "$SKILL_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')"
  fi
else
  add skill fail "not installed at $SKILL_DIR" "git clone <repo-url> $SKILL_DIR"
fi

missing=()
for c in git jq curl ss node npm; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
node_major="$(node --version 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/')"
if ((${#missing[@]} == 0)) && [[ "${node_major:-0}" -ge 20 ]]; then
  add tools ok "git jq curl ss npm, node $(node --version)"
else
  add tools fail "missing: ${missing[*]:-}${node_major:+ (node major $node_major, need >= 20)}" \
    "ask the user, then install, e.g. apt-get install -y git jq curl iproute2 nodejs npm"
fi

if v="$(claude --version 2>/dev/null | head -1)" && [[ -n "$v" ]]; then
  add claude ok "$v ($(command -v claude))"
else
  add claude fail "Claude Code not installed" "ask the user, then: curl -fsSL https://claude.ai/install.sh | bash"
fi

env_missing=()
for name in WIN_USER WIN_PWSH WIN_RUN_TASK REMOTE_PROJECT WIN_PROJECT; do
  [[ -n "${!name:-}" ]] || env_missing+=("$name")
done
if [[ ! -f "$LOCAL_OFFLOAD_ENV" ]]; then
  add env fail "$LOCAL_OFFLOAD_ENV missing" "get the values from the Windows side (local/handoff.ps1), then remote/setup-ssh-alias.sh"
elif ((${#env_missing[@]})); then
  add env fail "missing ${env_missing[*]} in $LOCAL_OFFLOAD_ENV" "remote/setup-ssh-alias.sh --<flag> <value> (see local/handoff.ps1 -Format args)"
else
  add env ok "$WIN_USER@$WIN_ALIAS, project $REMOTE_PROJECT"
fi

if [[ -n "${REMOTE_PROJECT:-}" ]]; then
  if [[ -d "$REMOTE_PROJECT" ]]; then add project ok "$REMOTE_PROJECT"
  else add project fail "$REMOTE_PROJECT does not exist" "start-bridge.ps1 on Windows creates it when it starts Mutagen"; fi
else
  add project skip "needs REMOTE_PROJECT"
fi

if grep -qxF "# >>> local-offload $WIN_ALIAS >>>" "${SSH_CONFIG:-$HOME/.ssh/config}" 2>/dev/null; then
  add ssh-alias ok "Host $WIN_ALIAS block in ${SSH_CONFIG:-$HOME/.ssh/config}"
else
  add ssh-alias fail "no managed Host $WIN_ALIAS block" "remote/setup-ssh-alias.sh --yes"
fi

# ------------------------------------------------------------------ bridge
tunnel=1
for pair in "ssh:$WIN_SSH_PORT" "cdp:$CDP_PORT"; do
  if tcp_listening "${pair#*:}"; then
    add "listen-${pair%%:*}" ok "127.0.0.1:${pair#*:}"
  else
    tunnel=0
    add "listen-${pair%%:*}" fail "nothing listens on 127.0.0.1:${pair#*:}" "ask the user to double-click \"local-offload bridge\" on the Windows desktop (local\\start-bridge.cmd)"
  fi
done

if ((tunnel)) && [[ -n "${WIN_RUN_TASK:-}" ]] && grep -qxF "# >>> local-offload $WIN_ALIAS >>>" "${SSH_CONFIG:-$HOME/.ssh/config}" 2>/dev/null; then
  # One call proves key auth, the pwsh path and run-task.ps1, and reads the Windows checkout's revision.
  ssh_opts=()
  [[ "${SSH_CONFIG:-$HOME/.ssh/config}" == "$HOME/.ssh/config" ]] || ssh_opts=(-F "$SSH_CONFIG")
  b64="$(printf "git -C '%s' rev-parse --short HEAD 2>\$null; 'run-task-ok'" "${WIN_RUN_TASK%\\local\\run-task.ps1}" | base64 -w0)"
  out="$(timeout 30 ssh "${ssh_opts[@]}" -n "$WIN_ALIAS" "$(win_run_task_cmdline -CommandBase64 "$b64")" 2>&1 | tr -d '\r')"
  if grep -q '^run-task-ok$' <<<"$out"; then
    add win-ssh ok "ssh $WIN_ALIAS -> run-task.ps1"
    win_rev="$(grep -E '^[0-9a-f]{7,}$' <<<"$out" | head -1)"
    my_rev="$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null)"
    if [[ -z "$win_rev" ]]; then add versions warn "Windows checkout revision unknown (not a git checkout?)"
    elif [[ "$win_rev" == "$my_rev" ]]; then add versions ok "both sides at $my_rev"
    else add versions warn "remote at $my_rev, Windows at $win_rev" "git pull --ff-only on the side that is behind"; fi
  elif grep -qiE 'permission denied|publickey' <<<"$out"; then
    add win-ssh fail "key not authorized on Windows" "Windows side: phase L4 of references/deploy-local.md, or remote/setup-ssh-alias.sh (prints the command)"
  else
    add win-ssh fail "$(tail -1 <<<"$out")" "check WIN_PWSH / WIN_RUN_TASK in $LOCAL_OFFLOAD_ENV"
  fi
else
  add win-ssh skip "needs the tunnel, remote.env and the ssh alias"
fi

if ((tunnel)) && version="$(curl -sf -m 5 "http://127.0.0.1:$CDP_PORT/json/version")"; then
  add cdp ok "$(jq -r .Browser <<<"$version" 2>/dev/null)"
elif ((tunnel)); then
  add cdp info "Chrome not running; remote/chrome-ready.sh starts it when the browser is needed"
else
  add cdp skip "tunnel down"
fi

# ------------------------------------------------------------------ browser MCP
if command -v chrome-devtools-mcp >/dev/null 2>&1; then
  add mcp-bin ok "$(command -v chrome-devtools-mcp) $(chrome-devtools-mcp --version 2>/dev/null)"
else
  add mcp-bin fail "chrome-devtools-mcp not installed" "remote/setup-mcp.sh"
fi
mcp_args="$(jq -r '.mcpServers["chrome-devtools"].args // [] | join(" ")' "$HOME/.claude.json" 2>/dev/null)"
if [[ "$mcp_args" == *"127.0.0.1:$CDP_PORT"* ]]; then
  add mcp ok "chrome-devtools (user scope) -> 127.0.0.1:$CDP_PORT"
else
  add mcp fail "chrome-devtools MCP not registered at user scope" "remote/setup-mcp.sh, then restart Claude Code"
fi

# ------------------------------------------------------------------ output
failed=0
for s in "${statuses[@]}"; do [[ "$s" == fail ]] && failed=$((failed + 1)); done
if ((JSON)); then
  for i in "${!ids[@]}"; do
    jq -cn --arg id "${ids[$i]}" --arg status "${statuses[$i]}" --arg detail "${details[$i]}" --arg fix "${fixes[$i]}" \
      '{id: $id, status: $status, detail: $detail, fix: $fix}'
  done | jq -s .
else
  for i in "${!ids[@]}"; do
    case "${statuses[$i]}" in
      ok) label="[ OK ]" ;; fail) label="[FAIL]" ;; warn) label="[WARN]" ;; skip) label="[ -- ]" ;; *) label="[INFO]" ;;
    esac
    printf '%s %-14s %s\n' "$label" "${ids[$i]}" "${details[$i]}"
    [[ -n "${fixes[$i]}" && "${statuses[$i]}" =~ ^(fail|warn)$ ]] && printf '       fix: %s\n' "${fixes[$i]}"
  done
  echo
  if ((failed)); then echo "$failed check(s) failed."; else echo "All checks passed."; fi
fi
((failed == 0))
