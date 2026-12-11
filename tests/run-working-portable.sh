#!/usr/bin/env bash
# Checks the working-side PowerShell on the reasoning side (Linux, PowerShell 7 as pwsh):
#   1. every .ps1 under working/ and tests/working/ parses;
#   2. PSScriptAnalyzer with the repository settings (the same check as CI's lint-pwsh);
#   3. the Pester suite without the tests tagged Windows (kernel32 handles and pipes,
#      junctions, WindowsPrincipal, Windows paths).
# This is an early filter, not a replacement: the full suite still runs on the working side
# (Invoke-Pester tests/working) and in CI on windows-latest.
#
# Usage: tests/run-working-portable.sh [--no-pester]
# Needs pwsh, and the Pester (5.5+) and PSScriptAnalyzer modules.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
run_pester=1
case "${1:-}" in
    '') ;;
    --no-pester) run_pester=0 ;;
    *) echo "usage: $0 [--no-pester]" >&2; exit 2 ;;
esac

if ! command -v pwsh >/dev/null 2>&1; then
    echo "pwsh not found: install PowerShell 7 (https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux)" >&2
    exit 2
fi

cd "$root"
# shellcheck disable=SC2016 # the script is PowerShell; $ is for pwsh, not bash
RUN_PESTER=$run_pester exec pwsh -NoLogo -NoProfile -NonInteractive -Command '
$ErrorActionPreference = "Stop"
$failed = $false
foreach ($module in "PSScriptAnalyzer", "Pester") {
    if (-not (Get-Module -ListAvailable $module)) {
        Write-Host "missing module ${module}: Install-Module $module -Scope CurrentUser" -ForegroundColor Red
        exit 2
    }
}

Write-Host "== parse" -ForegroundColor Cyan
$files = Get-ChildItem working, tests/working -Recurse -Filter *.ps1
foreach ($file in $files) {
    $tokens = $null; $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    foreach ($e in $errors) {
        $failed = $true
        Write-Host ("{0}:{1}:{2}: {3}" -f (Resolve-Path -Relative $file.FullName), $e.Extent.StartLineNumber, $e.Extent.StartColumnNumber, $e.Message) -ForegroundColor Red
    }
}
Write-Host ("{0} files" -f $files.Count)

Write-Host "== PSScriptAnalyzer" -ForegroundColor Cyan
$findings = @(Invoke-ScriptAnalyzer -Path working -Recurse -Settings ./PSScriptAnalyzerSettings.psd1)
if ($findings.Count) {
    $failed = $true
    $findings | Format-Table -AutoSize RuleName, Severity, ScriptName, Line, Message | Out-String -Width 200 | Write-Host
} else { Write-Host "no findings" }

if ($env:RUN_PESTER -eq "1") {
    Write-Host "== Pester (excluding tag Windows)" -ForegroundColor Cyan
    $config = New-PesterConfiguration
    $config.Run.Path = "tests/working"
    $config.Run.PassThru = $true
    $config.Filter.ExcludeTag = "Windows"
    $config.Output.Verbosity = "Normal"
    $result = Invoke-Pester -Configuration $config
    if ($result.Result -ne "Passed") { $failed = $true }
}

if ($failed) { Write-Host "FAILED" -ForegroundColor Red; exit 1 }
Write-Host "OK" -ForegroundColor Green
'
