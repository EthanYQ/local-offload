#!/usr/bin/env bash
# Copy files made on this side to the working side's delivery folder, for the user to open.
#
#   deliver.sh <file>...        copy the files; prints DELIVERED=<working-side path> per file
#   deliver.sh --dir            print the delivery folder (DELIVER_DIR=<path>) and exit
#
# The folder is WORK_DELIVER_DIR in reasoning.env (a Windows path, e.g. D:\Downloads);
# unset, it is the Downloads folder of the user's home on the working side. It is created
# when missing. A file of the same name there is never overwritten: the copy gets a
# " (1)", " (2)" ... suffix.
#
# Exit codes: 0 delivered, 1 copy failed, 2 bad arguments or a file is missing,
# 255 SSH failed.
set -euo pipefail
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "$here/common.sh"
load_env
require_env WORK_ALIAS
: "${WORK_DELIVER_DIR:=}"

usage() { sed -n '2,13s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

(($#)) || usage
case "$1" in
  -h|--help) usage 0 ;;
  --dir)
    printf 'DELIVER_DIR=%s\n' "${WORK_DELIVER_DIR:-%USERPROFILE%\\Downloads}"
    exit 0
    ;;
esac

files=()
for f in "$@"; do
  [[ -f "$f" ]] || { err "Not a file: $f"; exit 2; }
  files+=("$f")
done

# Stage under a unique name, send the folder with one scp, then move the files into place
# on the working side with one PowerShell call.
stage_name="lo-deliver-$(date +%Y%m%d%H%M%S)-$$"
local_stage="$(mktemp -d)"
trap 'rm -rf "$local_stage"' EXIT
mkdir "$local_stage/$stage_name"
for f in "${files[@]}"; do
  cp -- "$f" "$local_stage/$stage_name/"
done

ssh_mux_ensure
mapfile -t ssh_opts < <(work_ssh_opts)
scp_opts=()
for ((i = 0; i < ${#ssh_opts[@]}; i++)); do
  # scp takes the port as -P.
  if [[ "${ssh_opts[i]}" == -p ]]; then scp_opts+=(-P); else scp_opts+=("${ssh_opts[i]}"); fi
done
set +e
scp -q -r "${scp_opts[@]}" "$local_stage/$stage_name" "$WORK_ALIAS:AppData/Local/Temp/"
code=$?
set -e
if ((code != 0)); then
  err "Copying to the working side failed (scp exit $code)."
  exit "$code"
fi

dir_b64="$(printf '%s' "$WORK_DELIVER_DIR" | base64 -w0)"
out="$(mktemp)"
trap 'rm -rf "$local_stage" "$out"' EXIT
set +e
# From the home folder: the move needs no project, so no pairing notice.
(cd "$HOME" && LOCAL_OFFLOAD_PROJECT_DIR="$HOME" "$here/work-task.sh" --cmd - -NoFlush) >"$out" 2>&1 <<PS
\$ErrorActionPreference = 'Stop'
\$stage = Join-Path \$env:USERPROFILE 'AppData\Local\Temp\\$stage_name'
\$dir = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$dir_b64'))
if (-not \$dir) { \$dir = Join-Path \$env:USERPROFILE 'Downloads' }
\$dir = [Environment]::ExpandEnvironmentVariables(\$dir)
New-Item -ItemType Directory -Force -Path \$dir | Out-Null
try {
  foreach (\$f in Get-ChildItem -LiteralPath \$stage -File) {
    \$target = Join-Path \$dir \$f.Name
    \$n = 0
    while (Test-Path -LiteralPath \$target) {
      \$n++
      \$target = Join-Path \$dir ('{0} ({1}){2}' -f \$f.BaseName, \$n, \$f.Extension)
    }
    Move-Item -LiteralPath \$f.FullName -Destination \$target
    "DELIVERED=\$target"
  }
} finally {
  Remove-Item -LiteralPath \$stage -Recurse -Force -ErrorAction Ignore
}
PS
code=$?
set -e
if ((code == 0)); then
  { grep -a '^DELIVERED=' "$out" || true; } | tr -d '\r'
else
  cat "$out" >&2
  err "Moving the files into the delivery folder failed (exit $code)."
fi
exit "$code"
