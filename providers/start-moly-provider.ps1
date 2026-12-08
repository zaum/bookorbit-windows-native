#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the native moly.hu metadata provider for BookOrbit.

.DESCRIPTION
    The provider is a small Rust web service that speaks the book-metadata-provider
    protocol. BookOrbit does not run it itself: it is started here as a detached process
    and BookOrbit reaches it at http://127.0.0.1:<port>.

    It is started only when the executable exists and the port is free. It is a
    best-effort service: if it cannot start, BookOrbit still runs, only the moly.hu
    source is missing from searches.

.PARAMETER Quiet
    Suppresses the progress messages; errors are still printed.
#>
[CmdletBinding()]
param(
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
$Exe = Join-Path $PSScriptRoot 'bookorbit-moly-provider.exe'
$LogDir = Join-Path $Root 'logs'
$OutLog = Join-Path $LogDir 'moly.log'
$ErrLog = Join-Path $LogDir 'moly.err.log'
$PidFile = Join-Path $LogDir 'moly.pid'
$Port = 8080
$HealthUrl = "http://127.0.0.1:$Port/provider/info"

function Write-Step {
    param([string]$Message)
    if (-not $Quiet) { Write-Host $Message }
}

function Write-Failure {
    param([string]$Message)
    Write-Host $Message -ForegroundColor Red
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

function Test-Health {
    try {
        $response = Invoke-WebRequest -Uri $HealthUrl -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
        return $response.StatusCode -eq 200
    } catch {
        return $false
    }
}

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

if (-not (Test-Path -LiteralPath $Exe)) {
    Write-Step 'The moly.hu provider is not installed; skipping it.'
    exit 0
}

if (Test-Health) {
    Write-Step 'The moly.hu provider is already running.'
    exit 0
}

if (Test-Port -Port $Port) {
    Write-Failure "Port $Port is open, but no moly.hu provider answers there. Another program is using the port."
    exit 1
}

$token = $env:AUTH_TOKEN
if (-not $token) {
    $envFile = Join-Path $Root 'bookorbit.env'
    if (Test-Path -LiteralPath $envFile) {
        foreach ($line in Get-Content -LiteralPath $envFile) {
            if ($line -match '^\s*MOLY_AUTH_TOKEN\s*=\s*(.+)$') { $token = $Matches[1].Trim() }
        }
    }
}

Write-Step 'Starting the moly.hu provider...'
$startInfo = New-Object System.Diagnostics.ProcessStartInfo
$startInfo.FileName = $Exe
$startInfo.WorkingDirectory = $PSScriptRoot
$startInfo.UseShellExecute = $false
$startInfo.CreateNoWindow = $true
$startInfo.RedirectStandardOutput = $true
$startInfo.RedirectStandardError = $true
$process = New-Object System.Diagnostics.Process
$process.StartInfo = $startInfo
$startInfo.EnvironmentVariables['PORT'] = "$Port"
$startInfo.EnvironmentVariables['RUST_LOG'] = 'info'
if ($token) {
    $startInfo.EnvironmentVariables['AUTH_TOKEN'] = $token
}

$process.Start() | Out-Null
[System.IO.File]::WriteAllText($PidFile, "$($process.Id)`r`n", (New-Object System.Text.UTF8Encoding($false)))

# The output is drained continuously: the provider answers in one call, and when it keeps
# the pipes open the start script would otherwise block on reading them.
$stdoutText = New-Object System.Text.StringBuilder
$stderrText = New-Object System.Text.StringBuilder
$outEvent = Register-ObjectEvent -InputObject $process -EventName OutputDataReceived -Action {
    if ($Event.SourceEventArgs.Data) { [void]($Event.MessageData.AppendLine($Event.SourceEventArgs.Data)) }
} -MessageData $stdoutText
$errEvent = Register-ObjectEvent -InputObject $process -EventName ErrorDataReceived -Action {
    if ($Event.SourceEventArgs.Data) { [void]($Event.MessageData.AppendLine($Event.SourceEventArgs.Data)) }
} -MessageData $stderrText
$process.BeginOutputReadLine()
$process.BeginErrorReadLine()

$deadline = (Get-Date).AddSeconds(12)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 250
    if (Test-Health) {
        Write-Step "The moly.hu provider started on port $Port."
        exit 0
    }
    if ($process.HasExited) { break }
}

if (-not $process.HasExited) {
    Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
Unregister-Event -SourceIdentifier $outEvent.Name -ErrorAction SilentlyContinue
Unregister-Event -SourceIdentifier $errEvent.Name -ErrorAction SilentlyContinue

$lines = @($stderrText.ToString(), $stdoutText.ToString()) -join "`n"
if ($lines.Trim()) {
    [System.IO.File]::WriteAllText($ErrLog, $lines, (New-Object System.Text.UTF8Encoding($false)))
}
Write-Failure "The moly.hu provider did not start on port $Port. See logs\moly.err.log."
foreach ($line in @($lines -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 5)) {
    Write-Host ('  ' + $line.Trim())
}
exit 1
