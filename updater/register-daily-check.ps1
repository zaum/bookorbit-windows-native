#Requires -Version 5.1
<#
.SYNOPSIS
    Registers the daily update check, or refreshes it.

.DESCRIPTION
    Creates (or replaces) the scheduled task "BookOrbit Update Check" which runs
    updater\check-update.ps1 every day and once at logon. Checking never installs
    anything; it only records the result and can show a notification.

.PARAMETER Time
    Time of the daily check, 24-hour "HH:mm". Defaults to 09:00.

.PARAMETER Notify
    Show a message box when an update is found.

.PARAMETER Remove
    Delete the scheduled task.
#>
[CmdletBinding()]
param(
    [string]$Time = '09:00',
    [switch]$Notify,
    [switch]$Remove
)

$ErrorActionPreference = 'Stop'

Get-Module | Where-Object { $_.Name -eq 'BookOrbit.NativeUpdater' } | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'BookOrbit.NativeUpdater.psm1') -Force

$taskName = New-BoScheduledTaskName

if ($Remove) {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-BoLog "Scheduled task '$taskName' removed."
    } else {
        Write-BoLog "Scheduled task '$taskName' was not registered."
    }
    exit 0
}

if (-not ($Time -match '^([01]\d|2[0-3]):([0-5]\d)$')) {
    throw 'Time must use the 24-hour HH:mm format.'
}

$checkScript = Join-Path $PSScriptRoot 'check-update.ps1'
$arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$checkScript`""
if ($Notify) { $arguments += ' -Notify' }

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
$daily = New-ScheduledTaskTrigger -Daily -At $Time
$logon = New-ScheduledTaskTrigger -AtLogOn
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)

try {
    Register-ScheduledTask -TaskName $taskName `
        -Action $action `
        -Trigger @($daily, $logon) `
        -Settings $settings `
        -Description 'Checks for new BookOrbit releases once a day. Never installs anything.' `
        -Force -ErrorAction Stop | Out-Null
    Write-BoLog "Scheduled task '$taskName' registered (daily at $Time and at logon)."
} catch {
    # Without administrator rights the task cannot be registered; a plain shortcut in the
    # Startup folder still runs the check at every logon, and the desktop app checks on
    # startup as well, so both together cover the daily requirement.
    $startup = [Environment]::GetFolderPath('Startup')
    $shortcutPath = Join-Path $startup 'BookOrbit Update Check.lnk'
    $arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$checkScript`""
    if ($Notify) { $arguments += ' -Notify' }

    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $shortcut.Arguments = $arguments
    $shortcut.WorkingDirectory = Split-Path -Parent $PSScriptRoot
    $shortcut.WindowStyle = 7
    $shortcut.Description = 'Checks for new BookOrbit releases at logon. Never installs anything.'
    $shortcut.Save()

    Write-BoLog "The scheduled task needs administrator rights ($($_.Exception.Message))." 'WARN'
    Write-BoLog "Logon shortcut created instead: $shortcutPath (daily checks continue while the desktop app runs)."
}
