#Requires -Version 5.1
<#
.SYNOPSIS
    Verifies the native BookOrbit installation and updater.

.DESCRIPTION
    Checks the files, the module syntax, the configuration, the version handling,
    the release feed against GitHub and the health of the running services.
    Exits with 0 when everything is in order and 1 otherwise.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'

$root = Split-Path -Parent $PSScriptRoot
$failures = 0
$checks = 0

function Check {
    param([string]$Name, [scriptblock]$Test)

    $script:checks++
    try {
        $ok = & $Test
    } catch {
        $ok = $false
        $message = $_.Exception.Message
    }
    if ($ok) {
        Write-Host ("  ok    {0}" -f $Name) -ForegroundColor Green
    } else {
        $script:failures++
        Write-Host ("  FAIL  {0}{1}" -f $Name, $(if ($message) { " ($message)" } else { '' })) -ForegroundColor Red
    }
}

Write-Host "BookOrbit native installation test: $root"

Check 'app\dist\main.js exists' { Test-Path (Join-Path $root 'app\dist\main.js') }
Check 'app\dist\scripts\migrate.js exists' { Test-Path (Join-Path $root 'app\dist\scripts\migrate.js') }
Check 'app\public\index.html exists' { Test-Path (Join-Path $root 'app\public\index.html') }
Check 'app\node_modules\pg exists' { Test-Path (Join-Path $root 'app\node_modules\pg\package.json') }
Check 'pgsql\bin\pg_ctl.exe exists' { Test-Path (Join-Path $root 'pgsql\bin\pg_ctl.exe') }
Check 'pgdata is initialised' { Test-Path (Join-Path $root 'pgdata\PG_VERSION') }
Check 'bookorbit.env exists' { Test-Path (Join-Path $root 'bookorbit.env') }
Check 'version.txt exists' { Test-Path (Join-Path $root 'version.txt') }

foreach ($script in 'start-postgres.ps1', 'start-bookorbit.ps1', 'stop-bookorbit.ps1', 'update.ps1', 'updater\build-release.ps1', 'updater\check-update.ps1', 'updater\rollback.ps1', 'updater\register-daily-check.ps1') {
    $path = Join-Path $root $script
    Check "syntax: $script" {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors) | Out-Null
        $errors.Count -eq 0
    }
}

$modulePath = Join-Path $root 'updater\BookOrbit.NativeUpdater.psm1'
Check 'syntax: BookOrbit.NativeUpdater.psm1' {
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($modulePath, [ref]$null, [ref]$errors) | Out-Null
    $errors.Count -eq 0
}

Import-Module $modulePath -Force

Check 'module loads' { [bool](Get-Command Compare-BoVersion -ErrorAction SilentlyContinue) }
Check 'semantic version compare: newer' { (Compare-BoVersion -Left '3.13.0' -Right '3.12.0') -eq 1 }
Check 'semantic version compare: older' { (Compare-BoVersion -Left '3.4.0' -Right '3.12.0') -eq -1 }
Check 'semantic version compare: equal with v prefix' { (Compare-BoVersion -Left 'v3.12.0' -Right '3.12.0') -eq 0 }
Check 'invalid version rejected' { try { Compare-BoVersion -Left 'x' -Right '1.0.0' | Out-Null; $false } catch { $true } }

Check 'config file is valid JSON' {
    $config = Get-BoNativeConfig -ConfigPath (Join-Path $root 'updater.config.json')
    [bool]$config.repository
}
Check 'config uses HTTPS' {
    $config = Get-BoNativeConfig -ConfigPath (Join-Path $root 'updater.config.json')
    ([string](Get-BoConfigValue -Config $config -Path 'apiUrl' -Default '')).StartsWith('https://') -and
    ([string](Get-BoConfigValue -Config $config -Path 'build.downloadUrl' -Default '')).StartsWith('https://')
}

Check 'installed version is readable' { (Get-BoInstalledVersion -VersionFile (Join-Path $root 'version.txt')) -match '^\d+\.\d+\.\d+$' }

Check 'database settings parse from the env file' {
    $envValues = Read-BoEnvFile -Path (Join-Path $root 'bookorbit.env')
    $db = Get-BoDatabaseSettings -Env $envValues
    $db.User -and $db.Name -and $db.Port -gt 0
}

Check 'release feed answers' {
    $config = Get-BoNativeConfig -ConfigPath (Join-Path $root 'updater.config.json')
    @(Get-BoReleaseInfo -Config $config).Count -gt 0
}

Check 'health endpoint is up' {
    $envValues = Read-BoEnvFile -Path (Join-Path $root 'bookorbit.env')
    Test-BoHealth -Url (Get-BoHealthUrl -Env $envValues)
}

Check 'scheduled task registered' {
    [bool](Get-ScheduledTask -TaskName (New-BoScheduledTaskName) -ErrorAction SilentlyContinue)
}

Write-Host ''
if ($failures -eq 0) {
    Write-Host "All $checks checks passed." -ForegroundColor Green
    exit 0
}
Write-Host "$failures of $checks checks failed." -ForegroundColor Red
exit 1
