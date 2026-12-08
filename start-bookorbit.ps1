#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the native BookOrbit server in the background.

.DESCRIPTION
    Loads bookorbit.env, checks the services step by step (ports, stale process ids,
    PostgreSQL answers queries, the server answers the health endpoint), starts what is
    missing, applies pending migrations and starts the NestJS server as a detached Node
    process. Every failing step prints one readable line and exits non-zero, so callers
    (the desktop app, Task Scheduler) can report a concrete cause.

.PARAMETER TimeoutSeconds
    How long to wait for the health endpoint. Defaults to 180 seconds.

.PARAMETER Quiet
    Suppresses the progress messages; errors are still printed.
#>
[CmdletBinding()]
param(
    [int]$TimeoutSeconds = 180,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$App = Join-Path $Root 'app'
$EnvFile = Join-Path $Root 'bookorbit.env'
$LogDir = Join-Path $Root 'logs'
$OutLog = Join-Path $LogDir 'app.log'
$ErrLog = Join-Path $LogDir 'app.err.log'
$HealthUrl = 'http://127.0.0.1:3000/api/v1/health'
$PgPort = 5433
$ServerPort = 3000

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

$modulePath = Join-Path $Root 'updater\BookOrbit.NativeUpdater.psm1'
$paths = $null
if (Test-Path -LiteralPath $modulePath) {
    Import-Module $modulePath -Force
    try { $paths = Get-BoNativePaths -Root $Root } catch { $paths = $null }
}

$script:TimingStart = [System.Diagnostics.Stopwatch]::StartNew()
function Write-Timing {
    param([string]$Message)
    if ($env:BOOKORBIT_TIMING -eq '1') {
        Write-Host ("  timing {0,6:N2} s  {1}" -f $script:TimingStart.Elapsed.TotalSeconds, $Message)
    }
}

function Write-Step {
    param([string]$Message)
    Write-Timing $Message
    if (-not $Quiet) { Write-Host $Message }
}

function Write-Failure {
    param([string]$Message)
    Write-Host $Message -ForegroundColor Red
}

function Read-EnvFile {
    param([string]$Path)
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^\s*#' -or $line -notmatch '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') { continue }
        $values[$Matches[1]] = $Matches[2].Trim()
    }
    return $values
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

function Get-PostgresProcess {
    param([string]$PgData)

    $pidFile = Join-Path $PgData 'postmaster.pid'
    if (-not (Test-Path -LiteralPath $pidFile)) { return $null }
    $recordedPid = 0
    try { $recordedPid = [int]((Get-Content -LiteralPath $pidFile -TotalCount 1).Trim()) } catch { return $null }
    if ($recordedPid -le 0) { return $null }
    return Get-Process -Id $recordedPid -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -eq 'postgres' }
}

function Clear-StalePgPid {
    param([string]$PgData)

    $pidFile = Join-Path $PgData 'postmaster.pid'
    if (-not (Test-Path -LiteralPath $pidFile)) { return }
    if (Get-PostgresProcess -PgData $PgData) { return }
    if (Test-Port -Port $PgPort) {
        throw "Port $PgPort is open, but no PostgreSQL process holds the cluster in $PgData. Another program is using the port; close it and start BookOrbit again."
    }
    Write-Step "Removing a stale postmaster.pid (its process no longer exists)."
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
}

function Test-PgQuery {
    param([hashtable]$Env)

    $psql = Join-Path (Join-Path $Root 'pgsql\bin') 'psql.exe'
    if (-not (Test-Path -LiteralPath $psql)) { return $true }

    $databaseUrl = $Env['DATABASE_URL']
    if (-not $databaseUrl) { return $true }
    $user = 'bookorbit'
    $password = ''
    # The env file can contain more than one URL; take the first matching one.
    $match = [regex]::Matches("$databaseUrl", 'postgres(?:ql)?://([^:@/\s]+)(?::([^@\s]*))?@') | Select-Object -First 1
    if ($match) {
        $user = [System.Uri]::UnescapeDataString($match.Groups[1].Value)
        if ($match.Groups[2].Success) { $password = [System.Uri]::UnescapeDataString($match.Groups[2].Value) }
    }
    $previous = $env:PGPASSWORD
    $env:PGPASSWORD = $password
    try {
        # pg_isready is the cheap readiness check; psql confirms a real query answer.
        $isReady = Join-Path (Join-Path $Root 'pgsql\bin') 'pg_isready.exe'
        if (Test-Path -LiteralPath $isReady) {
            for ($i = 0; $i -lt 10; $i++) {
                $ready = & $isReady -h 127.0.0.1 -p $PgPort -q 2>&1
                if ($LASTEXITCODE -eq 0) { break }
                Start-Sleep -Milliseconds 500
            }
        }
        for ($i = 0; $i -lt 10; $i++) {
            $stdout = Join-Path $LogDir ("pg-query-{0}.out" -f $PID)
            $stderr = Join-Path $LogDir ("pg-query-{0}.err" -f $PID)
            try {
                $process = Start-Process -FilePath $psql `
                    -ArgumentList @('-h', '127.0.0.1', '-p', "$PgPort", '-U', $user, '-d', 'postgres',
                        '-w', '-v', 'ON_ERROR_STOP=1', '-tAc', 'select(1)') `
                    -RedirectStandardOutput $stdout -RedirectStandardError $stderr -NoNewWindow -PassThru
                $finished = $process.WaitForExit(5000)
                $answer = ''
                if (Test-Path -LiteralPath $stdout) { $answer = (Get-Content -LiteralPath $stdout -Raw -ErrorAction SilentlyContinue) }
                if ($finished -and $process.ExitCode -eq 0 -and "$answer".Trim() -eq '1') { return $true }
                # The exit code is not reliable after WaitForExit on every PowerShell host;
                # the plain answer is, so accept it when the process finished.
                if ($finished -and "$answer".Trim() -eq '1') { return $true }
                $errorText = ''
                if (Test-Path -LiteralPath $stderr) { $errorText = "$(Get-Content -LiteralPath $stderr -Raw -ErrorAction SilentlyContinue)".Trim() }
                Write-Step ("Database check attempt {0}: finished={1} exit={2} answer='{3}' error='{4}'" -f `
                    ($i + 1), $finished, $process.ExitCode, "$answer".Trim(), $errorText)
                if (-not $finished) {
                    Write-Step 'The database check did not finish in 5 seconds; stopping it and trying again.'
                    Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                }
            } catch {
                # keep trying until the server reports ready
            } finally {
                Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
            }
            Start-Sleep -Milliseconds 700
        }
        return $false
    } finally {
        $env:PGPASSWORD = $previous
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

function Get-ServerProcess {
    # The pid file answers this in milliseconds. A WMI query takes seconds on a busy
    # machine, so it is only used when the pid file is missing or stale.
    $pidFile = Join-Path $LogDir 'server.pid'
    if (Test-Path -LiteralPath $pidFile) {
        $recorded = 0
        try { $recorded = [int]((Get-Content -LiteralPath $pidFile -TotalCount 1).Trim()) } catch { $recorded = 0 }
        if ($recorded -gt 0) {
            $process = Get-Process -Id $recorded -ErrorAction SilentlyContinue
            if ($process -and $process.ProcessName -eq 'node') {
                return [pscustomobject]@{ ProcessId = $process.Id }
            }
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    }

    $processes = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'dist[\\/](main|bundle)\.js' })
    if ($processes.Count -eq 0) { return $null }
    return $processes[0]
}

function Save-ServerPid {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return }
    [System.IO.File]::WriteAllText((Join-Path $LogDir 'server.pid'), "$ProcessId`r`n",
        (New-Object System.Text.UTF8Encoding($false)))
}

function Start-MolyProvider {
    # Optional: the provider is a separate service, and BookOrbit works without it.
    $providerScript = Join-Path $Root 'providers\start-moly-provider.ps1'
    if (-not (Test-Path -LiteralPath $providerScript)) { return }
    try {
        & $providerScript -Quiet
        if ($LASTEXITCODE -ne 0) {
            Write-Step 'The moly.hu provider did not start; BookOrbit runs without it.'
        }
    } catch {
        Write-Step "The moly.hu provider was not started: $($_.Exception.Message)"
    }
}

function Get-LogTail {
    param([string]$Path, [int]$Lines = 6)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Get-Content -LiteralPath $Path -Tail $Lines -ErrorAction SilentlyContinue |
        Where-Object { $_.Trim() } | ForEach-Object { '  ' + $_.Trim() })
}

if (-not (Test-Path -LiteralPath $EnvFile)) {
    Write-Failure "bookorbit.env is missing in $Root. Copy bookorbit.env.example and fill in the secrets."
    exit 1
}

if (Test-Health) {
    $existing = Get-ServerProcess
    if ($existing) { Save-ServerPid -ProcessId $existing.ProcessId }
    # The server can already be up from an earlier run while the provider is not, so the
    # provider is ensured here too.
    Start-MolyProvider
    Write-Step 'BookOrbit is already running.'
    exit 0
}

Write-Timing 'env file read next'
$envValues = Read-EnvFile -Path $EnvFile
Write-Timing 'env file read done'
foreach ($key in $envValues.Keys) {
    [Environment]::SetEnvironmentVariable($key, $envValues[$key], 'Process')
}

Write-Timing 'before cluster check'
$pgData = Join-Path $Root 'pgdata'
if (-not (Test-Path -LiteralPath (Join-Path $pgData 'PG_VERSION'))) {
    Write-Failure "The database cluster is missing: $pgData"
    exit 1
}

try {
    if (Test-Port -Port $ServerPort) {
        $running = Get-ServerProcess
        if (-not $running) {
            throw "Port $ServerPort is open, but no BookOrbit server process is running. Another program is using the port; close it and start BookOrbit again."
        }
        Write-Step "The BookOrbit server is starting up (PID $($running.ProcessId))."
    }

    if (-not (Get-PostgresProcess -PgData $pgData) -and -not (Test-Port -Port $PgPort)) {
        Clear-StalePgPid -PgData $pgData
    }

    if (-not (Test-Port -Port $PgPort)) {
        Write-Step 'Starting PostgreSQL...'
        & (Join-Path $Root 'start-postgres.ps1')
        if ($LASTEXITCODE -ne 0) {
            Write-Failure "PostgreSQL did not start. See $pgData and logs\postgres.log."
            exit 1
        }
    }

    if (-not (Test-PgQuery -Env $envValues)) {
        Write-Failure "PostgreSQL accepts connections on port $PgPort, but does not answer queries. See logs\postgres.log."
        exit 1
    }

    if (-not (Get-ServerProcess)) {
        Write-Step 'Applying database migrations...'
        Push-Location -LiteralPath $App
        try {
            node dist/scripts/migrate.js *>> (Join-Path $LogDir 'migrate.log')
            if ($LASTEXITCODE -ne 0) {
                Write-Failure "Database migration failed. See logs\migrate.log."
                foreach ($line in (Get-LogTail -Path (Join-Path $LogDir 'migrate.log'))) { Write-Host $line }
                exit 1
            }
        } finally {
            Pop-Location
        }

        Write-Step 'Starting the BookOrbit server...'
        $node = (Get-Command node -ErrorAction SilentlyContinue)
        if (-not $node) {
            Write-Failure 'Node.js was not found on PATH. Install Node.js 24 or add it to PATH.'
            exit 1
        }

        # A prebuilt single-file bundle starts in seconds: Node opens one file instead of
        # tens of thousands of module files. It is used only while it is not older than
        # the sources it was built from.
        $entry = 'dist/main.js'
        $bundle = Join-Path $App 'dist\bundle.js'
        $mainJs = Join-Path $App 'dist\main.js'
        if ((Test-Path -LiteralPath $bundle) -and (Test-Path -LiteralPath $mainJs)) {
            $bundleTime = (Get-Item -LiteralPath $bundle).LastWriteTimeUtc
            $mainTime = (Get-Item -LiteralPath $mainJs).LastWriteTimeUtc
            if ($bundleTime -ge $mainTime) {
                $entry = 'dist/bundle.js'
                Write-Step 'Using the prebuilt server bundle.'
            } else {
                Write-Step 'The server bundle is older than the sources, starting normally.'
            }
        }

        # The launcher shell must not kill the server when it exits: start it detached.
        $started = Start-Process -FilePath $node.Source `
            -ArgumentList @($entry) `
            -WorkingDirectory $App `
            -WindowStyle Hidden `
            -RedirectStandardOutput $OutLog `
            -RedirectStandardError $ErrLog `
            -PassThru
        $started.PriorityClass = 'Normal'
        Save-ServerPid -ProcessId $started.Id
    }

    # The metadata provider runs beside the server and is optional: a failure here is
    # reported but does not fail the start, BookOrbit works without the moly.hu source.
    Start-MolyProvider

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $knownPid = 0
    $running = Get-ServerProcess
    if ($running) { $knownPid = $running.ProcessId }
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 1000
        if (Test-Health) {
            $running = Get-ServerProcess
            if ($running) { Save-ServerPid -ProcessId $running.ProcessId }
            Write-Step 'BookOrbit started.'
            exit 0
        }
        $alive = $false
        if ($knownPid -gt 0) {
            $alive = [bool](Get-Process -Id $knownPid -ErrorAction SilentlyContinue)
        } else {
            $found = Get-ServerProcess
            if ($found) { $knownPid = $found.ProcessId; $alive = $true }
        }
        if (-not $alive) {
            # The parent (launcher, app) already went away: stop everything this run started.
            Write-Failure 'The BookOrbit server stopped before it was healthy. Stopping the database too.'
            foreach ($line in (Get-LogTail -Path $ErrLog)) { Write-Host $line }
            if (Test-Port -Port $PgPort) {
                & (Join-Path $Root 'stop-bookorbit.ps1') -Quiet
            }
            exit 1
        }
    }

    Write-Failure "BookOrbit did not answer within $TimeoutSeconds seconds. See logs\app.err.log."
    foreach ($line in (Get-LogTail -Path $ErrLog)) { Write-Host $line }
    exit 1
} catch {
    Write-Failure $_.Exception.Message
    exit 1
}
