# shellcheck shell=bash
# Shared helpers for remote/*.sh. Source this file; do not execute it.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "common.sh is a library: source it from the other remote/*.sh scripts." >&2
  exit 2
fi
#
# Machine-specific values live in $LOCAL_OFFLOAD_ENV
# (default ~/.config/local-offload/remote.env), written by setup-ssh-alias.sh.
# That file is outside the repo, so nothing private is ever committed.

LOCAL_OFFLOAD_ENV="${LOCAL_OFFLOAD_ENV:-$HOME/.config/local-offload/remote.env}"

# Defaults; remote.env and the caller's environment override them.
: "${WIN_ALIAS:=win-local}"
: "${WIN_SSH_PORT:=2222}"
: "${CDP_PORT:=9222}"
: "${DEV_SERVER_PORT:=5173}"
: "${WIN_PWSH:=pwsh.exe}"
: "${WIN_RUN_TASK:=}"
: "${REMOTE_PROJECT:=}"
: "${WIN_PROJECT:=}"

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

load_env() {
  if [[ -f "$LOCAL_OFFLOAD_ENV" ]]; then
    # Only KEY=VALUE lines written by setup-ssh-alias.sh (values are %q-quoted).
    # shellcheck disable=SC1090
    source "$LOCAL_OFFLOAD_ENV"
  fi
}

require_env() {
  local missing=()
  local name
  for name in "$@"; do
    [[ -n "${!name:-}" ]] || missing+=("$name")
  done
  if ((${#missing[@]})); then
    die "Missing ${missing[*]} in $LOCAL_OFFLOAD_ENV. Run remote/setup-ssh-alias.sh first."
  fi
}

# Quote a Windows path for cmd.exe (the default OpenSSH shell on Windows).
win_quote() { printf '"%s"' "$1"; }

# Build the command line that runs run-task.ps1 on Windows.
# Arguments after the first are appended verbatim and must be shell-safe tokens.
win_run_task_cmdline() {
  local line
  line="$(win_quote "$WIN_PWSH") -NoProfile -NonInteractive -File $(win_quote "$WIN_RUN_TASK")"
  local arg
  for arg in "$@"; do line+=" $arg"; done
  printf '%s' "$line"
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

# The key setup-ssh-alias.sh uses for win-local: --identity / WIN_IDENTITY, else the
# first default key that exists. Prints the private key path (may not exist yet).
default_identity() {
  local candidate
  if [[ -n "${WIN_IDENTITY:-}" ]]; then printf '%s' "$WIN_IDENTITY"; return; fi
  for candidate in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_ecdsa" "$HOME/.ssh/id_rsa"; do
    [[ -f "$candidate" ]] && { printf '%s' "$candidate"; return; }
  done
  printf '%s' "$HOME/.ssh/id_ed25519"
}
