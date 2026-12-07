#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the native BookOrbit PostgreSQL cluster.

.DESCRIPTION
    Starts the portable PostgreSQL server that lives in this folder when it is not
    already listening. Safe to call repeatedly; it exits quietly when the server runs.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$Bin = Join-Path $Root 'pgsql\bin'
$Data = Join-Path $Root 'pgdata'
$LogDir = Join-Path $Root 'logs'
$LogFile = Join-Path $LogDir 'postgres.log'
$Port = 5433

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

$listening = $false
try {
    $client = New-Object System.Net.Sockets.TcpClient
    $listening = $client.ConnectAsync('127.0.0.1', $Port).Wait(1000)
    $client.Dispose()
} catch {
    $listening = $false
}

if ($listening) {
    Write-Host "PostgreSQL is already listening on port $Port."
    exit 0
}

Start-Process -FilePath (Join-Path $Bin 'pg_ctl.exe') `
    -ArgumentList @('-D', $Data, '-l', $LogFile, '-w', 'start') `
    -WindowStyle Hidden | Out-Null

for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 500
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        if ($client.ConnectAsync('127.0.0.1', $Port).Wait(500)) {
            $client.Dispose()
            Write-Host "PostgreSQL started on port $Port."
            exit 0
        }
        $client.Dispose()
    } catch {
        # keep waiting
    }
}

Write-Host "PostgreSQL did not start within 15 seconds. See $LogFile." -ForegroundColor Red
exit 1
