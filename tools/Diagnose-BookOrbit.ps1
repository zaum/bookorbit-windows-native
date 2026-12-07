#Requires -Version 5.1
<#
.SYNOPSIS
    Prints a step-by-step diagnostic report of the native BookOrbit installation.

.DESCRIPTION
    Checks each part of the startup chain and explains what is wrong: ports, stale
    process ids, PostgreSQL process and query answer, Node server process and health
    endpoint, the tail of each log. It changes nothing. Exits with 0 when everything is
    healthy and 1 otherwise.

.PARAMETER Json
    Prints the result as a single JSON object instead of a readable report.
#>
[CmdletBinding()]
param(
    [switch]$Json
)

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = Split-Path -Parent $Root
$LogDir = Join-Path $Root 'logs'
$PgPort = 5433
$ServerPort = 3000
$HealthUrl = "http://127.0.0.1:$ServerPort/api/v1/health"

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

function Test-Health {
    try {
        $response = Invoke-WebRequest -Uri $HealthUrl -UseBasicParsing -TimeoutSec 4 -ErrorAction Stop
        return $response.StatusCode -eq 200
    } catch {
        return $false
    }
}

function Get-LogTail {
    param([string]$Path, [int]$Lines = 5)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Get-Content -LiteralPath $Path -Tail $Lines -ErrorAction SilentlyContinue |
        Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
}

$results = New-Object System.Collections.Generic.List[object]
function Add-Result {
    param([string]$Area, [string]$Status, [string]$Detail)
    $results.Add([pscustomobject]@{ Area = $Area; Status = $Status; Detail = $Detail })
}

# PostgreSQL: pid file, process, port, query
$pgData = Join-Path $Root 'pgdata'
$pidFile = Join-Path $pgData 'postmaster.pid'
$recordedPid = 0
if (Test-Path -LiteralPath $pidFile) {
    try { $recordedPid = [int]((Get-Content -LiteralPath $pidFile -TotalCount 1).Trim()) } catch { $recordedPid = 0 }
}
$pgProcess = $null
if ($recordedPid -gt 0) {
    $pgProcess = Get-Process -Id $recordedPid -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -eq 'postgres' }
}
$pgOpen = Test-Port -Port $PgPort

if ($pgProcess) {
    Add-Result 'PostgreSQL process' 'ok' "running as PID $recordedPid"
} elseif ($recordedPid -gt 0) {
    Add-Result 'PostgreSQL process' 'warn' "postmaster.pid points to PID $recordedPid, which no longer exists (stale file)"
} else {
    Add-Result 'PostgreSQL process' 'info' 'not running (no postmaster.pid)'
}
Add-Result "Port $PgPort" 'ok' $(if ($pgOpen) { 'open' } else { 'closed' })
if ($pgOpen -and -not $pgProcess) {
    Add-Result "Port $PgPort" 'warn' 'open, but no PostgreSQL process holds the cluster; another program may be using the port'
}

$psql = Join-Path $Root 'pgsql\bin\psql.exe'
if ($pgOpen -and (Test-Path -LiteralPath $psql)) {
    $envFile = Join-Path $Root 'bookorbit.env'
    $password = ''
    if (Test-Path -LiteralPath $envFile) {
        foreach ($line in (Get-Content -LiteralPath $envFile)) {
            if ($line -match '^\s*DATABASE_URL\s*=\s*(\S+)') {
                if ($Matches[1] -match '^postgres(?:ql)?://([^:@/]+)(?::([^@]*))?@') { $password = [System.Uri]::UnescapeDataString($Matches[2]) }
            }
        }
    }
    $previous = $env:PGPASSWORD
    $env:PGPASSWORD = $password
    try {
        $stdout = Join-Path $env:TEMP 'bookorbit-diagnose.out'
        $stderr = Join-Path $env:TEMP 'bookorbit-diagnose.err'
        $process = Start-Process -FilePath $psql -ArgumentList @('-h', '127.0.0.1', '-p', '5433', '-U', 'bookorbit',
            '-d', 'bookorbit', '-tAc', 'select count(*) from books', '-w', '-v', 'ON_ERROR_STOP=1') `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr -NoNewWindow -PassThru -Wait
        $answer = ''
        $errorText = ''
        if (Test-Path -LiteralPath $stdout) { $answer = (Get-Content -LiteralPath $stdout -Raw -ErrorAction SilentlyContinue) }
        if (Test-Path -LiteralPath $stderr) { $errorText = (Get-Content -LiteralPath $stderr -Raw -ErrorAction SilentlyContinue) }
        Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
        if ($process.ExitCode -eq 0 -and "$answer" -match '^\s*\d+\s*$') {
            Add-Result 'PostgreSQL query' 'ok' "books table readable ($($answer.Trim()) rows)"
        } else {
            Add-Result 'PostgreSQL query' 'fail' ("no answer: " + ("$errorText".Trim()))
        }
    } catch {
        Add-Result 'PostgreSQL query' 'fail' $_.Exception.Message
    } finally {
        $env:PGPASSWORD = $previous
    }
}

# Node server
$servers = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'dist[\\/]main\.js' })
if ($servers.Count -gt 0) {
    Add-Result 'BookOrbit server' 'ok' "running as PID $($servers[0].ProcessId -join ', ')"
} else {
    Add-Result 'BookOrbit server' 'info' 'not running'
}
$serverOpen = Test-Port -Port $ServerPort
Add-Result "Port $ServerPort" 'ok' $(if ($serverOpen) { 'open' } else { 'closed' })
if ($serverOpen -and $servers.Count -eq 0) {
    Add-Result "Port $ServerPort" 'warn' 'open, but no BookOrbit server process is running; another program may be using the port'
}

if (Test-Health) {
    Add-Result 'Health endpoint' 'ok' "$HealthUrl answers"
} else {
    Add-Result 'Health endpoint' 'fail' "$HealthUrl does not answer"
}

# Logs
$logNames = 'postgres.log', 'app.log', 'app.err.log', 'migrate.log'
$logTails = [ordered]@{}
foreach ($name in $logNames) {
    $lines = Get-LogTail -Path (Join-Path $LogDir $name)
    if ($lines.Count -gt 0) { $logTails[$name] = $lines }
}

$failures = @($results | Where-Object { $_.Status -eq 'fail' })
$warnings = @($results | Where-Object { $_.Status -eq 'warn' })

if ($Json) {
    $report = [ordered]@{
        root      = $Root
        healthy   = ($failures.Count -eq 0)
        checks    = $results
        logs      = $logTails
    }
    $report | ConvertTo-Json -Depth 6
    if ($failures.Count -gt 0) { exit 1 }
    exit 0
}

Write-Host "BookOrbit diagnostics: $Root"
foreach ($item in $results) {
    $color = switch ($item.Status) {
        'ok' { 'Green' }
        'warn' { 'Yellow' }
        'fail' { 'Red' }
        default { 'Gray' }
    }
    Write-Host ("  {0,-5} {1,-24} {2}" -f $item.Status.ToUpper(), $item.Area, $item.Detail) -ForegroundColor $color
}
foreach ($name in $logTails.Keys) {
    Write-Host ""
    Write-Host "Last lines of logs\$name"
    $logTails[$name] | ForEach-Object { Write-Host "  $_" }
}

if ($failures.Count -gt 0) {
    Write-Host ""
    Write-Host "Something is wrong: see the FAIL rows and the log tails above." -ForegroundColor Red
    exit 1
}
Write-Host ""
Write-Host "Everything BookOrbit needs is running." -ForegroundColor Green
exit 0
