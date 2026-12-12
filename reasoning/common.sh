# shellcheck shell=bash
# Shared helpers for reasoning/*.sh. Source this file; do not execute it.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "common.sh is a library: source it from the other reasoning/*.sh scripts." >&2
  exit 2
fi
#
# Machine-specific values live in $LOCAL_OFFLOAD_ENV
# (default ~/.config/local-offload/reasoning.env), written by setup-ssh-alias.sh.
# That file is outside the repo, so nothing private is ever committed.

LOCAL_OFFLOAD_ENV="${LOCAL_OFFLOAD_ENV:-$HOME/.config/local-offload/reasoning.env}"

# Defaults; reasoning.env and the caller's environment override them.
: "${WORK_ALIAS:=working-side}"
: "${WORK_SSH_PORT:=2222}"
: "${CDP_PORT:=9222}"
: "${DEV_SERVER_PORT:=5173}"
: "${WORK_PWSH:=pwsh.exe}"
: "${WORK_RUN_TASK:=}"
: "${REASONING_PROJECT:=}"
: "${WORK_PROJECT:=}"
: "${REASONING_DEV_ROOT:=}"  # parent folder of the reasoning-side projects (SessionStart hook)

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_OK=$'\e[32m' C_ERR=$'\e[31m' C_WARN=$'\e[33m' C_DIM=$'\e[2m' C_OFF=$'\e[0m'
else
  C_OK='' C_ERR='' C_WARN='' C_DIM='' C_OFF=''
fi

ok()   { printf '%s[ OK ]%s %s\n' "$C_OK" "$C_OFF" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_WARN" "$C_OFF" "$*" >&2; }
err()  { printf '%s[FAIL]%s %s\n' "$C_ERR" "$C_OFF" "$*" >&2; }
info() { printf '%s[....]%s %s\n' "$C_DIM" "$C_OFF" "$*"; }
die()  { err "$*"; exit 1; }

# Before the working/reasoning rename the file was remote.env with WIN_* / REMOTE_PROJECT
# names. It is still read (under the new names) until setup-ssh-alias.sh or
# reasoning/migrate-names.sh writes reasoning.env.
LOCAL_OFFLOAD_LEGACY_ENV="$(dirname "$LOCAL_OFFLOAD_ENV")/remote.env"

load_env() {
  if [[ -f "$LOCAL_OFFLOAD_ENV" ]]; then
    # Only KEY=VALUE lines written by setup-ssh-alias.sh (values are %q-quoted).
    # shellcheck disable=SC1090
    source "$LOCAL_OFFLOAD_ENV"
  elif [[ -f "$LOCAL_OFFLOAD_LEGACY_ENV" ]]; then
    # shellcheck disable=SC1090
    source "$LOCAL_OFFLOAD_LEGACY_ENV"
    WORK_ALIAS="${WIN_ALIAS:-$WORK_ALIAS}"
    WORK_USER="${WIN_USER:-${WORK_USER:-}}"
    WORK_SSH_PORT="${WIN_SSH_PORT:-$WORK_SSH_PORT}"
    WORK_PWSH="${WIN_PWSH:-$WORK_PWSH}"
    WORK_RUN_TASK="${WIN_RUN_TASK:-$WORK_RUN_TASK}"
    WORK_PROJECT="${WIN_PROJECT:-$WORK_PROJECT}"
    REASONING_PROJECT="${REMOTE_PROJECT:-$REASONING_PROJECT}"
  fi
}

require_env() {
  local missing=()
  local name
  for name in "$@"; do
    [[ -n "${!name:-}" ]] || missing+=("$name")
  done
  if ((${#missing[@]})); then
    die "Missing ${missing[*]} in $LOCAL_OFFLOAD_ENV. Run reasoning/setup-ssh-alias.sh first."
  fi
}

# value_of KEY TEXT: the last KEY=value of TEXT (the KEY=value results the scripts print),
# without a carriage return the working side may add.
value_of() { sed -n "s/^$1=//p" <<<"$2" | tr -d '\r' | tail -n 1; }

# base64url (no padding) of a string: how run-task.ps1 takes paths and URLs, since
# cmd.exe on the working side passes these characters through untouched.
b64url() { printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }

# The protocol number of this checkout (the file PROTOCOL at the repository root), 0 when
# missing. The working side reports its own with `run-task.ps1 -Task __version__`.
local_protocol() {
  local file value
  file="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../PROTOCOL"
  value="$(tr -d '[:space:]' <"$file" 2>/dev/null)"
  [[ "$value" =~ ^[0-9]+$ ]] && printf '%s' "$value" || printf '0'
}

# The reasoning-side project directory the caller works in: $LOCAL_OFFLOAD_PROJECT_DIR,
# else the git top level of $PWD, else $PWD. The working side maps it to a paired project.
caller_project_dir() {
  local dir="${LOCAL_OFFLOAD_PROJECT_DIR:-}"
  [[ -n "$dir" ]] || dir="$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)"
  (cd "$dir" 2>/dev/null && pwd -P) || printf '%s' "$dir"
}

# The paired-projects cache: one line per paired project, "<reasoning path><TAB><name>",
# written by pair.sh from `work-task.sh projects`. A convenience for the SessionStart hook,
# not a health check: a missing or stale file means "unknown".
paired_cache_file() { printf '%s' "$HOME/.cache/local-offload/paired-projects"; }

# Quote a Windows path for cmd.exe (the default OpenSSH shell on Windows).
work_quote() { printf '"%s"' "$1"; }

# Build the command line that runs run-task.ps1 on the working side.
# Arguments after the first are appended verbatim and must be shell-safe tokens.
work_run_task_cmdline() {
  local line
  line="$(work_quote "$WORK_PWSH") -NoProfile -NonInteractive -File $(work_quote "$WORK_RUN_TASK")"
  local arg
  for arg in "$@"; do line+=" $arg"; done
  printf '%s' "$line"
}

# Start a background SSH master for $WORK_ALIAS if none is running, so each call
# skips TCP + key exchange + Windows logon. Its stdio goes to /dev/null: a master
# that inherited a caller's pipe would keep `$(...)` waiting. WORK_SSH_MUX=0 disables.
# LOCAL_OFFLOAD_SSH_PORT reaches the working side on another port than the alias's, such as
# the rescue tunnel's while the bridge restarts (reasoning/bridge-restart.sh); it never
# multiplexes, so the main tunnel's master connection is left alone.
ssh_mux_ensure() {
  [[ "${WORK_SSH_MUX:-1}" == 1 && -z "${LOCAL_OFFLOAD_SSH_PORT:-}" ]] || return 0
  ssh -O check "$WORK_ALIAS" >/dev/null 2>&1 && return 0
  ssh -f -N -M -o ControlPersist=30m "$WORK_ALIAS" </dev/null >/dev/null 2>&1 || true
}

# ssh options for a call to $WORK_ALIAS (empty, or disables multiplexing).
work_ssh_opts() {
  if [[ -n "${LOCAL_OFFLOAD_SSH_PORT:-}" ]]; then
    printf '%s\n' -o ControlPath=none -p "$LOCAL_OFFLOAD_SSH_PORT"
  elif [[ "${WORK_SSH_MUX:-1}" != 1 ]]; then
    printf '%s\n' -o ControlPath=none
  fi
}

# Whether the working side lets this host's key forward ports: asks its sshd for a
# direct-tcpip channel to its own port 22 (no new listener, nothing started). Prints
# restricted (refused: authorized_keys has `restrict`), open (the sshd banner came back) or
# unknown. Own connection: a multiplexing master started here would keep `$(...)` waiting.
work_forwarding_state() {
  local out
  out="$(timeout 15 ssh -o ControlPath=none -o ControlMaster=no -o ConnectTimeout=10 \
    -W 127.0.0.1:22 "$WORK_ALIAS" </dev/null 2>&1 | head -c 512 | tr -d '\0\r')" || true
  if grep -q '^SSH-' <<<"$out"; then
    echo open
  elif grep -qi 'administratively prohibited' <<<"$out"; then
    echo restricted
  else
    echo unknown
  fi
}

tcp_listening() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -Hltn "sport = :$port" 2>/dev/null | grep -q .
  else
    (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null
  fi
}

# Non-interactive `ssh host cmd` sessions skip ~/.bashrc, so tools installed per user
# (the Claude Code native installer, npm -g with a user prefix, nvm) are not on PATH.
augment_path() {
  local dir
  for dir in "$HOME/.local/bin" "$HOME/.npm-global/bin" "$HOME/bin"; do
    [[ -d "$dir" && ":$PATH:" != *":$dir:"* ]] && PATH="$dir:$PATH"
  done
  if ! command -v node >/dev/null 2>&1 && [[ -d "$HOME/.nvm/versions/node" ]]; then
    dir="$(ls -d "$HOME"/.nvm/versions/node/*/bin 2>/dev/null | sort -V | tail -1)"
    [[ -n "$dir" ]] && PATH="$dir:$PATH"
  fi
  export PATH
}

# The key setup-ssh-alias.sh uses for working-side: --identity / WORK_IDENTITY, else the
# first default key that exists. Prints the private key path (may not exist yet).
default_identity() {
  local candidate
  if [[ -n "${WORK_IDENTITY:-}" ]]; then printf '%s' "$WORK_IDENTITY"; return; fi
  for candidate in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_ecdsa" "$HOME/.ssh/id_rsa"; do
    [[ -f "$candidate" ]] && { printf '%s' "$candidate"; return; }
  done
  printf '%s' "$HOME/.ssh/id_ed25519"
}
