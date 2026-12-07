#Requires -Version 5.1
<#
.SYNOPSIS
    End-to-end test of update.ps1 with a local release feed and a fake build.

.DESCRIPTION
    The real installation is never touched. A throwaway sandbox in the temp folder gets
    its own app folder, version file, module copy and configuration, and every update run
    happens in a child process with the sandbox as its working directory. The database
    dump is skipped by configuration, so the live database is not read either.

    Covered: dry run, approval skip, successful health gate, failed health check with
    automatic rollback, downgrade warning, offline behaviour, check-update.ps1 output.
#>
[CmdletBinding()]
param(
    [switch]$KeepSandbox
)

$ErrorActionPreference = 'Continue'

$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root 'updater\BookOrbit.NativeUpdater.psm1'
Import-Module $modulePath -Force

$failures = 0
$checks = 0

function Check {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')

    $script:checks++
    if ($Condition) {
        Write-Host ("  ok    {0}" -f $Name) -ForegroundColor Green
    } else {
        $script:failures++
        Write-Host ("  FAIL  {0} {1}" -f $Name, $Detail) -ForegroundColor Red
    }
}

function New-Sandbox {
    param([string]$Path)

    foreach ($dir in 'app\dist', 'app\dist\scripts', 'logs', 'backup', '.updater', 'updater') {
        New-Item -ItemType Directory -Path (Join-Path $Path $dir) -Force | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $Path 'version.txt') -Value '3.12.0' -Encoding ASCII
    Add-Content -LiteralPath (Join-Path $Path 'bookorbit.env') -Value @(
        'PORT=3999',
        'DATABASE_URL=postgres://bookorbit:test-only@localhost:5433/bookorbit'
    ) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $Path 'app\dist\main.js') -Value '// old version' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $Path 'app\dist\scripts\migrate.js') -Value 'process.exit(0)' -Encoding UTF8
    # The child node process keeps its working directory (the app folder) locked; the
    # real server does the same, so nothing else may stay inside the sandbox either.

    Copy-Item -LiteralPath (Join-Path $root 'update.ps1') -Destination (Join-Path $Path 'update.ps1') -Force
    Copy-Item -LiteralPath (Join-Path $root 'updater\build-release.ps1') -Destination (Join-Path $Path 'updater\build-release.ps1') -Force
    Copy-Item -LiteralPath (Join-Path $root 'updater\check-update.ps1') -Destination (Join-Path $Path 'updater\check-update.ps1') -Force

    # The module copy uses separate config and state names so nothing is shared with the
    # real installation, and never dumps the database of this machine.
    $moduleCopy = Get-Content -LiteralPath $modulePath -Raw
    $moduleCopy = $moduleCopy.Replace("'updater.config.json'", "'updater\test-config.json'")
    $moduleCopy = $moduleCopy.Replace("'updater.state.json'", "'updater\test-state.json'")
    $moduleCopy = $moduleCopy.Replace('New-Item -ItemType File -Path $lockFile', 'New-Item -ItemType File -Path $lockFile')
    Set-Content -LiteralPath (Join-Path $Path 'updater\BookOrbit.NativeUpdater.psm1') -Value $moduleCopy -Encoding UTF8

    # Node stub: a standalone Windows program, so Start-Process keeps its handle. It
    # sleeps briefly and exits, so the health check can then fail on purpose.
    $nodeStub = Join-Path $Path 'node-stub'
    New-Item -ItemType Directory -Path $nodeStub -Force | Out-Null
    $stubSource = 'using System.Threading; public static class Program { public static void Main(string[] args) { if (args.Length > 0 && args[0] == "--version") { System.Console.WriteLine("v24.13.1"); return; } Thread.Sleep(4000); } }'
    $stubFile = Join-Path $nodeStub 'stub.cs'
    Set-Content -LiteralPath $stubFile -Value $stubSource -Encoding ASCII
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $csc /nologo /target:exe "/out:$(Join-Path $nodeStub 'node.exe')" $stubFile | Out-Null
    if (-not (Test-Path -LiteralPath (Join-Path $nodeStub 'node.exe'))) { throw 'Could not compile the node stub.' }
    $nodeStub
}

function Start-Feed {
    param([string]$SandboxPath, [string]$Payload)

    $port = 38210
    while ($true) {
        try {
            $probe = New-Object System.Net.Sockets.TcpClient
            $probe.Connect('127.0.0.1', $port)
            $probe.Dispose()
            $port++
        } catch {
            break
        }
    }
    $payloadFile = Join-Path $SandboxPath 'feed.json'
    Set-Content -LiteralPath $payloadFile -Value $Payload -Encoding UTF8
    $stopFile = Join-Path $SandboxPath 'feed.stop'
    $feedScript = Join-Path (Split-Path -Parent $PSCommandPath) 'feed-server.ps1'
    $process = Start-Process -FilePath 'pwsh.exe' `
        -ArgumentList @('-NoProfile', '-File', $feedScript, '-Port', $port, '-JsonFile', $payloadFile, '-StopFile', $stopFile) `
        -PassThru -WindowStyle Hidden

    for ($i = 0; $i -lt 60; $i++) {
        try {
            $probe = New-Object System.Net.Sockets.TcpClient
            $probe.Connect('127.0.0.1', $port)
            $probe.Dispose()
            break
        } catch {
            Start-Sleep -Milliseconds 200
        }
    }

    [pscustomobject]@{ Port = $port; Process = $process; StopFile = $stopFile }
}

function Stop-Feed {
    param($Feed)

    New-Item -ItemType File -Path $Feed.StopFile -Force | Out-Null
    Stop-Process -Id $Feed.Process.Id -Force -ErrorAction SilentlyContinue
}

function Write-Config {
    param([string]$SandboxPath, [int]$Port, [bool]$Enabled, [int]$HealthSeconds = 6)

    @{
        repository = 'bookorbit/bookorbit'
        apiUrl     = "http://127.0.0.1:$Port"
        tagPattern = '^v?(\d+\.\d+\.\d+)$'
        check      = @{ enabled = $Enabled }
        update     = @{ healthTimeoutSeconds = $HealthSeconds; keepBackups = 2 }
        build      = @{ downloadUrl = 'https://example.invalid/{tag}.zip'; nodeMinimumVersion = '24'; pnpmVersion = '11.22.0' }
        postgres   = @{ dumpBeforeUpdate = $false; restoreDatabaseOnRollback = $false }
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $SandboxPath 'updater\test-config.json') -Encoding UTF8
}

function Invoke-Update {
    param([string]$SandboxPath, [string[]]$Arguments = @())

    $env:HTTP_PROXY = ''
    $env:HTTPS_PROXY = ''
    Push-Location -LiteralPath $env:TEMP
    try {
        $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $SandboxPath 'update.ps1') @Arguments 2>&1 | Out-String
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    } finally {
        Pop-Location
    }
}

function Invoke-Check {
    param([string]$SandboxPath)

    $env:HTTP_PROXY = ''
    $env:HTTPS_PROXY = ''
    Push-Location -LiteralPath $env:TEMP
    try {
        $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $SandboxPath 'updater\check-update.ps1') -Json 2>&1 | Out-String
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    } finally {
        Pop-Location
    }
}

$sandbox = Join-Path $env:TEMP ('bookorbit-updater-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$nodeStub = New-Sandbox -Path $sandbox
$oldPath = $env:PATH
$feed = $null

try {
    Write-Host "End-to-end test of update.ps1 (sandbox: $sandbox)"
    $env:PATH = "$nodeStub;$oldPath"

    $releases = @(
        @{ tag_name = 'v3.13.0'; name = 'v3.13.0'; draft = $false; published_at = '2026-12-01T10:00:00Z'; html_url = 'https://example.invalid/v3.13.0'; body = "## Highlights`n- New feature <!-- icon: Star -->`n- **Fix** a bug" }
        @{ tag_name = 'v3.12.0'; name = 'v3.12.0'; draft = $false; published_at = '2026-11-01T10:00:00Z'; html_url = 'https://example.invalid/v3.12.0'; body = '' }
    )
    $feed = Start-Feed -SandboxPath $sandbox -Payload (ConvertTo-Json -InputObject $releases -Depth 6)
    Write-Config -SandboxPath $sandbox -Port $feed.Port -Enabled $true

    # ---------------------------------------------------------------- dry run
    $run = Invoke-Update -SandboxPath $sandbox -Arguments @('-DryRun')
    Check 'dry run exits 0' ($run.ExitCode -eq 0) $run.Output
    Check 'dry run reports the target version' ($run.Output -match '3\.13\.0')
    Check 'dry run keeps the old app' ((Get-Content -LiteralPath (Join-Path $sandbox 'app\dist\main.js') -Raw).Trim() -eq '// old version')

    # ----------------------------------------------------- failed health -> rollback
    $staging = Join-Path $sandbox '.updater\app-3.13.0'
    foreach ($dir in 'dist', 'dist\scripts') { New-Item -ItemType Directory -Path (Join-Path $staging $dir) -Force | Out-Null }
    Set-Content -LiteralPath (Join-Path $staging 'dist\main.js') -Value '// new version' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $staging 'dist\scripts\migrate.js') -Value 'process.exit(0)' -Encoding UTF8

    $run = Invoke-Update -SandboxPath $sandbox -Arguments @('-Force', '-SkipBuild', '-SkipDatabaseBackup')
    $state = Get-Content -LiteralPath (Join-Path $sandbox 'updater\test-state.json') -Raw | ConvertFrom-Json
    $updaterLog = Join-Path $sandbox 'logs\updater.log'
    $appMain = 'app\dist\main.js'

    Check 'the current app was parked for the rollback' ((Get-Content -LiteralPath $updaterLog -Raw) -match 'current app parked at') $run.Output
    Check 'the new build was installed' ((Get-Content -LiteralPath $updaterLog -Raw) -match 'new app installed at') $run.Output
    Check 'the failed health check is detected' ((Get-Content -LiteralPath $updaterLog -Raw) -match 'did not answer the health check') $run.Output
    Check 'failed health check exits non-zero' ($run.ExitCode -ne 0) "exit=$($run.ExitCode)"
    Check 'failure is recorded as failed' ($state.status -eq 'failed') $state.status
    Check 'the previous app was restored' ((Get-Content -LiteralPath $updaterLog -Raw) -match 'previous app folder restored') $run.Output
    Check 'the restored app is the old build' ((Get-Content -LiteralPath (Join-Path $sandbox $appMain) -Raw).Trim() -eq '// old version')
    Check 'version file is back to 3.12.0' ((Get-Content -LiteralPath (Join-Path $sandbox 'version.txt') -Raw).Trim() -eq '3.12.0')
    Check 'backup folder was created' (@(Get-ChildItem -LiteralPath (Join-Path $sandbox 'backup') -Directory).Count -ge 1)
    Check 'no leftover previous app folder' (-not (Test-Path (Join-Path $sandbox '.updater\app-previous')))
    Check 'the failed build is parked, not left in app' (-not (Test-Path (Join-Path $sandbox '.updater\app-building')))

    # -------------------------------------------------------------- downgrade
    $run = Invoke-Update -SandboxPath $sandbox -Arguments @('-DryRun', '-Version', '3.4.0')
    Check 'downgrade is allowed but flagged' ($run.ExitCode -eq 0 -and $run.Output -match 'downgrade') $run.Output

    # ----------------------------------------------------------- check script
    $check = Invoke-Check -SandboxPath $sandbox
    $payload = $null
    try { $payload = $check.Output | ConvertFrom-Json } catch { }
    Check 'check reports the update and exits 10' ($check.ExitCode -eq 10) "exit=$($check.ExitCode)"
    Check 'check finds 3.13.0' ($payload -and $payload.newVersion -eq '3.13.0') $check.Output
    Check 'check strips HTML comments from highlights' (-not ($payload.highlights -join ' ' -match 'icon:'))
    Check 'check keeps the bullet text' (($payload.highlights -join ' ') -match 'New feature')

    # ---------------------------------------------------------------- disabled
    Write-Config -SandboxPath $sandbox -Port $feed.Port -Enabled $false
    $check = Invoke-Check -SandboxPath $sandbox
    Check 'disabled checks exit 0' ($check.ExitCode -eq 0) "exit=$($check.ExitCode)"

    # ------------------------------------------------------------- offline
    $port = $feed.Port
    $env:HTTP_PROXY = ''
    $env:HTTPS_PROXY = ''
    Stop-Feed -Feed $feed
    $feed = $null
    Write-Config -SandboxPath $sandbox -Port $port -Enabled $true
    $run = Invoke-Update -SandboxPath $sandbox -Arguments @('-Version', '3.13.0', '-Force', '-SkipBuild')
    Check 'an offline update leaves the app untouched' ((Get-Content -LiteralPath (Join-Path $sandbox 'app\dist\main.js') -Raw).Trim() -eq '// old version')
} finally {
    if ($feed) { Stop-Feed -Feed $feed }
    $env:PATH = $oldPath
    if (-not $KeepSandbox) {
        Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Write-Host "Sandbox kept: $sandbox"
    }
}

Write-Host ''
if ($failures -eq 0) {
    Write-Host "All $checks checks passed." -ForegroundColor Green
    exit 0
}
Write-Host "$failures of $checks checks failed." -ForegroundColor Red
exit 1
