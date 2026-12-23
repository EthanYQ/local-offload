#!/usr/bin/env bash
# Run the full Pester suite (tests/working, Windows-only tests included) on the working side,
# from a throwaway copy of this checkout's working/, tests/working/ and PROTOCOL in
# %TEMP%\lo-test-<random>. The installed skill is never touched; the copy is removed
# afterwards, also on failure or Ctrl-C. Four test files run at a time, each in a copy and a
# process of its own. For maintainers; needs the bridge up.
# A pass on committed code is recorded (tools/pester-cache.sh) so tools/release.sh can reuse it.
#
#   tools/test-working.sh [--timeout <seconds>]   (default 900)
#
# Exit: 0 every test passed; 1 a test failed or the run did not complete.
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd -P)"
source "$ROOT/reasoning/common.sh"
source "$ROOT/tools/pester-cache.sh"
load_env
require_env WORK_ALIAS
WORK="${LOCAL_OFFLOAD_WORK_TASK:-$HOME/.claude/skills/local-offload/reasoning/work-task.sh}"

timeout_sec=900
while (($#)); do
  case "$1" in
    --timeout) [[ "${2:-}" =~ ^[1-9][0-9]{0,4}$ ]] || die "--timeout takes seconds"; timeout_sec="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

name="lo-test-$(date +%Y%m%d%H%M%S)-$RANDOM"
remote="AppData/Local/Temp/$name"
cleanup() {
  "$WORK" --cmd "Remove-Item -LiteralPath \"\$env:TEMP\\$name\" -Recurse -Force -ErrorAction SilentlyContinue" -NoFlush >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

"$WORK" --cmd "New-Item -ItemType Directory -Force \"\$env:TEMP\\$name\\working\", \"\$env:TEMP\\$name\\tests\\working\" | Out-Null" -NoFlush >/dev/null 2>&1 ||
  die "cannot create %TEMP%\\$name on the working side (is the bridge up?)"
scp -q "$ROOT"/working/* "$WORK_ALIAS:$remote/working/"
scp -q "$ROOT"/tests/working/* "$WORK_ALIAS:$remote/tests/working/"
scp -q "$ROOT/PROTOCOL" "$WORK_ALIAS:$remote/"
info "running Pester in %TEMP%\\$name (up to ${timeout_sec}s)"

script="$(cat <<PS
if (-not (Get-Module -ListAvailable Pester | Where-Object Version -ge '5.5')) { Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force -SkipPublisherCheck }
Import-Module Pester -MinimumVersion 5.5
\$root = "\$env:TEMP\\$name"
\$files = @(Get-ChildItem "\$root\\tests\\working" -Filter *.Tests.ps1)
# A file that dies without a result counts as one failure.
\$results = @(\$files | ForEach-Object -ThrottleLimit 4 -Parallel {
    \$copy = Join-Path \$using:root "run-\$(\$_.BaseName)"
    New-Item -ItemType Directory -Force "\$copy\\tests" | Out-Null
    Copy-Item "\$using:root\\working" "\$copy\\working" -Recurse
    Copy-Item "\$using:root\\tests\\working" "\$copy\\tests\\working" -Recurse
    Copy-Item "\$using:root\\PROTOCOL" \$copy
    \$run = "Import-Module Pester -MinimumVersion 5.5; \`\$r = Invoke-Pester '\$copy\\tests\\working\\\$(\$_.Name)' -Output Normal -PassThru; 'FILE_RESULT=' + \`\$r.PassedCount + ' ' + (\`\$r.FailedCount + \`\$r.FailedContainersCount)"
    \$output = @(& pwsh -NoProfile -NonInteractive -Command \$run 2>&1 | ForEach-Object { "\$_" })
    \$match = \$output | Select-String '^FILE_RESULT=(\d+) (\d+)' | Select-Object -Last 1
    \$passed, \$failed = if (\$match) { \$match.Matches[0].Groups[1, 2].Value } else { 0, 1 }
    if ([int]\$failed) { \$output | Out-Host }
    [pscustomobject]@{ Passed = [int]\$passed; Failed = [int]\$failed }
})
"PESTER_PASSED=\$((\$results | Measure-Object Passed -Sum).Sum)"
"PESTER_FAILED=\$(if (\$files.Count) { (\$results | Measure-Object Failed -Sum).Sum } else { 1 })"
PS
)"
out="$("$WORK" --timeout "$timeout_sec" --cmd - -NoFlush <<<"$script" 2>&1)" || true
printf '%s\n' "$out" | grep -vE '^(UNPAIRED=|\[local-offload\] .*不在已配对)' | grep -E '^\[-\]|Expected|^ *at |PESTER_|Tests completed' || true
passed="$(sed -n 's/^PESTER_PASSED=//p' <<<"$out" | tr -d '\r')"
failed="$(sed -n 's/^PESTER_FAILED=//p' <<<"$out" | tr -d '\r')"
[[ -n "$passed" && "$failed" == 0 ]] || { err "Pester on the working side: ${failed:-no result} failed"; exit 1; }
ok "Pester on the working side: $passed passed"
pester_record "$ROOT" "$passed"
