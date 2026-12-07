#Requires -Version 5.1
<#
.SYNOPSIS
    Rolls the native BookOrbit installation back to an earlier release.

.DESCRIPTION
    Lists the versions that were installed before and reinstalls one of them with
    update.ps1. The current application is backed up first, so a rollback is itself
    reversible.

.PARAMETER List
    List the rollback targets and exit.

.PARAMETER Version
    Version to roll back to. Defaults to the most recent updater.state.json entry.
#>
[CmdletBinding()]
param(
    [switch]$List,
    [string]$Version
)

$ErrorActionPreference = 'Stop'

Get-Module | Where-Object { $_.Name -eq 'BookOrbit.NativeUpdater' } | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'BookOrbit.NativeUpdater.psm1') -Force

$paths = Get-BoNativePaths
$state = Get-BoUpdateState -Path $paths.StateFile
$current = Get-BoInstalledVersion -VersionFile $paths.VersionFile

$history = New-Object System.Collections.Generic.List[object]
if ($state -and $state.history) {
    foreach ($entry in @($state.history)) {
        if ($entry.version -and $entry.version -ne $current) {
            if (-not ($history | Where-Object { $_.version -eq $entry.version })) { $history.Add($entry) }
        }
    }
}
if ($state -and $state.previousVersion -and $state.previousVersion -ne $current) {
    if (-not ($history | Where-Object { $_.version -eq $state.previousVersion })) {
        $history.Add([pscustomobject]@{ version = $state.previousVersion; at = $state.finishedAt })
    }
}

if ($List -or -not $Version) {
    Write-Host "Installed version: $current"
    if ($history.Count -eq 0) {
        Write-Host 'No rollback target is recorded yet.'
        exit 0
    }
    $history | Format-Table -AutoSize
    if ($List) { exit 0 }
    $Version = $history[0].version
    Write-Host "Rolling back to $Version."
}

Write-BoLog "rolling back from $current to $Version"

# update.ps1 keeps the state file, so remember the previous versions here.
if ($state -and $state.history) {
    $keep = @($state.history)
} else {
    $keep = @()
}
if ($state -and $state.previousVersion) {
    $keep += [pscustomobject]@{ version = $state.previousVersion; at = $state.finishedAt }
}

& (Join-Path $PSScriptRoot 'update.ps1') -Version $Version -Force

$exitCode = $LASTEXITCODE
if ($exitCode -eq 0) {
    Save-BoUpdateState -Path $paths.StateFile -Values @{
        previousVersion = $current
        history         = @($keep | Select-Object -First 10)
    }
}
exit $exitCode
