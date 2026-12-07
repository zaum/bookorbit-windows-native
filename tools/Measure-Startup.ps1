# Measures the native startup in three parts: PostgreSQL, migrations, server.
# The live services are stopped and started again; the measurement is repeated.
# Run it from the installation folder (or pass -Root with the folder).
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $Root).Path
if (-not (Test-Path -LiteralPath (Join-Path $root 'app\dist\main.js'))) {
    throw "No BookOrbit installation found in $root. Pass -Root with the installation folder."
}
$results = New-Object System.Collections.Generic.List[object]

function Wait-Health {
    param([int]$TimeoutSeconds = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $r = Invoke-WebRequest -Uri 'http://127.0.0.1:3000/api/v1/health' -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
            if ($r.StatusCode -eq 200) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

# Stop whatever is running.
& (Join-Path $root 'stop-bookorbit.ps1') | Out-Null
Start-Sleep -Seconds 2

for ($run = 1; $run -le 2; $run++) {
    Write-Host "--- measurement $run ---"

    # 1. PostgreSQL
    $t0 = Get-Date
    & (Join-Path $root 'start-postgres.ps1') | Out-Null
    $pg = ((Get-Date) - $t0).TotalSeconds

    # 2. Migrations
    $t1 = Get-Date
    $envFile = Join-Path $root 'bookorbit.env'
    foreach ($line in Get-Content $envFile) {
        if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process') }
    }
    Push-Location (Join-Path $root 'app')
    try { node dist/scripts/migrate.js *> (Join-Path $root 'logs\migrate.log') } finally { Pop-Location }
    $migrate = ((Get-Date) - $t1).TotalSeconds

    # 3. Server start to the first healthy answer
    $t2 = Get-Date
    $node = (Get-Command node).Source
    Start-Process -FilePath $node -ArgumentList 'dist/main.js' -WorkingDirectory (Join-Path $root 'app') -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $root 'logs\app.log') -RedirectStandardError (Join-Path $root 'logs\app.err.log') | Out-Null
    $ok = Wait-Health
    $server = ((Get-Date) - $t2).TotalSeconds
    if (-not $ok) { Write-Host 'server did not become healthy!' -ForegroundColor Red }

    $results.Add([pscustomobject]@{
        Run       = $run
        PostgresS = [math]::Round($pg, 2)
        MigrateS  = [math]::Round($migrate, 2)
        ServerS   = [math]::Round($server, 2)
        TotalS    = [math]::Round($pg + $migrate + $server, 2)
    })

    # Stop again for the second run.
    & (Join-Path $root 'stop-bookorbit.ps1') | Out-Null
    Start-Sleep -Seconds 3
}

$results | Format-Table -AutoSize

# Leave the system running.
& (Join-Path $root 'start-bookorbit.ps1') | Out-Null
"services started again"
