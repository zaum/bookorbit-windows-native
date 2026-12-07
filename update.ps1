#Requires -Version 5.1
<#
.SYNOPSIS
    Installs a BookOrbit version in the native installation.

.DESCRIPTION
    Runs the full native update sequence with automatic rollback on failure:

      1. Read the current version and find the target release.
      2. Ask for approval unless -Force is given.
      3. Build the target version with build-release.ps1 (server, client, packages).
      4. Back up the database and the current app files.
      5. Stop the server, swap the app folder and apply the migrations.
      6. Start PostgreSQL and the server, then wait for the health endpoint.
      7. On any failure restore the previous app and database and start that again.
      8. Write the result to updater.state.json and the update log.

.PARAMETER Version
    Target version, for example 3.13.0. Defaults to the newest published release.

.PARAMETER Force
    Skip the approval prompt.

.PARAMETER DryRun
    Only report what would happen. Nothing is downloaded, stopped or changed.

.PARAMETER SkipBuild
    Use an app folder that was already built for this version, staged at
    .updater\app-<version>, instead of downloading and building again.

.PARAMETER SkipDatabaseBackup
    Do not dump the database before replacing the application files.

.EXAMPLE
    .\update.ps1

.EXAMPLE
    .\update.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$Version,
    [switch]$Force,
    [switch]$DryRun,
    [switch]$SkipBuild,
    [switch]$SkipDatabaseBackup
)

$ErrorActionPreference = 'Stop'

# ----------------------------------------------------------------- module loading
$moduleCandidates = @(@(
    (Join-Path $PSScriptRoot 'BookOrbit.NativeUpdater.psm1'),
    (Join-Path $PSScriptRoot 'updater\BookOrbit.NativeUpdater.psm1')
) | Where-Object { Test-Path -LiteralPath $_ })
if (-not $moduleCandidates) { throw "BookOrbit.NativeUpdater.psm1 was not found below $PSScriptRoot." }
Import-Module $moduleCandidates[0] -Force

$paths = Get-BoNativePaths
$config = Get-BoNativeConfig -ConfigPath $paths.ConfigFile
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$envValues = Read-BoEnvFile -Path $paths.EnvFile

$previousApp = $paths.AppPrevious
$backupDir = Join-Path $paths.Backup "update-$stamp"
$databaseDump = Join-Path $backupDir 'bookorbit.dump'
$buildStaging = Join-Path $paths.Work "app-$Version"
$healthTimeout = [int](Get-BoConfigValue -Config $config -Path 'update.healthTimeoutSeconds' -Default 240)
$keepBackups = [int](Get-BoConfigValue -Config $config -Path 'update.keepBackups' -Default 3)

$script:swapStarted = $false
$state = @{
    status    = 'unknown'
    step      = ''
    startedAt = (Get-Date).ToString('o')
}

# ----------------------------------------------------------------------- helpers
function Write-UpdateLog {
    param([string]$Message)

    New-Item -ItemType Directory -Path $paths.Logs -Force | Out-Null
    $line = '{0} {1}{2}' -f (Get-Date).ToString('s'), $Message, [Environment]::NewLine
    [System.IO.File]::AppendAllText((Join-Path $paths.Logs 'updater.log'), $line, (New-Object System.Text.UTF8Encoding($false)))
}

function Set-UpdateStep {
    param([string]$Step)

    $state['step'] = $Step
    Save-BoUpdateState -Path $paths.StateFile -Values $state
    Write-UpdateLog "step: $Step"
    Write-BoLog $Step
}

function Test-NetworkReachable {
    try {
        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromSeconds(5)
        $response = $client.GetAsync('https://api.github.com').GetAwaiter().GetResult()
        $client.Dispose()
        return $response.IsSuccessStatusCode
    } catch {
        return $false
    }
}

function Move-Folder {
    # Directory.Move renames the folder and fails when the target exists, which is exactly
    # the behaviour needed. Move-Item was avoided because PowerShell treats an existing
    # destination by nesting the source inside it, and a cleanup that silently failed then
    # left an empty folder behind.
    param([string]$Source, [string]$Target)

    if (-not (Test-Path -LiteralPath $Source)) { throw "Missing folder: $Source" }
    if (Test-Path -LiteralPath $Target) {
        Remove-Item -LiteralPath $Target -Recurse -Force
    }
    if (Test-Path -LiteralPath $Target) { throw "Could not clear $Target." }
    [System.IO.Directory]::Move($Source, $Target)
}

function Install-NewApp {
    param([string]$Source)

    # Park the current app for a rollback, then put the build in its place.
    Move-Folder -Source $paths.App -Target $previousApp
    if (-not (Test-Path -LiteralPath (Join-Path $previousApp 'dist'))) {
        throw "The current app was not parked correctly at $previousApp."
    }
    Write-UpdateLog "current app parked at $previousApp"

    # The build moves through a temporary name because the app path must be free.
    $incoming = Join-Path $paths.Work 'app-incoming'
    Move-Folder -Source $Source -Target $incoming
    Move-Folder -Source $incoming -Target $paths.App
    if (-not (Test-Path -LiteralPath (Join-Path $paths.App 'dist'))) {
        throw 'The new build did not arrive in the app folder.'
    }
    Write-UpdateLog "new app installed at $($paths.App)"

    # Rebuild the single-file bundle so the next start is fast. A failure here is not
    # fatal: the start script falls back to dist\main.js when the bundle is missing.
    $bundleTool = Join-Path $paths.Root 'tools\Build-Bundle.ps1'
    if (Test-Path -LiteralPath $bundleTool) {
        try {
            Write-UpdateLog 'building the server bundle'
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $bundleTool -Root $paths.Root | Out-Null
            if (Test-Path -LiteralPath (Join-Path $paths.App 'dist\bundle.js')) {
                Write-UpdateLog 'server bundle built'
            } else {
                Write-UpdateLog 'the bundle was not produced, the next start uses dist\main.js' 'WARN'
            }
        } catch {
            Write-UpdateLog "bundling failed: $($_.Exception.Message)" 'WARN'
        }
    }
}

function Restore-PreviousApp {
    if (-not (Test-Path -LiteralPath $previousApp)) {
        Write-UpdateLog "rollback: no previous app at $previousApp"
        return $false
    }
    Write-UpdateLog "rollback: restoring $previousApp -> $($paths.App)"

    if (Test-Path -LiteralPath $paths.App) {
        Move-Folder -Source $paths.App -Target (Join-Path $paths.Work 'app-broken')
        Write-UpdateLog 'rollback: failed app parked at .updater\app-broken'
    }
    Move-Folder -Source $previousApp -Target $paths.App
    if (-not (Test-Path -LiteralPath (Join-Path $paths.App 'dist'))) {
        throw "The previous app folder was not restored correctly at $($paths.App)."
    }
    Write-UpdateLog 'previous app folder restored'
    return $true
}

function Manage-Backups {
    $dirs = @(Get-ChildItem -LiteralPath $paths.Backup -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'update-*' } |
        Sort-Object Name -Descending)
    $dirs | Select-Object -Skip $keepBackups | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        Write-UpdateLog "pruned old backup: $($_.Name)"
    }
}

# ---------------------------------------------------------------- target release
try {
    Set-UpdateStep 'resolve target release'
    if ($Version) {
        $targetVersion = ($Version -replace '^[vV]', '')
        $targetTag = "v$targetVersion"
        $releaseBody = ''
        $releaseUrl = ''
    } else {
        $releases = @(Get-BoReleaseInfo -Config $config)
        if ($releases.Count -eq 0) { throw 'No published release matched the configured tag pattern.' }
        $targetVersion = $releases[0].Version
        $targetTag = $releases[0].Tag
        $releaseBody = $releases[0].Body
        $releaseUrl = $releases[0].HtmlUrl
    }
    $buildStaging = Join-Path $paths.Work "app-$targetVersion"
} catch {
    Set-UpdateStep 'resolve target release failed'
    Write-BoLog "Could not read the release list: $($_.Exception.Message)" 'ERROR'
    $state['status'] = 'error'
    Save-BoUpdateState -Path $paths.StateFile -Values $state
    exit 2
}

$currentVersion = Get-BoInstalledVersion -VersionFile $paths.VersionFile
$isDowngrade = (Compare-BoVersion -Left $targetVersion -Right $currentVersion) -lt 0

Write-Host ''
Write-Host "  Installed version : $currentVersion"
Write-Host "  Target version    : $targetVersion ($targetTag)"
Write-Host "  Installation      : $($paths.Root)"
if ($isDowngrade) { Write-Host '  This is a downgrade to an older release.' -ForegroundColor Yellow }
Write-Host ''

if ($DryRun) {
    Write-BoLog 'dry run: no build, no download, no service restart'
    Write-BoLog "would build $targetVersion and replace $($paths.App)"
    Write-BoLog "would back up the database to $($paths.Backup) and restart the services"
    exit 0
}

if (-not $Force) {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "Install BookOrbit $targetVersion (currently $currentVersion)?`n`nThe database is backed up first, the services restart and the previous version is restored automatically if anything fails.",
        'BookOrbit update',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2
    )
    if ($answer -ne 'Yes') {
        Write-BoLog 'update cancelled by the user'
        exit 1
    }
}

try {
    # ---------------------------------------------------------------------- build
    Set-UpdateStep "build $targetVersion"
    if ($SkipBuild) {
        if (-not (Test-Path -LiteralPath (Join-Path $buildStaging 'dist\main.js'))) {
            throw "No staged build found for $targetVersion ($buildStaging). Run again without -SkipBuild."
        }
        Write-BoLog "using the staged build in $buildStaging"
    } else {
        if (-not (Test-NetworkReachable)) { throw 'No network connection to GitHub is available.' }
        New-Item -ItemType Directory -Path $paths.Work -Force | Out-Null
        & (Join-Path $PSScriptRoot 'updater\build-release.ps1') -Version $targetVersion -Tag $targetTag -Destination $buildStaging -Root $paths.Root
    }

    # --------------------------------------------------------------------- backup
    Set-UpdateStep 'back up database and application'
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    Copy-Item -LiteralPath $paths.EnvFile -Destination (Join-Path $backupDir 'bookorbit.env') -Force
    Copy-Item -LiteralPath $paths.VersionFile -Destination (Join-Path $backupDir 'version.txt') -Force

    $dumpRequired = (-not $SkipDatabaseBackup) -and [bool](Get-BoConfigValue -Config $config -Path 'postgres.dumpBeforeUpdate' -Default $true)
    if ($dumpRequired) {
        try {
            Start-BoPostgres -Paths $paths
            Invoke-BoDatabaseDump -Paths $paths -Destination $databaseDump -Env $envValues
        } catch {
            Set-UpdateStep 'database backup failed'
            throw "The database backup failed, the update was not started: $($_.Exception.Message)"
        }
    }

    # ---------------------------------------------------------------------- swap
    Set-UpdateStep "stop services and install $targetVersion"
    Stop-BoServer
    $script:swapStarted = $true
    Install-NewApp -Source $buildStaging

    Push-Location -LiteralPath $paths.App
    try {
        node dist/scripts/migrate.js *>> (Join-Path $paths.Logs 'migrate.log')
        if ($LASTEXITCODE -ne 0) { throw 'Database migrations failed for the new version.' }
    } finally {
        Pop-Location
    }

    Set-Content -LiteralPath $paths.VersionFile -Value $targetVersion -Encoding ASCII

    # --------------------------------------------------------------------- start
    Set-UpdateStep "start $targetVersion"
    Start-BoPostgres -Paths $paths
    $healthy = Start-BoServer -Paths $paths -TimeoutSeconds $healthTimeout
    if (-not $healthy) { throw 'The new version did not answer the health check.' }

    Set-UpdateStep 'verify'
    $healthUrl = Get-BoHealthUrl -Env $envValues
    $health = Invoke-RestMethod -Uri $healthUrl -TimeoutSec 10
    if ($health.status -ne 'ok' -or $health.info.database.status -ne 'up') {
        throw 'The health check reported a database problem.'
    }

    $releaseNotes = @()
    if ($releaseBody) {
        foreach ($line in ($releaseBody -split "`r?`n")) {
            if ($line.Trim() -match '^[*-]\s+(.+)$') {
                $releaseNotes += (($Matches[1] -replace '\[([^\]]+)\]\([^)]*\)', '$1') -replace '\*\*|__|`', '').Trim()
            }
        }
    }

    $state['status'] = 'success'
    $state['version'] = $targetVersion
    $state['previousVersion'] = $currentVersion
    $state['releaseUrl'] = $releaseUrl
    $state['highlights'] = @($releaseNotes | Select-Object -First 12)
    $state['backup'] = $backupDir
    $state['finishedAt'] = (Get-Date).ToString('o')
    Save-BoUpdateState -Path $paths.StateFile -Values $state
    Write-UpdateLog "update finished: $currentVersion -> $targetVersion"

    Remove-Item -LiteralPath $previousApp -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $paths.Work 'app-broken') -Recurse -Force -ErrorAction SilentlyContinue
    Manage-Backups

    Write-BoLog "BookOrbit updated to $targetVersion."
    if (-not $Force) {
        Show-BoMessage -Message "BookOrbit was updated to $targetVersion."
    }
    exit 0
} catch {
    $failure = $_.Exception.Message
    Write-UpdateLog "update failed: $failure"
    Write-BoLog "Update failed: $failure" 'ERROR'
    Set-UpdateStep 'rollback'

    try {
        Stop-BoServer
        if ($script:swapStarted) {
            if (Restore-PreviousApp) {
                $restoreDb = [bool](Get-BoConfigValue -Config $config -Path 'postgres.restoreDatabaseOnRollback' -Default $true)
                if ($restoreDb -and (Test-Path -LiteralPath $databaseDump)) {
                    Start-BoPostgres -Paths $paths
                    Invoke-BoDatabaseRestore -Paths $paths -Source $databaseDump -Env $envValues
                }
                Set-Content -LiteralPath $paths.VersionFile -Value $currentVersion -Encoding ASCII
                Start-BoPostgres -Paths $paths
                $healthy = Start-BoServer -Paths $paths -TimeoutSeconds $healthTimeout
                if (-not $healthy) { Write-BoLog 'The previous version did not pass the health check after the rollback.' 'ERROR' }
            }
        } else {
            Write-UpdateLog 'rollback: the installation was not modified, nothing to restore'
        }
    } catch {
        Write-BoLog "Rollback problem: $($_.Exception.Message)" 'ERROR'
    }

    $state['status'] = 'failed'
    $state['error'] = $failure
    $state['finishedAt'] = (Get-Date).ToString('o')
    Save-BoUpdateState -Path $paths.StateFile -Values $state

    if (-not $Force) {
        Show-BoMessage -Message "The update to $targetVersion failed.`n`n$failure" -Kind Error
    }
    exit 1
}
