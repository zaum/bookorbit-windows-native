#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the native BookOrbit server in the background.

.DESCRIPTION
    Loads bookorbit.env, ensures PostgreSQL runs, applies pending migrations and starts
    the NestJS server as a detached Node process. The call returns as soon as the server
    answers the health endpoint, so callers (the desktop app, Task Scheduler) can rely on
    a ready service.

.PARAMETER TimeoutSeconds
    How long to wait for the health endpoint. Defaults to 180 seconds.
#>
[CmdletBinding()]
param(
    [int]$TimeoutSeconds = 180
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$App = Join-Path $Root 'app'
$EnvFile = Join-Path $Root 'bookorbit.env'
$LogDir = Join-Path $Root 'logs'
$OutLog = Join-Path $LogDir 'app.log'
$ErrLog = Join-Path $LogDir 'app.err.log'
$HealthUrl = 'http://localhost:3000/api/v1/health'

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

function Read-EnvFile {
    param([string]$Path)
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^\s*#' -or $line -notmatch '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') { continue }
        $values[$Matches[1]] = $Matches[2].Trim()
    }
    return $values
}

function Test-Health {
    try {
        $response = Invoke-WebRequest -Uri $HealthUrl -UseBasicParsing -TimeoutSec 4 -ErrorAction Stop
        return $response.StatusCode -eq 200
    } catch {
        return $false
    }
}

if (Test-Health) {
    Write-Host 'BookOrbit is already running.'
    exit 0
}

$envValues = Read-EnvFile -Path $EnvFile
foreach ($key in $envValues.Keys) {
    [Environment]::SetEnvironmentVariable($key, $envValues[$key], 'Process')
}

& (Join-Path $Root 'start-postgres.ps1') | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Host 'PostgreSQL did not start. See logs\postgres.log.' -ForegroundColor Red
    exit 1
}

Push-Location -LiteralPath $App
try {
    node dist/scripts/migrate.js *>> (Join-Path $LogDir 'migrate.log')
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Database migration failed. See logs\migrate.log.' -ForegroundColor Red
        exit 1
    }
} finally {
    Pop-Location
}

$node = (Get-Command node).Source
Start-Process -FilePath $node `
    -ArgumentList @('dist/main.js') `
    -WorkingDirectory $App `
    -WindowStyle Hidden `
    -RedirectStandardOutput $OutLog `
    -RedirectStandardError $ErrLog | Out-Null

$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2
    if (Test-Health) {
        Write-Host 'BookOrbit started.'
        exit 0
    }
}

Write-Host "BookOrbit did not answer within $TimeoutSeconds seconds. See logs\app.err.log." -ForegroundColor Red
exit 1
