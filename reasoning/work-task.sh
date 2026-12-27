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
#   work-task.sh --timeout <s> <task|--cmd ...>   stop it and everything it started after s seconds
#
# The exit code is run-task.ps1's exit code (255 = SSH itself failed; 4 = the current
# directory is in no paired project: run reasoning/pair.sh there, or pass --project;
# 124 = --timeout ran out). When this script goes away before the call returns (killed,
# timed out by its caller), the working side stops everything the call started.
# Project tasks (config tasks, --cmd, svc-*, dev-*, sync-*) run in the paired project that
# contains the current directory (its git top level), or in $LOCAL_OFFLOAD_PROJECT /
# --project. Ad-hoc commands run in that project's working-side folder (in the user's home
# folder when the current directory is in no paired project). Before them and before config
# tasks (typecheck, build...) the working side flushes Mutagen once, so they see the edits
# just made here; -NoFlush skips that. -Isolated runs the command in its own pwsh.
# A git worktree is a project of its own: in a linked worktree that is not paired yet, the
# first project task runs pair.sh --init, which pairs it as a workspace of its base project
# (its output goes to stderr; a pair.sh exit other than 0 is returned as is).
# LOCAL_OFFLOAD_NO_AUTOPAIR=1 skips that (hooks with a time limit).
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
load_env
require_env WORK_ALIAS WORK_PWSH WORK_RUN_TASK

usage() { sed -n '2,28s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

project="${LOCAL_OFFLOAD_PROJECT:-}"
timeout_sec=""
while (($#)); do
  case "$1" in
    --project)
      (($# >= 3)) || die "--project takes a project name, then the task."
      project="$2"
      shift 2
      ;;
    --timeout)
      (($# >= 3)) || die "--timeout takes a number of seconds, then the task."
      [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] && (($2 <= 604800)) || die "--timeout takes 1-604800 seconds, not '$2'."
      timeout_sec="$2"
      shift 2
      ;;
    *) break ;;
  esac
done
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
global_re='^(self-update|bridge-restart.*|host-repair|chrome-task-repair|chrome-.*|projects|project-.*|ext-.*)$'
# In a linked git worktree, project tasks run in the worktree's own project, never in a
# project that merely contains its folder: by name from the paired-projects cache, after
# pairing it (pair.sh --init) when the cache does not list it.
if [[ ! "$mode" =~ $global_re && -z "$project" && "$mode" != --list ]]; then
  caller_dir="$(caller_project_dir)"
  if [[ -n "$(main_worktree_of "$caller_dir")" ]]; then
    project="$(cached_project_of "$caller_dir")"
    if [[ -z "$project" && -z "${LOCAL_OFFLOAD_NO_AUTOPAIR:-}" ]]; then
      echo "[local-offload] $caller_dir is a git worktree without a pairing of its own: pair.sh --init" >&2
      set +e
      (cd "$caller_dir" && LOCAL_OFFLOAD_PROJECT_DIR="$caller_dir" "${LOCAL_OFFLOAD_PAIR:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/pair.sh}" --init) >&2
      pair_code=$?
      set -e
      ((pair_code == 0)) || exit "$pair_code"
      project="$(cached_project_of "$caller_dir")"
      [[ -n "$project" ]] || die "pair.sh --init did not pair $caller_dir: run it there and read its output."
    fi
  fi
fi

if [[ ! "$mode" =~ $global_re ]]; then
  if [[ -n "$project" ]]; then
    args+=(-Project "$project")
  else
    args+=(-ReasoningPathB64 "$(b64url "$(caller_project_dir)")")
  fi
elif [[ "$mode" == project-* && -n "$project" && " ${args[*]} " != *" -Project "* ]]; then
  # `--project <name> project-detach-git` and the like: the name goes in as -Project.
  args+=(-Project "$project")
fi

[[ -z "$timeout_sec" ]] || args+=(-TimeoutSec "$timeout_sec")
# self-update must keep working against an older run-task.ps1 (protocol < 4).
watch=0
if [[ "$mode" != self-update ]]; then
  watch=1
fi

ssh_mux_ensure
mapfile -t mux_opts < <(work_ssh_opts)
# stderr passes through tee, so it can be checked afterwards without delaying it or
# mixing it into stdout.
errlog="$(mktemp)"
# ssh's standard input: a FIFO whose only writer is this shell, so it stays open while this
# script waits and reaches end of file when it is gone. -WatchCaller on the working side then
# stops what the call started (the Windows sshd leaves it running otherwise).
hold_dir="$(mktemp -d)"
mark_bridge_use "${CLAUDE_CODE_SESSION_ID:-}" "$$"
use_file="$(bridge_use_dir)/$(bridge_session_id "${CLAUDE_CODE_SESSION_ID:-}")"
# Held until this call ends, however it ends (bridge-users.sh).
{ exec {use_lock}>>"$use_file.run.$$" && flock -n "$use_lock"; } 2>/dev/null || true
trap 'rm -f "$errlog" "$use_file.run.$$"; rm -rf "$hold_dir"; mark_bridge_use "${CLAUDE_CODE_SESSION_ID:-}"' EXIT
mkfifo "$hold_dir/in"
# The read-write open never blocks; the read end handed to ssh then has a writer already.
# shellcheck disable=SC2094
exec {hold_w}<>"$hold_dir/in" {hold_r}<"$hold_dir/in"
rm -rf "$hold_dir"

run_ssh() {
  set +e
  { ssh "${mux_opts[@]}" "$WORK_ALIAS" "$(work_run_task_cmdline "$@")" <&"$hold_r" {hold_r}<&- {hold_w}>&- 2>&1 1>&3 | tee "$errlog" {hold_r}<&- {hold_w}>&- >&2; code=${PIPESTATUS[0]}; } 3>&1
  set -e
}
if ((watch)); then run_ssh "${args[@]}" -WatchCaller; else run_ssh "${args[@]}"; fi
param_error() { [[ $code -eq 4 || $code -eq 1 ]] && grep -qE "ParameterBindingException|A parameter cannot be found${1:+.*$1}" "$errlog"; }
# A working side before protocol 4 does not know -WatchCaller: run again without it (the
# parameter check fails before anything runs).
if ((watch)) && param_error WatchCaller; then
  echo "[local-offload] the working side runs an older protocol (no caller watchdog): \$WORK self-update" >&2
  run_ssh "${args[@]}"
fi
# An older run-task.ps1 rejects parameters it does not know. Say so; no extra round trip.
if param_error; then
  echo "[local-offload] the working side may run an older protocol: run reasoning/probe.sh" >&2
fi
# --list works by asking for an unknown task, which exits 1 by design.
if [[ "$mode" == --list && $code -eq 1 ]]; then exit 0; fi
exit "$code"
