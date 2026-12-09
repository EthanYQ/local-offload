#!/usr/bin/env bash
# Read-only status probe of the reasoning side (Linux). Changes nothing.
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
add role info "reasoning side ($(uname -sm), user $(id -un), repo $REPO)"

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
for name in WORK_USER WORK_PWSH WORK_RUN_TASK; do
  [[ -n "${!name:-}" ]] || env_missing+=("$name")
done
if [[ ! -f "$LOCAL_OFFLOAD_ENV" ]]; then
  add env fail "$LOCAL_OFFLOAD_ENV missing" "get the values from the working side (working/handoff.ps1), then reasoning/setup-ssh-alias.sh"
elif ((${#env_missing[@]})); then
  add env fail "missing ${env_missing[*]} in $LOCAL_OFFLOAD_ENV" "reasoning/setup-ssh-alias.sh --<flag> <value> (see working/handoff.ps1 -Format args)"
else
  add env ok "$WORK_USER@$WORK_ALIAS"
fi

# The project checked below: the one this directory is in, else the default from reasoning.env.
if [[ -n "${LOCAL_OFFLOAD_PROJECT_DIR:-}" ]] || git rev-parse --show-toplevel >/dev/null 2>&1; then
  PROJECT_DIR="$(caller_project_dir)"
else
  PROJECT_DIR="${REASONING_PROJECT:-}"
fi
if [[ -n "$PROJECT_DIR" && -d "$PROJECT_DIR" ]]; then add project info "$PROJECT_DIR"
elif [[ -n "$PROJECT_DIR" ]]; then add project fail "$PROJECT_DIR does not exist" "run this from a project folder, or fix REASONING_PROJECT in $LOCAL_OFFLOAD_ENV"
else add project skip "not in a project folder"; fi

if grep -qxF "# >>> local-offload $WORK_ALIAS >>>" "${SSH_CONFIG:-$HOME/.ssh/config}" 2>/dev/null; then
  add ssh-alias ok "Host $WORK_ALIAS block in ${SSH_CONFIG:-$HOME/.ssh/config}"
else
  add ssh-alias fail "no managed Host $WORK_ALIAS block" "reasoning/setup-ssh-alias.sh --yes"
fi

# ------------------------------------------------------------------ bridge
tunnel=1
for pair in "ssh:$WORK_SSH_PORT" "cdp:$CDP_PORT"; do
  if tcp_listening "${pair#*:}"; then
    add "listen-${pair%%:*}" ok "127.0.0.1:${pair#*:}"
  else
    tunnel=0
    add "listen-${pair%%:*}" fail "nothing listens on 127.0.0.1:${pair#*:}" "ask the user to double-click \"local-offload bridge\" on the Windows desktop (working\\start-bridge.cmd)"
  fi
done

if ((tunnel)) && [[ -n "${WORK_RUN_TASK:-}" ]] && grep -qxF "# >>> local-offload $WORK_ALIAS >>>" "${SSH_CONFIG:-$HOME/.ssh/config}" 2>/dev/null; then
  # One call proves key auth, the pwsh path and run-task.ps1.
  ssh_opts=()
  [[ "${SSH_CONFIG:-$HOME/.ssh/config}" == "$HOME/.ssh/config" ]] || ssh_opts=(-F "$SSH_CONFIG")
  # It runs in the working-side project directory, so plain `git` reads the project repo.
  # It also reports whether that checkout is the installed skill (%USERPROFILE%\.claude\skills\local-offload).
  checkout="${WORK_RUN_TASK%\\*\\run-task.ps1}"
  ps="$(cat <<'PS'
"PROJ_HEAD=$(git rev-parse -q --verify HEAD 2>$null)"
"PROJ_EOL=$(git config --get core.autocrlf 2>$null)"
$skill = Join-Path $HOME '.claude\skills\local-offload'
$item = Get-Item -LiteralPath $skill -ErrorAction Ignore
"SKILL_HOME=$skill"
if (-not $item -or -not (Test-Path -LiteralPath (Join-Path $skill 'SKILL.md'))) { 'SKILL_SAME=missing' }
else {
    $resolved = if ($item.Target) { [string]@($item.Target)[0] } else { $skill }
    "SKILL_SAME=$([IO.Path]::GetFullPath($resolved).TrimEnd('\') -ieq [IO.Path]::GetFullPath('@CHECKOUT@').TrimEnd('\'))"
}
'run-task-ok'
PS
)"
  b64="$(printf '%s' "${ps//@CHECKOUT@/$checkout}" | base64 -w0)"
  path_args=()
  [[ -n "$PROJECT_DIR" ]] && path_args=(-ReasoningPathB64 "$(b64url "$PROJECT_DIR")")
  out="$(timeout 30 ssh "${ssh_opts[@]}" -n "$WORK_ALIAS" "$(work_run_task_cmdline -CommandBase64 "$b64" -NoFlush "${path_args[@]}")" 2>&1 | tr -d '\r')"
  if grep -q '^run-task-ok$' <<<"$out"; then
    add working-ssh ok "ssh $WORK_ALIAS -> run-task.ps1"
    # The two sides must speak the same protocol (the PROTOCOL file); commits may differ.
    my_rev="$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo '?')"
    my_protocol="$(local_protocol)"
    vout="$(timeout 30 ssh "${ssh_opts[@]}" -n "$WORK_ALIAS" "$(work_run_task_cmdline -Task __version__)" 2>&1)"
    vcode=$?
    vout="$(tr -d '\r' <<<"$vout")"
    work_protocol="$(sed -n 's/^PROTOCOL=\([0-9][0-9]*\)$/\1/p' <<<"$vout" | head -1)"
    work_rev="$(sed -n 's/^REV=//p' <<<"$vout" | head -1)"
    if [[ -n "$work_protocol" ]]; then
      detail="reasoning side $my_protocol ($my_rev), working side $work_protocol (${work_rev:-?})"
      if ((work_protocol == my_protocol)); then add protocol ok "$my_protocol; reasoning side at $my_rev, working side at ${work_rev:-?}"
      elif ((work_protocol < my_protocol)); then add protocol fail "$detail" "\$WORK self-update"
      else add protocol fail "$detail" "git -C ~/.claude/skills/local-offload pull --ff-only"; fi
    elif ((vcode == 1)) && grep -qE '未知任务|[Uu]nknown' <<<"$vout"; then
      add protocol warn "the working side does not know __version__: protocol 0, this side is $my_protocol" "\$WORK self-update"
    else
      add protocol warn "could not read the working side's protocol: $(tail -1 <<<"$vout")" "reasoning/work-task.sh --list"
    fi
    skill_home="$(sed -n 's/^SKILL_HOME=//p' <<<"$out" | head -1)"
    case "$(sed -n 's/^SKILL_SAME=//p' <<<"$out" | head -1)" in
      True) add working-skill ok "the bridge runs from the installed skill $skill_home" ;;
      False) add working-skill warn "the bridge runs from $checkout, not from the installed skill $skill_home" "on the working side: README 'Moving the working-side checkout'" ;;
      missing) add working-skill warn "skill not installed at $skill_home on the working side; the bridge runs from $checkout" "on the working side: git clone <repo-url> into it, then README 'Moving the working-side checkout'" ;;
    esac
    # The project's two git repositories (Mutagen syncs files, not .git).
    proj_head="$(sed -n 's/^PROJ_HEAD=//p' <<<"$out" | head -1)"
    proj_eol="$(sed -n 's/^PROJ_EOL=//p' <<<"$out" | head -1)"
    if grep -q '^UNPAIRED=' <<<"$out"; then
      add paired warn "$PROJECT_DIR is not paired with a working-side folder" "reasoning/pair.sh --status (in that folder), see references/projects.md"
    elif [[ -n "$PROJECT_DIR" ]] && git -C "$PROJECT_DIR" rev-parse -q --verify HEAD >/dev/null 2>&1; then
      add paired ok "$PROJECT_DIR"
      r_head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
      r_eol="$(git -C "$PROJECT_DIR" config --get core.autocrlf || true)"
      if [[ -z "$proj_head" ]]; then add git warn "the working-side project is not a git repository (or has no commits)" "clone it there, see references/projects.md"
      elif [[ "$proj_head" == "$r_head" ]]; then add git ok "both project repositories at ${r_head:0:12}"
      else add git warn "project repositories differ: reasoning ${r_head:0:12}, working ${proj_head:0:12}" "reasoning/git-align.sh"; fi
      if [[ -n "$proj_head" && ( "$proj_eol" != input || "$r_eol" != input ) ]]; then
        add git-eol warn "core.autocrlf: reasoning '${r_eol:-unset}', working '${proj_eol:-unset}'; checkouts can differ in line endings" "reasoning/git-align.sh --eol"
      fi
    fi
  elif grep -qiE 'permission denied|publickey' <<<"$out"; then
    add working-ssh fail "key not authorized on the working side" "on the working side: phase 4 of references/deploy-working.md, or reasoning/setup-ssh-alias.sh (prints the command)"
  else
    add working-ssh fail "$(tail -1 <<<"$out")" "check WORK_PWSH / WORK_RUN_TASK in $LOCAL_OFFLOAD_ENV"
  fi
else
  add working-ssh skip "needs the tunnel, reasoning.env and the ssh alias"
fi

if ((tunnel)) && version="$(curl -sf -m 5 "http://127.0.0.1:$CDP_PORT/json/version")"; then
  add cdp ok "$(jq -r .Browser <<<"$version" 2>/dev/null)"
elif ((tunnel)); then
  add cdp info "Chrome not running; reasoning/chrome-ready.sh starts it when the browser is needed"
else
  add cdp skip "tunnel down"
fi

# ------------------------------------------------------------------ browser MCP
if command -v chrome-devtools-mcp >/dev/null 2>&1; then
  add mcp-bin ok "$(command -v chrome-devtools-mcp) $(chrome-devtools-mcp --version 2>/dev/null)"
else
  add mcp-bin fail "chrome-devtools-mcp not installed" "reasoning/setup-claude.sh"
fi
mcp_args="$(jq -r '.mcpServers["chrome-devtools"].args // [] | join(" ")' "$HOME/.claude.json" 2>/dev/null)"
if [[ "$mcp_args" == *"127.0.0.1:$CDP_PORT"* ]]; then
  add mcp ok "chrome-devtools (user scope) -> 127.0.0.1:$CDP_PORT"
else
  add mcp fail "chrome-devtools MCP not registered at user scope" "reasoning/setup-claude.sh, then restart Claude Code"
fi

# ------------------------------------------------------------------ hooks
# The entries setup-claude.sh writes: marked " #local-offload", pointing at the installed skill.
missing_hooks=()
for entry in PreToolUse:guard-bash.sh PreToolUse:guard-chrome.sh SessionStart:session-start.sh; do
  if ! jq -e --arg e "${entry%%:*}" --arg s "/.claude/skills/local-offload/reasoning/hooks/${entry#*:}" \
      'any(.hooks[$e][]?.hooks[]?.command // ""; contains($s) and endswith(" #local-offload"))' \
      "$HOME/.claude/settings.json" >/dev/null 2>&1; then
    missing_hooks+=("${entry#*:}")
  fi
done
if ((${#missing_hooks[@]} == 0)); then
  add hooks ok "guard-bash, guard-chrome, session-start in ~/.claude/settings.json"
else
  add hooks warn "not installed: ${missing_hooks[*]%.sh}" "reasoning/setup-claude.sh, then restart Claude Code"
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
