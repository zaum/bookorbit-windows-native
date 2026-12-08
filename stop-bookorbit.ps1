#Requires -Version 5.1
<#
.SYNOPSIS
    Stops the native BookOrbit server and PostgreSQL.

.DESCRIPTION
    Ends the Node.js process that runs dist/main.js, then stops the PostgreSQL cluster
    gracefully with a fast shutdown. Running it on an idle machine is safe: it prints
    what was already stopped.

.PARAMETER KeepDatabase
    Stop only the web server and leave PostgreSQL running.

.PARAMETER Quiet
    Suppresses the progress messages; errors are still printed.
#>
[CmdletBinding()]
param(
    [switch]$KeepDatabase,
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'
$Root = $PSScriptRoot
$LogDir = Join-Path $Root 'logs'

function Write-Step {
    param([string]$Message)
    if (-not $Quiet) { Write-Host $Message }
}

function Test-Port {
    param([int]$Port)
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $connected = $client.ConnectAsync('127.0.0.1', $Port).Wait(800)
        $client.Dispose()
        return $connected
    } catch {
        return $false
    }
}

$servers = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'dist[\\/](main|bundle)\.js' })

if ($servers.Count -eq 0) {
    Write-Step 'The BookOrbit server is already stopped.'
} else {
    foreach ($server in $servers) {
        Write-Step "Stopping the BookOrbit server (PID $($server.ProcessId))..."
        Stop-Process -Id $server.ProcessId -Force -ErrorAction SilentlyContinue
    }
    for ($i = 0; $i -lt 20; $i++) {
        $left = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match 'dist[\\/](main|bundle)\.js' })
        if ($left.Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
}

Remove-Item -LiteralPath (Join-Path $LogDir 'server.pid') -Force -ErrorAction SilentlyContinue

$providerStop = Join-Path $Root 'providers\stop-moly-provider.ps1'
if (Test-Path -LiteralPath $providerStop) {
    & $providerStop -Quiet | Out-Null
}

if ($KeepDatabase) {
    Write-Step 'PostgreSQL left running.'
    exit 0
}

$pgData = Join-Path $Root 'pgdata'
$pgCtl = Join-Path $Root 'pgsql\bin\pg_ctl.exe'
$pidFile = Join-Path $pgData 'postmaster.pid'

if (-not (Test-Port -Port 5433)) {
    if (Test-Path -LiteralPath $pidFile) {
        Write-Step 'Removing a stale postmaster.pid (the old clustered process is gone).'
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    }
    Write-Step 'PostgreSQL is already stopped.'
    exit 0
}

if (Test-Path -LiteralPath $pgCtl) {
    $output = & $pgCtl -D $pgData -m fast -w stop 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'PostgreSQL did not stop: Postgres does not answer on port 5433, but pg_ctl failed. See logs\postgres.log.' -ForegroundColor Red
        $output | ForEach-Object { Write-Host "  $_" }
        exit 1
    }
    Write-Step 'PostgreSQL stopped.'
}
exit 0
