#!/usr/bin/env bash
# Run a working/run-task.ps1 task on the working side over the reverse tunnel.
#
#   work-task.sh <task> [-Lines N] [-WaitSec N]   built-in or config.local.json task
#   work-task.sh --cmd '<powershell command>' [-NoFlush] [-Isolated]
#                                                 ad-hoc command, sent as UTF-8 Base64
#   work-task.sh --cmd - [-NoFlush] [-Isolated] <<'PS'
#                                                 same, script read from stdin (no bash quoting)
#   work-task.sh --list                            print the task names the working side knows
#   work-task.sh --project <name> <task|--cmd ...> run in that paired project, not the current one
#
# The exit code is run-task.ps1's exit code (255 = SSH itself failed; 4 = the current
# directory is in no paired project: run reasoning/pair.sh there, or pass --project).
# Project tasks (config tasks, --cmd, dev-*, sync-*, git-*) run in the paired project that
# contains the current directory (its git top level), or in $LOCAL_OFFLOAD_PROJECT /
# --project. Ad-hoc commands run in that project's working-side folder (in the user's home
# folder when the current directory is in no paired project). Before them and before config
# tasks (typecheck, build...) the working side flushes Mutagen once, so they see the edits
# just made here; -NoFlush skips that. -Isolated runs the command in its own pwsh.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env
require_env WORK_ALIAS WORK_PWSH WORK_RUN_TASK

usage() { sed -n '2,20s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

project="${LOCAL_OFFLOAD_PROJECT:-}"
if [[ "${1:-}" == --project ]]; then
  (($# >= 3)) || die "--project takes a project name, then the task."
  project="$2"
  shift 2
fi
[[ -z "$project" || "$project" =~ ^[A-Za-z0-9._-]+$ ]] || die "Bad project name: $project"
(($#)) || usage
args=()
mode="$1"
case "$1" in
  -h|--help) usage 0 ;;
  --list)
    args=(-Task __list__)
    ;;
  --cmd)
    (($# >= 2)) || die "--cmd takes one argument (quote the whole PowerShell command)."
    if [[ "$2" == - ]]; then
      script="$(cat)"
    else
      script="$2"
    fi
    [[ -n "${script//[[:space:]]/}" ]] || die "--cmd got an empty script."
    b64="$(printf '%s' "$script" | base64 -w0)"
    args=(-CommandBase64 "$b64")
    shift 2
    for a in "$@"; do
      case "$a" in
        -NoFlush|-Isolated) args+=("$a") ;;
        *) die "--cmd takes one argument plus -NoFlush / -Isolated (quote the whole PowerShell command)." ;;
      esac
    done
    ;;
  -*)
    die "Unknown option: $1"
    ;;
  *)
    args=(-Task "$1")
    shift
    # Extra arguments go through cmd.exe unquoted, so only allow safe tokens.
    for a in "$@"; do
      [[ "$a" =~ ^[-A-Za-z0-9_.:/]+$ ]] || die "Unsafe argument '$a'. Use --cmd for anything that needs quoting."
      args+=("$a")
    done
    ;;
esac

# Tasks that run in a project get the caller's project. Not the others: self-update above
# all must keep working against an older run-task.ps1 that does not know these parameters,
# and project-* tasks name their folders themselves.
global_re='^(self-update|host-repair|chrome-task-repair|chrome-.*|projects|project-.*|ext-.*)$'
if [[ ! "$mode" =~ $global_re ]]; then
  if [[ -n "$project" ]]; then
    args+=(-Project "$project")
  else
    dir="$(caller_project_dir)"
    args+=(-ReasoningPathB64 "$(b64url "$dir")")
    # Let the working side warn when the two git repositories are on different commits
    # (reasoning/git-align.sh fixes that). Costs one local rev-parse.
    builtin_re='^(--list|dev-.*|sync-.*|git-.*)$'
    if [[ ! "$mode" =~ $builtin_re && " ${args[*]} " != *" -ReasoningHead "* ]]; then
      head="$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null || true)"
      [[ "$head" =~ ^[0-9a-f]{40}$ ]] && args+=(-ReasoningHead "$head")
    fi
  fi
fi

ssh_mux_ensure
mapfile -t mux_opts < <(work_ssh_opts)
# stderr passes through tee, so it can be checked afterwards without delaying it or
# mixing it into stdout.
errlog="$(mktemp)"
trap 'rm -f "$errlog"' EXIT
set +e
{ ssh "${mux_opts[@]}" "$WORK_ALIAS" "$(work_run_task_cmdline "${args[@]}")" 2>&1 1>&3 | tee "$errlog" >&2; code=${PIPESTATUS[0]}; } 3>&1
set -e
# An older run-task.ps1 rejects parameters it does not know. Say so; no extra round trip.
if [[ $code -eq 4 || $code -eq 1 ]] && grep -qE 'ParameterBindingException|A parameter cannot be found' "$errlog"; then
  echo "[local-offload] the working side may run an older protocol: run reasoning/probe.sh" >&2
fi
# --list works by asking for an unknown task, which exits 1 by design.
if [[ "$mode" == --list && $code -eq 1 ]]; then exit 0; fi
exit "$code"
