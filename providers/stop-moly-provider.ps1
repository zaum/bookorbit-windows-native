#Requires -Version 5.1
<#
.SYNOPSIS
    Stops the native moly.hu metadata provider.

.DESCRIPTION
    Finds the provider by the pid file written at start, falling back to the process
    name. Running it on an idle machine is safe.

.PARAMETER Quiet
    Suppresses the progress messages; errors are still printed.
#>
[CmdletBinding()]
param(
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'
$Root = Split-Path $PSScriptRoot -Parent
$LogDir = Join-Path $Root 'logs'
$PidFile = Join-Path $LogDir 'moly.pid'
$ProcessName = 'bookorbit-moly-provider'

function Write-Step {
    param([string]$Message)
    if (-not $Quiet) { Write-Host $Message }
}

$targets = New-Object System.Collections.Generic.List[int]

if (Test-Path -LiteralPath $PidFile) {
    $recorded = 0
    try { $recorded = [int]((Get-Content -LiteralPath $PidFile -TotalCount 1).Trim()) } catch { $recorded = 0 }
    if ($recorded -gt 0) {
        $process = Get-Process -Id $recorded -ErrorAction SilentlyContinue
        if ($process -and $process.ProcessName -eq $ProcessName) { $targets.Add($process.Id) }
    }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
}

foreach ($process in @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
    if ($targets -notcontains $process.Id) { $targets.Add($process.Id) }
}

if ($targets.Count -eq 0) {
    Write-Step 'The moly.hu provider is already stopped.'
    exit 0
}

foreach ($id in $targets) {
    Write-Step "Stopping the moly.hu provider (PID $id)..."
    Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
}
for ($i = 0; $i -lt 20; $i++) {
    if (-not (Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 200
}
Write-Step 'The moly.hu provider stopped.'
exit 0
