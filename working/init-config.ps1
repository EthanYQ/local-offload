#Requires -Version 7.0
<#
.SYNOPSIS
    Non-interactive create/update of working/config.local.json (for agents and scripts).

.DESCRIPTION
    Starts from the existing config.local.json, or from config.example.json if there
    is none, sets only the fields that were passed, and writes the file only if
    something changed. Fields that were not passed (tasks, chromePath, ...) keep
    their current values.

    The dev folders (-WorkingDevRoot, -ReasoningDevRoot) are where projects live on each side:
    reasoning/pair.sh looks for a reasoning-side project's same-named folder under
    workingDevRoot, and clones it there when there is none. -ReasoningProjectPath together
    with -WorkingProjectPath pairs one project (name: -ProjectName, else the folder name).
    A config from before the project list (reasoningProjectPath / workingProjectPath at the
    top level) is rewritten as a one-project list.

    Exit codes:
      0  config is complete (reasoningHost and both dev folders set; every project's
         working-side folder exists)
      2  config was written/shown but required fields are still missing or invalid;
         the missing names are printed as "MISSING: a, b"
      1  error (bad JSON, unwritable file, ...)

.EXAMPLE
    pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningHost my-server -WorkingDevRoot D:\src -ReasoningDevRoot /home/ubuntu/projects
    pwsh -NoProfile -File .\working\init-config.ps1 -ReasoningProjectPath /home/ubuntu/projects/app -WorkingProjectPath D:\src\app
    pwsh -NoProfile -File .\working\init-config.ps1          # just show the current values and what is missing
#>
[CmdletBinding()]
param(
    [string]$ReasoningHost,
    [string]$ReasoningProjectPath,
    [string]$WorkingProjectPath,
    [ValidatePattern('^[A-Za-z0-9._-]*$')][string]$ProjectName,
    [string]$WorkingDevRoot,
    [string]$ReasoningDevRoot,
    [ValidateRange(1, 65535)][int]$SshReversePort,
    [ValidateRange(1, 65535)][int]$CdpPort,
    [ValidateRange(1, 65535)][int]$DevServerPort,
    [string]$ChromePath,
    [string]$ChromeProfileDir,
    [ValidateRange(0, 8760)][int]$TunnelIdleHours,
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
        foreach ($name in 'reasoningHost', 'workingDevRoot', 'reasoningDevRoot') { Set-JsonField $data $name '' }
        Set-JsonField $data 'projects' @()
    }
    # A single project at the top level (before the project list) becomes the list.
    $singleReasoning = [string](Get-ConfigProperty $data 'reasoningProjectPath' '')
    $singleWorking = [string](Get-ConfigProperty $data 'workingProjectPath' '')
    if (-not $data.PSObject.Properties['projects']) {
        $list = @()
        if ($singleReasoning -and $singleWorking) {
            $list = @([pscustomobject]@{
                    name          = Split-Path -Leaf $singleWorking.TrimEnd('\')
                    workingPath   = $singleWorking.TrimEnd('\')
                    reasoningPath = $singleReasoning.TrimEnd('/')
                })
        }
        Set-JsonField $data 'projects' $list
    }
    foreach ($name in 'reasoningProjectPath', 'workingProjectPath') { $data.PSObject.Properties.Remove($name) }
    $first = @($data.projects) | Select-Object -First 1
    if (-not $data.PSObject.Properties['workingDevRoot']) {
        Set-JsonField $data 'workingDevRoot' $(if ($first) { Split-Path -Parent $first.workingPath } else { '' })
    }
    if (-not $data.PSObject.Properties['reasoningDevRoot']) {
        Set-JsonField $data 'reasoningDevRoot' $(if ($first) { $first.reasoningPath -replace '/[^/]+$', '' } else { '' })
    }

    if ($PSBoundParameters.ContainsKey('WorkingProjectPath') -and $WorkingProjectPath) {
        $expanded = [Environment]::ExpandEnvironmentVariables($WorkingProjectPath)
        if (-not (Test-Path -LiteralPath $expanded -PathType Container)) {
            throw "WorkingProjectPath does not exist or is not a directory: $expanded"
        }
        $WorkingProjectPath = (Resolve-Path -LiteralPath $expanded).Path.TrimEnd('\')
    }
    foreach ($parameter in 'ReasoningProjectPath', 'ReasoningDevRoot') {
        $value = Get-Variable -Name $parameter -ValueOnly
        if ($value -and $value -notmatch '^/') { throw "$parameter must be an absolute path on the reasoning side (starts with /): $value" }
        if ($value) { Set-Variable -Name $parameter -Value ($value.TrimEnd('/')) }
    }
    if ($WorkingDevRoot) {
        $expanded = [Environment]::ExpandEnvironmentVariables($WorkingDevRoot)
        if (-not (Test-Path -LiteralPath $expanded -PathType Container)) {
            throw "WorkingDevRoot does not exist or is not a directory: $expanded"
        }
        $WorkingDevRoot = (Resolve-Path -LiteralPath $expanded).Path.TrimEnd('\')
    }
    if ([bool]$ReasoningProjectPath -ne [bool]$WorkingProjectPath) {
        throw 'Pass -ReasoningProjectPath and -WorkingProjectPath together (one project pair).'
    }
    if ($ReasoningProjectPath) {
        $name = if ($ProjectName) { $ProjectName } else { Split-Path -Leaf $WorkingProjectPath }
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in @($data.projects)) {
            if ($null -eq $entry) { continue }
            # Same name or either path: this pair replaces that entry.
            if ($entry.name -eq $name -or $entry.reasoningPath -eq $ReasoningProjectPath -or $entry.workingPath -ieq $WorkingProjectPath) { continue }
            $list.Add($entry)
        }
        $list.Add([pscustomobject]@{ name = $name; workingPath = $WorkingProjectPath; reasoningPath = $ReasoningProjectPath })
        Set-JsonField $data 'projects' @($list)
        if (-not $data.workingDevRoot) { $data.workingDevRoot = Split-Path -Parent $WorkingProjectPath }
        if (-not $data.reasoningDevRoot) { $data.reasoningDevRoot = $ReasoningProjectPath -replace '/[^/]+$', '' }
    }

    $map = [ordered]@{
        ReasoningHost        = 'reasoningHost'
        WorkingDevRoot       = 'workingDevRoot'
        ReasoningDevRoot     = 'reasoningDevRoot'
        SshReversePort    = 'sshReversePort'
        CdpPort           = 'cdpPort'
        DevServerPort     = 'devServerPort'
        ChromePath        = 'chromePath'
        ChromeProfileDir  = 'chromeProfileDir'
        TunnelIdleHours   = 'tunnelIdleHours'
    }
    foreach ($parameter in $map.Keys) {
        if ($PSBoundParameters.ContainsKey($parameter)) {
            # The variable, not $PSBoundParameters: paths were normalized above.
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
    Write-Host ("reasoningHost    : {0}" -f $config.reasoningHost)
    Write-Host ("workingDevRoot   : {0}" -f $config.workingDevRoot)
    Write-Host ("reasoningDevRoot : {0}" -f $config.reasoningDevRoot)
    foreach ($project in $config.projects) {
        Write-Host ("project          : {0}  {1} <-> {2}" -f $project.name, $project.reasoningPath, $project.workingPath)
    }
    Write-Host ("ports            : ssh {0}, cdp {1}, dev {2}" -f $config.sshReversePort, $config.cdpPort, $config.globalDevServerPort)
    Write-Host ("tunnelIdleHours  : {0}" -f $(if ($config.tunnelIdleHours -gt 0) { $config.tunnelIdleHours } else { '0 (off)' }))

    $missing = New-Object System.Collections.Generic.List[string]
    if (-not $config.reasoningHost) { $missing.Add('reasoningHost') }
    if (-not $config.workingDevRoot -or -not (Test-Path -LiteralPath $config.workingDevRoot)) { $missing.Add('workingDevRoot') }
    if (-not $config.reasoningDevRoot) { $missing.Add('reasoningDevRoot') }
    foreach ($project in $config.projects) {
        if (-not (Test-Path -LiteralPath $project.workingPath)) { $missing.Add("projects[$($project.name)].workingPath") }
    }
    if ($missing.Count -gt 0) {
        Write-Host "MISSING: $($missing -join ', ')"
        exit 2
    }
    exit 0
} catch {
    Write-Host "ERROR: $($_.Exception.Message)"
    exit 1
}
