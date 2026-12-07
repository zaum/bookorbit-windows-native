#Requires -Version 5.1
<#
.SYNOPSIS
    Stops the native BookOrbit server and PostgreSQL.

.DESCRIPTION
    Ends the Node.js process that runs dist/main.js, then stops the PostgreSQL cluster
    gracefully. Running it on an idle machine is safe.

.PARAMETER KeepDatabase
    Stop only the web server and leave PostgreSQL running.
#>
[CmdletBinding()]
param(
    [switch]$KeepDatabase
)

$ErrorActionPreference = 'Continue'
$Root = $PSScriptRoot

$servers = Get-CimInstance Win32_Process -Filter "Name='node.exe'" |
    Where-Object { $_.CommandLine -match 'dist[\\/]main\.js' }

foreach ($server in $servers) {
    Write-Host "Stopping BookOrbit server (PID $($server.ProcessId))..."
    Stop-Process -Id $server.ProcessId -Force -ErrorAction SilentlyContinue
}

if ($KeepDatabase) {
    Write-Host 'PostgreSQL left running.'
    exit 0
}

$pgCtl = Join-Path $Root 'pgsql\bin\pg_ctl.exe'
$data = Join-Path $Root 'pgdata'
if (Test-Path -LiteralPath $pgCtl) {
    & $pgCtl -D $data -m fast stop 2>&1 | Out-Null
    Write-Host 'PostgreSQL stopped.'
}
