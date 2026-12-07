#Requires -Version 5.1
<#
.SYNOPSIS
    Checks whether a newer BookOrbit release exists. Never changes anything.

.DESCRIPTION
    Reads the published releases of the configured repository, compares the newest
    with the installed version and writes the result for the desktop app.

    Exit codes:
        0  up to date, or checks are disabled
        10 update available
        2  the check failed (offline, misconfigured)

.PARAMETER Json
    Print the result as JSON (used by the desktop app).

.PARAMETER Force
    Check even when checks are disabled in updater.config.json.

.PARAMETER Notify
    Show a desktop message box when an update is available.
#>
[CmdletBinding()]
param(
    [switch]$Json,
    [switch]$Force,
    [switch]$Notify
)

$ErrorActionPreference = 'Stop'

Get-Module | Where-Object { $_.Name -eq 'BookOrbit.NativeUpdater' } | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'BookOrbit.NativeUpdater.psm1') -Force

$paths = Get-BoNativePaths
$payload = [ordered]@{
    status         = 'unknown'
    app            = 'BookOrbit'
    currentVersion = ''
    newVersion     = ''
    highlights     = @()
    releaseUrl     = ''
    checkedAt      = (Get-Date).ToString('o')
    message        = ''
}
$exitCode = 0

try {
    $config = Get-BoNativeConfig -ConfigPath $paths.ConfigFile
    $payload['currentVersion'] = Get-BoInstalledVersion -VersionFile $paths.VersionFile

    $enabled = [bool](Get-BoConfigValue -Config $config -Path 'check.enabled' -Default $true)
    if (-not $enabled -and -not $Force) {
        $payload['status'] = 'disabled'
    } else {
        $releases = @(Get-BoReleaseInfo -Config $config)
        $current = $payload['currentVersion']

        $newer = @($releases | Where-Object {
            (Compare-BoVersion -Left $_.Version -Right $current) -gt 0
        } | Sort-Object { (ConvertTo-BoSemVer $_.Version)[0] }, { (ConvertTo-BoSemVer $_.Version)[1] }, { (ConvertTo-BoSemVer $_.Version)[2] })

        if ($newer.Count -gt 0) {
            $latest = $newer[-1]
            $payload['status'] = 'update-available'
            $payload['newVersion'] = $latest.Version
            $payload['releaseUrl'] = $latest.HtmlUrl
            $payload['highlights'] = @(Get-BoReleaseSummary -Bodies @($latest.Body))
            $exitCode = 10
        } else {
            $payload['status'] = 'up-to-date'
        }
    }
} catch {
    $payload['status'] = 'error'
    $payload['message'] = $_.Exception.Message
    $exitCode = 2
}

$payload['checkedAt'] = (Get-Date).ToString('o')
Save-BoUpdateState -Path $paths.StateFile -Values @{
    check = $payload
}

if ($Json) {
    $payload | ConvertTo-Json -Depth 5
} else {
    switch ($payload['status']) {
        'update-available' {
            Write-Host ("{0}: update available {1} -> {2}" -f $payload['app'], $payload['currentVersion'], $payload['newVersion']) -ForegroundColor Cyan
            foreach ($item in $payload['highlights']) { Write-Host ("  - " + $item) }
        }
        'up-to-date' {
            Write-Host ("{0} {1} is up to date." -f $payload['app'], $payload['currentVersion']) -ForegroundColor Green
        }
        'disabled' {
            Write-Host 'Update checks are disabled in updater.config.json.' -ForegroundColor Yellow
        }
        default {
            Write-Host ("Update check failed: " + $payload['message']) -ForegroundColor Red
        }
    }
}

if ($Notify -and $payload['status'] -eq 'update-available') {
    $text = "BookOrbit $($payload['newVersion']) is available (installed: $($payload['currentVersion']))."
    if ($payload['highlights'].Count -gt 0) {
        $text += "`n`n" + (($payload['highlights'] | Select-Object -First 8 | ForEach-Object { "- $_" }) -join "`n")
    }
    $text += "`n`nRun update.ps1 to install it."
    Show-BoMessage -Message $text
}

exit $exitCode
