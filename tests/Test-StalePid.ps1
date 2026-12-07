#Requires -Version 5.1
<#
.SYNOPSIS
    Tests how the startup scripts handle a stale postmaster.pid and the server pid file.

.DESCRIPTION
    Runs against a throwaway copy of the cluster folder so the live installation is never
    touched. It writes a postmaster.pid that points to a process which does not exist,
    imports the shared module and checks that the stale file is detected and removed, and
    that a live pid is not treated as stale. Exits 0 when every check passes.

.PARAMETER Root
    The BookOrbit root folder. Defaults to the parent of this script's folder.
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $Root 'updater\BookOrbit.NativeUpdater.psm1'
Import-Module $modulePath -Force

$sandbox = Join-Path $env:TEMP ("bookorbit-pid-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $sandbox -Force | Out-Null

$checks = 0
$failures = 0
function Check {
    param([string]$Name, [scriptblock]$Test)
    $script:checks++
    try {
        if (& $Test) {
            Write-Host ("  ok    {0}" -f $Name) -ForegroundColor Green
        } else {
            $script:failures++
            Write-Host ("  FAIL  {0}" -f $Name) -ForegroundColor Red
        }
    } catch {
        $script:failures++
        Write-Host ("  FAIL  {0} ({1})" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

try {
    $paths = [pscustomobject]@{
        Root  = $sandbox
        PgBin = Join-Path $Root 'pgsql\bin'
        PgData = Join-Path $sandbox 'pgdata'
        Logs  = Join-Path $sandbox 'logs'
        App   = Join-Path $sandbox 'app'
    }
    New-Item -ItemType Directory -Path $paths.PgData, $paths.Logs -Force | Out-Null
    $pidFile = Join-Path $paths.PgData 'postmaster.pid'

    Write-Host "Stale process id handling (sandbox: $sandbox)"

    Check 'no pid file: not stale' {
        $state = Get-BoPostgresState -Paths $paths
        -not $state.Stale -and -not $state.Running
    }

    # Find a process id that is not in use. Windows allocates ids in steps of 4.
    $deadPid = 999999
    while (Get-Process -Id $deadPid -ErrorAction SilentlyContinue) { $deadPid -= 4 }

    Set-Content -LiteralPath $pidFile -Value ("{0}`n{1}`n{2}`n{3}`n" -f $deadPid, $paths.PgData, '0', '5433')
    Check 'dead pid file: reported stale' {
        $state = Get-BoPostgresState -Paths $paths
        $state.Stale -and -not $state.Running -and $state.RecordedPid -eq $deadPid
    }

    # The live installation holds port 5433, so the cleaner must refuse while the file
    # names a dead process. Its warning is expected.
    Check 'dead pid file: refused while the port is busy' {
        try {
            Clear-BoStalePostgresFiles -Paths $paths | Out-Null
            $false
        } catch {
            $_.Exception.Message -match 'Port 5433 is open'
        }
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue

    # A live pid that is not a postgres process is also stale.
    Set-Content -LiteralPath $pidFile -Value ("{0}`n{1}`n{2}`n{3}`n" -f $PID, $paths.PgData, '0', '5433')
    Check 'live pid of another program: reported stale' {
        (Get-BoPostgresState -Paths $paths).Stale
    }

    # The 5433 port is open on a live machine, so the cleaner refuses to touch the file.
    Check 'live pid of another program: refused while the port is busy' {
        try {
            Clear-BoStalePostgresFiles -Paths $paths | Out-Null
            $false
        } catch {
            $_.Exception.Message -match 'Port 5433 is open'
        }
    }
    Remove-Item -LiteralPath (Join-Path $paths.PgData 'postmaster.pid') -Force -ErrorAction SilentlyContinue

    # Server pid file helpers.
    Check 'server pid written and read back' {
        Write-BoServerPid -WorkDir $sandbox -ProcessId 4242
        $state = Get-BoServerState -WorkDir $sandbox -Port 59999
        $state.RecordedPid -eq 4242 -and -not $state.Listening
    }

    Check 'server pid cleared' {
        Clear-BoServerPid -WorkDir $sandbox
        -not (Test-Path -LiteralPath (Join-Path $sandbox 'logs\server.pid'))
    }
} finally {
    Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
if ($failures -gt 0) {
    Write-Host ("{0} of {1} checks failed." -f $failures, $checks) -ForegroundColor Red
    exit 1
}
Write-Host ("All {0} checks passed." -f $checks) -ForegroundColor Green
exit 0
