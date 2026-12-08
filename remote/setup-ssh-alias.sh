#!/usr/bin/env bash
# Idempotently configure the `win-local` SSH alias and the remote env file.
#
#   setup-ssh-alias.sh --user <windows_user> \
#       --run-task 'D:\path\to\local-offload\local\run-task.ps1' \
#       [--pwsh 'C:\Tools\PowerShell\pwsh.exe'] \
#       [--remote-project /root/dev/my-app] [--win-project 'D:\path\to\my-app'] \
#       [--alias win-local] [--port 2222] [--identity ~/.ssh/id_ed25519] [--yes]
#   setup-ssh-alias.sh --print-pubkey
#
# Anything not given is taken from the existing env file
# (~/.config/local-offload/remote.env), then asked for once when interactive.
# --yes never prompts or pauses; it fails instead.
# --print-pubkey only prints the public key this script will use for win-local
# (generating it if there is none) and changes nothing else; the Windows side
# reads it over ssh to authorize this host.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env

SSH_CONFIG="${SSH_CONFIG:-$HOME/.ssh/config}"
IDENTITY="${WIN_IDENTITY:-}"
ASSUME_YES=0
PRINT_PUBKEY=0
WIN_USER="${WIN_USER:-}"

usage() { sed -n '2,16s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

while (($#)); do
  case "$1" in
    --user) WIN_USER="$2"; shift 2 ;;
    --pwsh) WIN_PWSH="$2"; shift 2 ;;
    --run-task) WIN_RUN_TASK="$2"; shift 2 ;;
    --remote-project) REMOTE_PROJECT="$2"; shift 2 ;;
    --win-project) WIN_PROJECT="$2"; shift 2 ;;
    --alias) WIN_ALIAS="$2"; shift 2 ;;
    --port) WIN_SSH_PORT="$2"; shift 2 ;;
    --identity) IDENTITY="$2"; shift 2 ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --print-pubkey) PRINT_PUBKEY=1; shift ;;
    -h|--help) usage 0 ;;
    *) err "Unknown argument: $1"; usage ;;
  esac
done

ask() { # ask VAR "prompt"
  local var="$1" prompt="$2" value
  [[ -n "${!var:-}" ]] && return 0
  if ((ASSUME_YES)) || [[ ! -t 0 ]]; then die "$var is required (no TTY to prompt). Pass it as a flag."; fi
  read -r -p "$prompt: " value
  [[ -n "$value" ]] || die "$var cannot be empty."
  printf -v "$var" '%s' "$value"
}

# ------------------------------------------------------------------ identity
[[ -n "$IDENTITY" ]] || IDENTITY="$(WIN_IDENTITY='' default_identity)"
if [[ ! -f "$IDENTITY" ]]; then
  info "No SSH key found; generating $IDENTITY" >&2
  mkdir -p "$(dirname "$IDENTITY")" && chmod 700 "$(dirname "$IDENTITY")"
  ssh-keygen -q -t ed25519 -N '' -C "local-offload@$(hostname)" -f "$IDENTITY"
fi
[[ -f "$IDENTITY.pub" ]] || die "Public key $IDENTITY.pub not found."
if ((PRINT_PUBKEY)); then
  cat "$IDENTITY.pub"
  exit 0
fi

ask WIN_USER "Windows user name (as in 'whoami', without domain)"
ask WIN_RUN_TASK 'Absolute Windows path of local\run-task.ps1'
[[ "$WIN_SSH_PORT" =~ ^[0-9]+$ ]] || die "--port must be numeric."
[[ "$WIN_ALIAS" =~ ^[A-Za-z0-9._-]+$ ]] || die "--alias must be a simple host name."
[[ "$WIN_USER" =~ ^[A-Za-z0-9._-]+$ ]] || die "--user must be a plain user name (no domain, no spaces)."

# ------------------------------------------------------------------ ~/.ssh/config
BEGIN_MARK="# >>> local-offload $WIN_ALIAS >>>"
END_MARK="# <<< local-offload $WIN_ALIAS <<<"
block="$BEGIN_MARK
# Managed by local-offload/remote/setup-ssh-alias.sh; edits inside are overwritten.
Host $WIN_ALIAS
    HostName 127.0.0.1
    Port $WIN_SSH_PORT
    User $WIN_USER
    IdentityFile $IDENTITY
    IdentitiesOnly yes
    BatchMode yes
    ConnectTimeout 5
    ServerAliveInterval 15
    ServerAliveCountMax 3
    StrictHostKeyChecking accept-new
    # The tunnel endpoint is always 127.0.0.1:<port>; keep its host key apart.
    HostKeyAlias $WIN_ALIAS
    # Reuse one connection (remote/win-task.sh starts the master, detached from
    # stdio). "no" keeps an ordinary call from becoming a master that holds pipes open.
    ControlMaster no
    ControlPath ~/.ssh/local-offload-%C
$END_MARK"

mkdir -p "$(dirname "$SSH_CONFIG")" && chmod 700 "$(dirname "$SSH_CONFIG")"
touch "$SSH_CONFIG" && chmod 600 "$SSH_CONFIG"

# An unmanaged `Host <alias>` stanza would shadow or conflict with ours.
if awk -v a="$WIN_ALIAS" -v b="$BEGIN_MARK" -v e="$END_MARK" '
    $0==b {inside=1} $0==e {inside=0; next}
    !inside && tolower($1)=="host" { for (i=2;i<=NF;i++) if ($i==a) found=1 }
    END { exit !found }' "$SSH_CONFIG"; then
  die "$SSH_CONFIG already has an unmanaged 'Host $WIN_ALIAS' entry. Remove it, or pick another --alias."
fi

tmp="$(mktemp "$SSH_CONFIG.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
if grep -qxF "$BEGIN_MARK" "$SSH_CONFIG"; then
  # Replace the managed block in place.
  awk -v b="$BEGIN_MARK" -v e="$END_MARK" -v blk="$block" '
    $0==b {print blk; skip=1; next}
    $0==e {skip=0; next}
    !skip {print}' "$SSH_CONFIG" >"$tmp"
else
  # Prepend: ssh uses the first value it finds, so this must precede any `Host *`.
  { printf '%s\n\n' "$block"; cat "$SSH_CONFIG"; } >"$tmp"
fi
if cmp -s "$tmp" "$SSH_CONFIG"; then
  ok "$SSH_CONFIG already has the current 'Host $WIN_ALIAS' block."
else
  cat "$tmp" >"$SSH_CONFIG"
  ok "Wrote 'Host $WIN_ALIAS' block to $SSH_CONFIG."
fi

# ------------------------------------------------------------------ remote.env
mkdir -p "$(dirname "$LOCAL_OFFLOAD_ENV")"
{
  echo "# Written by local-offload/remote/setup-ssh-alias.sh. Machine-specific; never commit."
  for name in WIN_ALIAS WIN_USER WIN_SSH_PORT CDP_PORT DEV_SERVER_PORT WIN_PWSH WIN_RUN_TASK REMOTE_PROJECT WIN_PROJECT; do
    printf '%s=%q\n' "$name" "${!name:-}"
  done
} >"$tmp"
if cmp -s "$tmp" "$LOCAL_OFFLOAD_ENV" 2>/dev/null; then
  ok "$LOCAL_OFFLOAD_ENV is up to date."
else
  cat "$tmp" >"$LOCAL_OFFLOAD_ENV"
  chmod 600 "$LOCAL_OFFLOAD_ENV"
  ok "Wrote $LOCAL_OFFLOAD_ENV."
fi

# ------------------------------------------------------------------ verify key auth
tcp_listening "$WIN_SSH_PORT" || die "Nothing listens on 127.0.0.1:$WIN_SSH_PORT. Start the tunnel on Windows: start-bridge.ps1"

SSH_OPTS=()
[[ "$SSH_CONFIG" == "$HOME/.ssh/config" ]] || SSH_OPTS=(-F "$SSH_CONFIG")
probe() { ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$WIN_ALIAS" 'echo local-offload-ok' 2>&1 | tr -d '\r'; }

attempt=0
while :; do
  out="$(probe || true)"
  if grep -q 'local-offload-ok' <<<"$out"; then
    ok "Key auth works: ssh $WIN_ALIAS"
    break
  fi
  if ! grep -qiE 'permission denied|publickey' <<<"$out"; then
    die "ssh $WIN_ALIAS failed for a reason other than key auth:
$out"
  fi

  pub="$(cat "$IDENTITY.pub")"
  # setup-host.ps1 picks the file sshd actually reads (administrators_authorized_keys
  # for admins) and fixes its ACL, so reuse it instead of duplicating that logic.
  ps_quote() { local q="'"; printf "'%s'" "${1//$q/$q$q}"; }
  setup_host="${WIN_RUN_TASK%run-task.ps1}setup-host.ps1"
  cat <<EOF

This server's public key is not authorized on Windows yet.

Public key ($IDENTITY.pub):
$pub

Run this in an elevated PowerShell 7 on Windows (one line):

  Set-Content -Encoding ascii "\$env:TEMP\local-offload.pub" $(ps_quote "$pub"); & $(ps_quote "$WIN_PWSH") -NoProfile -File $(ps_quote "$setup_host") -AuthorizedKeyPath "\$env:TEMP\local-offload.pub" -FixAuthorizedKeysAcl -SkipScheduledTask

EOF
  ((ASSUME_YES)) && die "Key not authorized (--yes given, not pausing)."
  [[ -t 0 ]] || die "Key not authorized and no TTY to pause on."
  attempt=$((attempt + 1))
  ((attempt <= 3)) || die "Still not authorized after 3 tries."
  read -r -p "Press Enter once the key is authorized (Ctrl-C to abort)... " _
done

# ------------------------------------------------------------------ verify run-task path
if [[ -n "$WIN_RUN_TASK" ]]; then
  if out="$(ssh "${SSH_OPTS[@]}" "$WIN_ALIAS" "$(win_run_task_cmdline -Task chrome-status)" 2>&1)"; then
    ok "run-task.ps1 reachable: $WIN_RUN_TASK"
  else
    warn "run-task.ps1 -Task chrome-status failed; check --pwsh / --run-task:"
    printf '%s\n' "$out" | tail -5 >&2
    exit 1
  fi
fi
