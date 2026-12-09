#!/usr/bin/env bash
# Idempotently configure the `working-side` SSH alias and the reasoning-side env file.
#
#   setup-ssh-alias.sh --user <windows_user> \
#       --run-task 'D:\path\to\local-offload\working\run-task.ps1' \
#       [--pwsh 'C:\Program Files\PowerShell\7\pwsh.exe'] \
#       [--reasoning-project ~/projects/my-app] [--working-project 'D:\path\to\my-app'] \
#       [--reasoning-dev-root ~/projects] \
#       [--alias working-side] [--port 2222] [--identity ~/.ssh/id_ed25519] [--yes]
#   setup-ssh-alias.sh --print-pubkey
#
# Anything not given is taken from the existing env file
# (~/.config/local-offload/reasoning.env), then asked for once when interactive.
# --yes never prompts or pauses; it fails instead.
# --print-pubkey only prints the public key this script will use for working-side
# (generating it if there is none) and changes nothing else; the working side
# reads it over ssh to authorize this host.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env

SSH_CONFIG="${SSH_CONFIG:-$HOME/.ssh/config}"
IDENTITY="${WORK_IDENTITY:-}"
ASSUME_YES=0
PRINT_PUBKEY=0
WORK_USER="${WORK_USER:-}"

usage() { sed -n '2,17s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

# shellcheck disable=SC2034  # REASONING_PROJECT, WORK_PROJECT and REASONING_DEV_ROOT are read indirectly (${!name}) when the config is written
while (($#)); do
  case "$1" in
    --user) WORK_USER="$2"; shift 2 ;;
    --pwsh) WORK_PWSH="$2"; shift 2 ;;
    --run-task) WORK_RUN_TASK="$2"; shift 2 ;;
    --reasoning-project|--remote-project) REASONING_PROJECT="$2"; shift 2 ;;
    --working-project|--win-project) WORK_PROJECT="$2"; shift 2 ;;
    --reasoning-dev-root) REASONING_DEV_ROOT="$2"; shift 2 ;;
    --alias) WORK_ALIAS="$2"; shift 2 ;;
    --port) WORK_SSH_PORT="$2"; shift 2 ;;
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
[[ -n "$IDENTITY" ]] || IDENTITY="$(WORK_IDENTITY='' default_identity)"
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

ask WORK_USER "Windows user name (as in 'whoami', without domain)"
ask WORK_RUN_TASK 'Absolute Windows path of working\run-task.ps1'
[[ "$WORK_SSH_PORT" =~ ^[0-9]+$ ]] || die "--port must be numeric."
[[ "$WORK_ALIAS" =~ ^[A-Za-z0-9._-]+$ ]] || die "--alias must be a simple host name."
[[ "$WORK_USER" =~ ^[A-Za-z0-9._-]+$ ]] || die "--user must be a plain user name (no domain, no spaces)."

# ------------------------------------------------------------------ ~/.ssh/config
BEGIN_MARK="# >>> local-offload $WORK_ALIAS >>>"
END_MARK="# <<< local-offload $WORK_ALIAS <<<"
block="$BEGIN_MARK
# Managed by local-offload/reasoning/setup-ssh-alias.sh; edits inside are overwritten.
Host $WORK_ALIAS
    HostName 127.0.0.1
    Port $WORK_SSH_PORT
    User $WORK_USER
    IdentityFile $IDENTITY
    IdentitiesOnly yes
    BatchMode yes
    ConnectTimeout 5
    ServerAliveInterval 15
    ServerAliveCountMax 3
    StrictHostKeyChecking accept-new
    # The tunnel endpoint is always 127.0.0.1:<port>; keep its host key apart.
    HostKeyAlias $WORK_ALIAS
    # Reuse one connection (reasoning/work-task.sh starts the master, detached from
    # stdio). \"no\" keeps an ordinary call from becoming a master that holds pipes open.
    ControlMaster no
    ControlPath ~/.ssh/local-offload-%C
$END_MARK"

mkdir -p "$(dirname "$SSH_CONFIG")" && chmod 700 "$(dirname "$SSH_CONFIG")"
touch "$SSH_CONFIG" && chmod 600 "$SSH_CONFIG"

# An unmanaged `Host <alias>` stanza would shadow or conflict with ours.
if awk -v a="$WORK_ALIAS" -v b="$BEGIN_MARK" -v e="$END_MARK" '
    $0==b {inside=1} $0==e {inside=0; next}
    !inside && tolower($1)=="host" { for (i=2;i<=NF;i++) if ($i==a) found=1 }
    END { exit !found }' "$SSH_CONFIG"; then
  die "$SSH_CONFIG already has an unmanaged 'Host $WORK_ALIAS' entry. Remove it, or pick another --alias."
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
  ok "$SSH_CONFIG already has the current 'Host $WORK_ALIAS' block."
else
  cat "$tmp" >"$SSH_CONFIG"
  ok "Wrote 'Host $WORK_ALIAS' block to $SSH_CONFIG."
fi

# ------------------------------------------------------------------ reasoning.env
mkdir -p "$(dirname "$LOCAL_OFFLOAD_ENV")"
{
  echo "# Written by local-offload/reasoning/setup-ssh-alias.sh. Machine-specific; never commit."
  for name in WORK_ALIAS WORK_USER WORK_SSH_PORT CDP_PORT DEV_SERVER_PORT WORK_PWSH WORK_RUN_TASK REASONING_PROJECT WORK_PROJECT REASONING_DEV_ROOT; do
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
tcp_listening "$WORK_SSH_PORT" || die "Nothing listens on 127.0.0.1:$WORK_SSH_PORT. Start the tunnel on the working side: double-click start-bridge.cmd"

SSH_OPTS=()
[[ "$SSH_CONFIG" == "$HOME/.ssh/config" ]] || SSH_OPTS=(-F "$SSH_CONFIG")
probe() { ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$WORK_ALIAS" 'echo local-offload-ok' 2>&1 | tr -d '\r'; }

attempt=0
while :; do
  out="$(probe || true)"
  if grep -q 'local-offload-ok' <<<"$out"; then
    ok "Key auth works: ssh $WORK_ALIAS"
    break
  fi
  if ! grep -qiE 'permission denied|publickey' <<<"$out"; then
    die "ssh $WORK_ALIAS failed for a reason other than key auth:
$out"
  fi

  pub="$(cat "$IDENTITY.pub")"
  # setup-host.ps1 picks the file sshd actually reads (administrators_authorized_keys
  # for admins) and fixes its ACL, so reuse it instead of duplicating that logic.
  ps_quote() { local q="'"; printf "'%s'" "${1//$q/$q$q}"; }
  setup_host="${WORK_RUN_TASK%run-task.ps1}setup-host.ps1"
  cat <<EOF

This server's public key is not authorized on the working side yet.

Public key ($IDENTITY.pub):
$pub

Run this in an elevated PowerShell 7 on the working side (one line):

  Set-Content -Encoding ascii "\$env:TEMP\local-offload.pub" $(ps_quote "$pub"); & $(ps_quote "$WORK_PWSH") -NoProfile -File $(ps_quote "$setup_host") -AuthorizedKeyPath "\$env:TEMP\local-offload.pub" -FixAuthorizedKeysAcl -SkipScheduledTask

EOF
  ((ASSUME_YES)) && die "Key not authorized (--yes given, not pausing)."
  [[ -t 0 ]] || die "Key not authorized and no TTY to pause on."
  attempt=$((attempt + 1))
  ((attempt <= 3)) || die "Still not authorized after 3 tries."
  read -r -p "Press Enter once the key is authorized (Ctrl-C to abort)... " _
done

# ------------------------------------------------------------------ verify run-task path
if [[ -n "$WORK_RUN_TASK" ]]; then
  if out="$(ssh "${SSH_OPTS[@]}" "$WORK_ALIAS" "$(work_run_task_cmdline -Task chrome-status)" 2>&1)"; then
    ok "run-task.ps1 reachable: $WORK_RUN_TASK"
  else
    warn "run-task.ps1 -Task chrome-status failed; check --pwsh / --run-task:"
    printf '%s\n' "$out" | tail -5 >&2
    exit 1
  fi
fi
