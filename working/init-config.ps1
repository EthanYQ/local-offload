#Requires -Version 7.0
<#
.SYNOPSIS
    Non-interactive create/update of working/config.local.json (for agents and scripts).

.DESCRIPTION
    Starts from the existing config.local.json, or from config.example.json if there
    is none, sets only the fields that were passed, and writes the file only if
    something changed. Fields that were not passed (tasks, chromePath, ...) keep
    their current values.

    Exit codes:
      0  config is complete (reasoningHost, reasoningProjectPath, workingProjectPath set and valid)
      2  config was written/shown but required fields are still missing or invalid;
         the missing names are printed as "MISSING: a, b"
      1  error (bad JSON, unwritable file, ...)

.EXAMPLE
    pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost my-server -ReasoningProjectPath /root/dev/app -WorkingProjectPath D:\src\app
    pwsh -NoProfile -File .\working\init-config.ps1          # just show the current values and what is missing
#>
[CmdletBinding()]
param(
    [string]$ReasoningHost,
    [string]$ReasoningProjectPath,
    [string]$WorkingProjectPath,
    [ValidateRange(1, 65535)][int]$SshReversePort,
    [ValidateRange(1, 65535)][int]$CdpPort,
    [ValidateRange(1, 65535)][int]$DevServerPort,
    [string]$ChromePath,
    [string]$ChromeProfileDir,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-Utf8Console

function Set-JsonField {
    # Assign in place when the field exists so the file keeps its field order.
    param($Object, [string]$Name, $Value)
    if ($Object.PSObject.Properties[$Name]) { $Object.$Name = $Value }
    else { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
}

try {
    if (-not $ConfigPath) { $ConfigPath = Join-Path (Get-LocalOffloadDir) 'config.local.json' }
    $ConfigPath = [System.IO.Path]::GetFullPath($ConfigPath)

    $source = if (Test-Path -LiteralPath $ConfigPath) { $ConfigPath } else { Join-Path (Get-LocalOffloadDir) 'config.example.json' }
    $before = Get-Content -LiteralPath $source -Raw -Encoding utf8
    $data = $before | ConvertFrom-Json
    # Keys from before the working/reasoning rename are rewritten under their new names.
    foreach ($pair in @(@('remoteHost', 'reasoningHost'), @('remoteProjectPath', 'reasoningProjectPath'), @('localProjectPath', 'workingProjectPath'))) {
        $legacy = $data.PSObject.Properties[$pair[0]]
        if ($null -eq $legacy) { continue }
        if ($null -eq $data.PSObject.Properties[$pair[1]]) { Set-JsonField $data $pair[1] $legacy.Value }
        $data.PSObject.Properties.Remove($pair[0])
    }
    if ($source -ne $ConfigPath) {
        # The template's example values must not look like real settings.
        foreach ($name in 'reasoningHost', 'reasoningProjectPath', 'workingProjectPath') {
            Set-JsonField $data $name ''
        }
    }

    if ($PSBoundParameters.ContainsKey('WorkingProjectPath') -and $WorkingProjectPath) {
        $expanded = [Environment]::ExpandEnvironmentVariables($WorkingProjectPath)
        if (-not (Test-Path -LiteralPath $expanded -PathType Container)) {
            throw "WorkingProjectPath does not exist or is not a directory: $expanded"
        }
        $WorkingProjectPath = (Resolve-Path -LiteralPath $expanded).Path.TrimEnd('\')
    }
    if ($PSBoundParameters.ContainsKey('ReasoningProjectPath') -and $ReasoningProjectPath -and $ReasoningProjectPath -notmatch '^(/|~/)') {
        throw "ReasoningProjectPath must be an absolute Linux path (starts with / or ~/): $ReasoningProjectPath"
    }

    $map = [ordered]@{
        ReasoningHost        = 'reasoningHost'
        ReasoningProjectPath = 'reasoningProjectPath'
        WorkingProjectPath   = 'workingProjectPath'
        SshReversePort    = 'sshReversePort'
        CdpPort           = 'cdpPort'
        DevServerPort     = 'devServerPort'
        ChromePath        = 'chromePath'
        ChromeProfileDir  = 'chromeProfileDir'
    }
    foreach ($parameter in $map.Keys) {
        if ($PSBoundParameters.ContainsKey($parameter)) {
            # The variable, not $PSBoundParameters: WorkingProjectPath was normalized above.
            Set-JsonField $data $map[$parameter] (Get-Variable -Name $parameter -ValueOnly)
        }
    }

    $json = $data | ConvertTo-Json -Depth 10
    $existing = if (Test-Path -LiteralPath $ConfigPath) { Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 } else { $null }
    if ($null -eq $existing -or ($existing | ConvertFrom-Json | ConvertTo-Json -Depth 10) -ne $json) {
        $directory = Split-Path -Parent $ConfigPath
        if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
        [System.IO.File]::WriteAllText($ConfigPath, $json + "`n", [System.Text.UTF8Encoding]::new($false))
        Write-Host "Wrote $ConfigPath"
    } else {
        Write-Host "$ConfigPath is up to date."
    }

    $config = Read-LocalOffloadConfig -Path $ConfigPath
    Write-Host ("reasoningHost        : {0}" -f $config.reasoningHost)
    Write-Host ("reasoningProjectPath : {0}" -f $config.reasoningProjectPath)
    Write-Host ("workingProjectPath  : {0}" -f $config.workingProjectPath)
    Write-Host ("ports             : ssh {0}, cdp {1}, dev {2}" -f $config.sshReversePort, $config.cdpPort, $config.devServerPort)

    $missing = New-Object System.Collections.Generic.List[string]
    if (-not $config.reasoningHost) { $missing.Add('reasoningHost') }
    if (-not $config.reasoningProjectPath) { $missing.Add('reasoningProjectPath') }
    if (-not $config.workingProjectPath -or -not (Test-Path -LiteralPath $config.workingProjectPath)) { $missing.Add('workingProjectPath') }
    if ($missing.Count -gt 0) {
        Write-Host "MISSING: $($missing -join ', ')"
        exit 2
    }
    exit 0
} catch {
    Write-Host "ERROR: $($_.Exception.Message)"
    exit 1
}
