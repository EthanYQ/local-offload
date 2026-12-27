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
b64url_decode() {
  local s=${1//-/+}
  s=${s//_//}
  case $((${#s} % 4)) in 2) s+='==' ;; 3) s+='=' ;; esac
  [[ -n "$s" ]] && printf '%s' "$s" | base64 -d 2>/dev/null
  return 0
}

# Workspaces: every git worktree is a project of its own (ETH-61).
# The main worktree of the repository when $1 is the top level of a linked worktree (one made
# with `git worktree add`); nothing otherwise.
main_worktree_of() {
  local dir=$1 top git_dir common
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 0
  [[ "$(cd "$top" && pwd -P)" == "$(cd "$dir" && pwd -P)" ]] || return 0
  git_dir=$(git -C "$dir" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 0
  common=$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  [[ "$git_dir" != "$common" ]] || return 0
  git -C "$dir" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p'
}

# The worktrees of the repository at $1 that lie inside $1 (relative paths, sorted, one per
# line), except those in folders no project sync carries (.claude, node_modules, dist, .git).
# The project's sync leaves them out: each is a workspace of its own.
nested_worktrees() {
  local dir path rel
  dir=$(cd "$1" 2>/dev/null && pwd -P) || return 0
  git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  git -C "$dir" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | while IFS= read -r path; do
    path=$( (cd "$path" 2>/dev/null && pwd -P) || printf '%s' "$path")
    [[ "$path" == "$dir"/* ]] || continue
    rel=${path#"$dir"/}
    [[ "/$rel/" =~ /(\.claude|node_modules|dist|\.git)/ ]] && continue
    printf '%s\n' "$rel"
  done | LC_ALL=C sort -u
}

# The project paired with exactly the folder $1, from the paired-projects cache; nothing when
# the cache does not list it.
cached_project_of() {
  local cache line path name
  cache=$(paired_cache_file)
  [[ -r "$cache" ]] || return 0
  while IFS= read -r line; do
    path=${line%%$'\t'*}
    [[ "$path" == "$1" ]] || continue
    name=${line#"$path"}; name=${name#$'\t'}; name=${name%%$'\t'*}
    printf '%s' "${name:-$(basename "$path")}"
    return 0
  done <"$cache"
}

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

# Who uses the bridge (bridge-users.sh): <session>.last is touched at each use,
# <session>.run.<pid> exists, locked (flock), while a work-task.sh call runs. The lock and not
# the PID tells whether it still runs: sessions have PID namespaces of their own.
bridge_use_dir() { printf '%s' "$HOME/.cache/local-offload/bridge-use"; }
bridge_session_id() { local id="${1//[^A-Za-z0-9-]/_}"; printf '%s' "${id:-terminal}"; }
# mark_bridge_use <session id> [<pid of a running call>]. Never fails its caller.
mark_bridge_use() {
  local dir id
  dir="$(bridge_use_dir)"
  id="$(bridge_session_id "$1")"
  { mkdir -p "$dir" && : >"$dir/$id.last" && { [[ -z "${2:-}" ]] || : >"$dir/$id.run.$2"; }; } 2>/dev/null || true
}

# Whether the process with PID $1 runs, also when $1 is its PID inside a session's PID
# namespace (pasta-netns.sh): the host's /proc lists those as the last number of NSpid.
pid_running() {
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$1" 2>/dev/null ||
    grep -qsE "^NSpid:[[:space:]]+[0-9]+[[:space:]]+([0-9]+[[:space:]]+)*$1\$" /proc/[0-9]*/status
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
  local -a mux
  mapfile -t mux < <(mux_path_opts)
  ssh -O check "${mux[@]}" "$WORK_ALIAS" >/dev/null 2>&1 && return 0
  # Sockets left by sessions that ended (their masters ended with them).
  find "$HOME/.ssh" -maxdepth 1 -name 'lo-*' -type s -mmin +10080 -delete 2>/dev/null || true
  ssh -f -N -M "${mux[@]}" -o ControlPersist=30m "$WORK_ALIAS" </dev/null >/dev/null 2>&1 || true
}

# The master's socket when it is not the alias's: a master started in a session's PID
# namespace ends with that session, so each namespace has its own and none cuts the calls
# of another session.
mux_path_opts() {
  local ns
  [[ "${LOCAL_OFFLOAD_PASTA_ACTIVE:-}" == 1 ]] || return 0
  ns="$(readlink /proc/self/ns/pid 2>/dev/null)" || return 0
  printf '%s\n' -o "ControlPath=~/.ssh/lo-${ns//[^0-9]/}-%C"
}

# ssh options for a call to $WORK_ALIAS (empty, or disables multiplexing).
work_ssh_opts() {
  if [[ -n "${LOCAL_OFFLOAD_SSH_PORT:-}" ]]; then
    printf '%s\n' -o ControlPath=none -p "$LOCAL_OFFLOAD_SSH_PORT"
  elif [[ "${WORK_SSH_MUX:-1}" != 1 ]]; then
    printf '%s\n' -o ControlPath=none
  else
    mux_path_opts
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

# ------------------------------------------------------------------ network proxy
# Optional proxy for this side's own internet calls (git fetch in self-update, release.sh
# and the SessionStart check; npm and the Claude Code installer in setup-claude.sh). One
# URL, scheme://host:port with http, socks5 or socks5h, in $LOCAL_OFFLOAD_PROXY_FILE
# (default ~/.config/local-offload/proxy.url, mode 600), written by reasoning/proxy.sh.
# No file or an empty one: direct connections (the default). Calls to the working side go
# through the reverse tunnel on 127.0.0.1 and never use it. The URL is private: nothing
# here prints it, and errors name the file, not its contents.
proxy_file() { printf '%s' "${LOCAL_OFFLOAD_PROXY_FILE:-$HOME/.config/local-offload/proxy.url}"; }

# proxy_valid URL: whether URL is scheme://host:port (http, socks5, socks5h; host a name or
# IPv4 address; port 1-65535; optional trailing /). No credentials, no IPv6 literals.
proxy_valid() {
  [[ "$1" =~ ^(http|socks5|socks5h)://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?):([0-9]{1,5})/?$ ]] || return 1
  ((10#${BASH_REMATCH[4]} >= 1 && 10#${BASH_REMATCH[4]} <= 65535))
}

# The configured proxy URL on stdout, empty for direct. Exit 2 when the file holds
# something that is not a valid URL (the caller decides; nothing is printed about it).
proxy_url() {
  local file url=""
  file="$(proxy_file)"
  [[ -f "$file" ]] || return 0
  IFS= read -r url <"$file" || true
  url="${url//[[:space:]]/}"
  [[ -z "$url" ]] && return 0
  proxy_valid "$url" || return 2
  printf '%s' "$url"
}

# proxy_state: direct, set or invalid. Safe to print.
proxy_state() {
  local url rc=0
  url="$(proxy_url)" || rc=$?
  if ((rc)); then echo invalid; elif [[ -n "$url" ]]; then echo set; else echo direct; fi
}

# proxy_check: direct, reachable, unreachable or invalid. Safe to print: whether
# the proxy's port accepts a TCP connection (3 s), nothing about the proxy itself.
proxy_check() {
  local url rc=0
  url="$(proxy_url)" || rc=$?
  if ((rc)); then echo invalid; return 0; fi
  [[ -n "$url" ]] || { echo direct; return 0; }
  [[ "$url" =~ ^[a-z0-9]+://([^:/]+):([0-9]+) ]]
  # shellcheck disable=SC2016  # expanded by the inner bash
  if timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" 2>/dev/null; then
    echo reachable
  else
    echo unreachable
  fi
}

# Export the proxy variables for this process and its children (git, curl, npm). Does
# nothing for direct. An invalid file stops the script: falling back to a direct connection
# would send the traffic another way than the user chose.
proxy_apply() {
  local url rc=0
  url="$(proxy_url)" || rc=$?
  ((rc == 0)) || die "The proxy file $(proxy_file) is not a valid URL (scheme://host:port; http, socks5 or socks5h). Ask the user to fix it with reasoning/proxy.sh set, or clear it with reasoning/proxy.sh clear."
  [[ -n "$url" ]] || return 0
  export http_proxy="$url" https_proxy="$url" all_proxy="$url"
  export HTTP_PROXY="$url" HTTPS_PROXY="$url" ALL_PROXY="$url"
  local keep="${no_proxy:-${NO_PROXY:-}}"
  export no_proxy="localhost,127.0.0.1,::1${keep:+,$keep}"
  export NO_PROXY="$no_proxy"
}
