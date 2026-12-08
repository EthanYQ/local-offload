#!/usr/bin/env bash
# One-time upgrade of an install from before the working/reasoning rename
# (local/ -> working/, remote/ -> reasoning/, remote.env -> reasoning.env, WIN_* -> WORK_*).
#
#   reasoning/migrate-names.sh [--keep-alias]
#
# Run it on the reasoning side after `git pull` here, with the bridge up. In order:
#   1. fast-forwards the working-side checkout through its old local\run-task.ps1 path;
#   2. writes reasoning.env (new names, run-task.ps1 under working\) and renames the SSH
#      alias to working-side (--keep-alias keeps the old one); remote.env -> remote.env.bak;
#   3. runs host-repair on the working side: scheduled task and desktop shortcut point at
#      working\, config keys renamed, ignored files moved out of local\;
#   4. runs reasoning/probe.sh.
# Safe to re-run: finished steps are skipped.
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$HERE/common.sh"
load_env

KEEP_ALIAS=0
case "${1:-}" in
  --keep-alias) KEEP_ALIAS=1 ;;
  -h|--help) sed -n '2,15s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
  "") ;;
  *) die "Unknown argument: $1" ;;
esac
require_env WORK_ALIAS WORK_USER WORK_RUN_TASK

# 1. Working-side checkout. While WORK_RUN_TASK still names local\run-task.ps1 the old
#    script is there; self-update moves it (and everything else) to working\.
new_run_task="$WORK_RUN_TASK"
if [[ "$WORK_RUN_TASK" == *'\local\run-task.ps1' ]]; then
  new_run_task="${WORK_RUN_TASK%\\local\\run-task.ps1}\\working\\run-task.ps1"
  info "Updating the working-side checkout (old path $WORK_RUN_TASK)..."
  "$HERE/work-task.sh" self-update -NoFlush || die "self-update failed on the working side; fix that first (exit 2 = local changes there)."
fi
ok "working-side run-task.ps1: $new_run_task"

# 2. reasoning.env and the SSH alias.
old_alias="$WORK_ALIAS"
alias_args=()
((KEEP_ALIAS)) || alias_args=(--alias working-side)
"$HERE/setup-ssh-alias.sh" --yes --run-task "$new_run_task" "${alias_args[@]}"
if [[ -f "$LOCAL_OFFLOAD_LEGACY_ENV" ]]; then
  mv "$LOCAL_OFFLOAD_LEGACY_ENV" "$LOCAL_OFFLOAD_LEGACY_ENV.bak"
  ok "Moved $(basename "$LOCAL_OFFLOAD_LEGACY_ENV") to $(basename "$LOCAL_OFFLOAD_LEGACY_ENV").bak"
fi
if ((!KEEP_ALIAS)) && [[ "$old_alias" != working-side ]]; then
  cfg="${SSH_CONFIG:-$HOME/.ssh/config}"
  b="# >>> local-offload $old_alias >>>" e="# <<< local-offload $old_alias <<<"
  if grep -qxF "$b" "$cfg"; then
    ssh -O exit "$old_alias" >/dev/null 2>&1 || true
    tmp="$(mktemp "$cfg.XXXXXX")"
    awk -v b="$b" -v e="$e" '$0==b {skip=1; next} $0==e {skip=0; if ((getline line) > 0 && line != "") print line; next} !skip {print}' "$cfg" >"$tmp"
    cat "$tmp" >"$cfg" && rm -f "$tmp"
    ok "Removed the old 'Host $old_alias' block from $cfg"
  fi
fi
load_env

# 3. Working side: scheduled task, shortcut, config keys, leftover ignored files.
"$HERE/work-task.sh" host-repair

# 4. Check.
"$HERE/probe.sh" || true
