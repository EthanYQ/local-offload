# Shared helpers for the working-side tests. Dot-source from a *.Tests.ps1 file (inside BeforeAll).

# Writes a config.local.json into a fresh temp directory and returns its path.
# -Projects: @(@{ name; workingPath; reasoningPath [; devServerPort; tasks] }).
# -Extra: more top-level keys (they override the defaults below).
function New-TestConfig {
    param([hashtable[]]$Projects = @(), [hashtable]$Extra = @{})
    # Under $TestDrive, which Pester removes after the test file.
    if (-not $TestDrive) { throw 'New-TestConfig needs Pester''s $TestDrive' }
    $dir = Join-Path $TestDrive ("lo-config-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $config = [ordered]@{
        reasoningHost  = 'reasoning.example'
        extensionsPath = (Join-Path $dir 'extensions')
        projects       = @($Projects)
    }
    foreach ($key in $Extra.Keys) { $config[$key] = $Extra[$key] }
    $path = Join-Path $dir 'config.local.json'
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $config -Depth 10), [System.Text.UTF8Encoding]::new($false))
    return $path
}

function ConvertTo-Base64Url {
    param([string]$Text)
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

# Runs working/run-task.ps1 as a child process. Pass its arguments as-is, for example
# Invoke-RunTask -Task projects -ConfigPath $cfg. Needs $script:WorkingDir (the working\
# folder under test) and returns ExitCode, Output (one string) and Kv (the KEY=value lines).
function Invoke-RunTask {
    $lines = @(& pwsh -NoProfile -File (Join-Path $script:WorkingDir 'run-task.ps1') @args 2>&1 | ForEach-Object { "$_" })
    $exitCode = $LASTEXITCODE
    $kv = @{}
    foreach ($line in $lines) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] }
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = ($lines -join "`n"); Kv = $kv }
}
