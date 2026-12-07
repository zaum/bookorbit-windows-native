#Requires -Version 5.1
<#
.SYNOPSIS
    Shared helpers for the native BookOrbit updater.

.DESCRIPTION
    Configuration loading, semantic version comparison, process control for the
    Node server and PostgreSQL, database dumps and restore, health checks and the
    release feed parser.
#>

Set-StrictMode -Version Latest

function Get-BoNativePaths {
    param([string]$Root = (Split-Path -Parent $PSScriptRoot))

    [pscustomobject]@{
        Root        = (Resolve-Path -LiteralPath $Root).Path
        App         = Join-Path $Root 'app'
        AppPrevious = Join-Path $Root '.updater\app-previous'
        PgBin       = Join-Path $Root 'pgsql\bin'
        PgData      = Join-Path $Root 'pgdata'
        Logs        = Join-Path $Root 'logs'
        Backup      = Join-Path $Root 'backup'
        EnvFile     = Join-Path $Root 'bookorbit.env'
        VersionFile = Join-Path $Root 'version.txt'
        ConfigFile  = Join-Path $Root 'updater.config.json'
        StateFile   = Join-Path $Root 'updater.state.json'
        Work        = Join-Path $Root '.updater'
    }
}
function Get-BoNativeConfig {
    param([string]$ConfigPath)

    try {
        $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8
        return $raw | ConvertFrom-Json
    } catch {
        throw "Cannot read the updater configuration: $ConfigPath ($($_.Exception.Message))"
    }
}

function Get-BoConfigValue {
    param($Config, [string]$Path, $Default)

    $node = $Config
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $node) { return $Default }
        $prop = $node.PSObject.Properties[$part]
        if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
        $node = $prop.Value
    }
    return $node
}

function Get-BoInstalledVersion {
    param([string]$VersionFile)

    try {
        $value = (Get-Content -LiteralPath $VersionFile -Raw -Encoding UTF8).Trim()
        if ($value) { return $value }
    } catch {
        # missing version file falls through to the default
    }
    return '0.0.0'
}

function ConvertTo-BoSemVer {
    param([string]$Version)

    $clean = ($Version -replace '^[vV]', '').Trim()
    $clean = ($clean -split '[-\+]')[0]
    if ($clean -match '^(\d+)\.(\d+)\.(\d+)$') {
        return @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
    }
    return $null
}

function Compare-BoVersion {
    param([string]$Left, [string]$Right)

    $a = ConvertTo-BoSemVer $Left
    $b = ConvertTo-BoSemVer $Right
    if (-not $a -or -not $b) { throw "Invalid version: '$Left' or '$Right'" }

    for ($i = 0; $i -lt 3; $i++) {
        if ($a[$i] -gt $b[$i]) { return 1 }
        if ($a[$i] -lt $b[$i]) { return -1 }
    }
    return 0
}

function Read-BoEnvFile {
    param([string]$Path)

    $values = @{}
    foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
        if ($line -match '^\s*#' -or $line -notmatch '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') { continue }
        $value = $Matches[2].Trim()
        if ($value.Length -ge 2 -and $value.StartsWith('"') -and $value.EndsWith('"')) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $values[$Matches[1]] = $value
    }
    return $values
}

function Get-BoDatabaseSettings {
    param([hashtable]$Env)

    $settings = @{
        Host = 'localhost'
        Port = 5433
        User = 'bookorbit'
        Name = 'bookorbit'
        Password = ''
    }

    if ($Env.ContainsKey('DATABASE_URL') -and $Env['DATABASE_URL']) {
        $uri = $null
        if ([System.Uri]::TryCreate($Env['DATABASE_URL'], [System.UriKind]::Absolute, [ref]$uri)) {
            $settings.User = [System.Uri]::UnescapeDataString($uri.UserInfo.Split(':')[0])
            if ($uri.UserInfo.Contains(':')) {
                $settings.Password = [System.Uri]::UnescapeDataString($uri.UserInfo.Substring($uri.UserInfo.IndexOf(':') + 1))
            }
            $settings.Host = $uri.Host
            $settings.Port = $uri.Port
            $settings.Name = $uri.AbsolutePath.TrimStart('/')
        }
    }

    return $settings
}

function Test-BoPortOpen {
    param([string]$HostName = '127.0.0.1', [int]$Port = 5433, [int]$TimeoutMs = 800)

    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $connected = $client.ConnectAsync($HostName, $Port).Wait($TimeoutMs)
        $client.Dispose()
        return $connected
    } catch {
        return $false
    }
}

function Get-BoPostgresState {
    param($Paths)

    $pidFile = Join-Path $Paths.PgData 'postmaster.pid'
    $recordedPid = 0
    if (Test-Path -LiteralPath $pidFile) {
        try {
            $recordedPid = [int]((Get-Content -LiteralPath $pidFile -TotalCount 1).Trim())
        } catch {
            $recordedPid = 0
        }
    }

    $process = $null
    if ($recordedPid -gt 0) {
        $process = Get-Process -Id $recordedPid -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessName -eq 'postgres' }
    }
    $ready = Test-BoPortOpen -Port 5433

    return [pscustomobject]@{
        PidFile    = $pidFile
        RecordedPid = $recordedPid
        Running    = [bool]$process
        Listening  = $ready
        Stale      = (-not $process -and $recordedPid -gt 0)
    }
}

function Clear-BoStalePostgresFiles {
    param($Paths)

    $state = Get-BoPostgresState -Paths $Paths
    if (-not $state.Stale) { return $false }
    if ($state.Listening) {
        throw "Port 5433 is open but no PostgreSQL process holds cluster $($Paths.PgData). Another program is using the port; stop it and start BookOrbit again."
    }
    Write-BoLog "Removing a stale postmaster.pid left by PID $($state.RecordedPid)." -Level 'WARN'
    Remove-Item -LiteralPath $state.PidFile -Force -ErrorAction SilentlyContinue
    return $true
}

function Start-BoPostgres {
    param($Paths)

    New-Item -ItemType Directory -Path $Paths.Logs -Force | Out-Null
    $logFile = Join-Path $Paths.Logs 'postgres.log'

    Clear-BoStalePostgresFiles -Paths $Paths | Out-Null

    if (Test-BoPortOpen -Port 5433) {
        Write-BoLog 'PostgreSQL is already running.'
        return
    }

    Start-Process -FilePath (Join-Path $Paths.PgBin 'pg_ctl.exe') `
        -ArgumentList @('-D', $Paths.PgData, '-l', $logFile, '-w', 'start') `
        -WindowStyle Hidden | Out-Null

    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-BoPortOpen -Port 5433) {
            Write-BoLog 'PostgreSQL started.'
            return
        }
    }
    $tail = @(Get-Content -LiteralPath $logFile -Tail 8 -ErrorAction SilentlyContinue | Where-Object { $_.Trim() })
    if ($tail.Count -gt 0) { Write-BoLog ($tail -join "`n") -Level 'ERROR' }
    throw "PostgreSQL did not start. See $logFile."
}

function Stop-BoPostgres {
    param($Paths)

    if (-not (Test-BoPortOpen -Port 5433)) {
        Clear-BoStalePostgresFiles -Paths $Paths | Out-Null
        Write-BoLog 'PostgreSQL is already stopped.'
        return
    }
    & (Join-Path $Paths.PgBin 'pg_ctl.exe') -D $Paths.PgData -m fast -w stop 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'PostgreSQL could not be stopped.' }
    Write-BoLog 'PostgreSQL stopped.'
}

function Get-BoServerProcesses {
    Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'dist[\\/](main|bundle)\.js' }
}

function Stop-BoServer {
    $servers = @(Get-BoServerProcesses)
    foreach ($server in $servers) {
        Write-BoLog "Stopping the BookOrbit server (PID $($server.ProcessId))."
        Stop-Process -Id $server.ProcessId -Force -ErrorAction SilentlyContinue
    }
    for ($i = 0; $i -lt 20; $i++) {
        if (@(Get-BoServerProcesses).Count -eq 0) { return }
        Start-Sleep -Milliseconds 250
    }
}

function Start-BoServer {
    param($Paths, [int]$TimeoutSeconds = 240)

    $envValues = Read-BoEnvFile -Path $Paths.EnvFile
    foreach ($key in $envValues.Keys) {
        [Environment]::SetEnvironmentVariable($key, $envValues[$key], 'Process')
    }

    $node = (Get-Command node -ErrorAction Stop).Source
    $outLog = Join-Path $Paths.Logs 'app.log'
    $errLog = Join-Path $Paths.Logs 'app.err.log'

    Start-Process -FilePath $node `
        -ArgumentList @('dist/main.js') `
        -WorkingDirectory $Paths.App `
        -WindowStyle Hidden `
        -RedirectStandardOutput $outLog `
        -RedirectStandardError $errLog | Out-Null

    $healthUrl = Get-BoHealthUrl -Env $envValues
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (Test-BoHealth -Url $healthUrl) {
            Write-BoLog 'The BookOrbit server is healthy.'
            return $true
        }
    }
    return $false
}

function Get-BoHealthUrl {
    param([hashtable]$Env)

    $port = '3000'
    if ($Env.ContainsKey('PORT') -and $Env['PORT']) { $port = $Env['PORT'] }
    return "http://127.0.0.1:$port/api/v1/health"
}

function Test-BoHealth {
    param([string]$Url, [int]$TimeoutSec = 5)

    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSec -ErrorAction Stop
        return $response.StatusCode -eq 200
    } catch {
        return $false
    }
}

function Find-BoPgTool {
    param($Paths, [string]$Name)

    $candidates = @(
        (Join-Path $Paths.PgBin "$Name.exe"),
        (Join-Path 'C:\Program Files\PostgreSQL' "$Name.exe")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $onPath = Get-Command $Name -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

function Test-BoPostgresQuery {
    param($Paths, [hashtable]$Env, [int]$TimeoutSec = 15)

    $db = Get-BoDatabaseSettings -Env $Env
    $psql = Find-BoPgTool -Paths $Paths -Name 'psql'
    if (-not $psql) { return $false }

    $previous = $env:PGPASSWORD
    $env:PGPASSWORD = $db.Password
    try {
        $output = & $psql -h $db.Host -p $db.Port -U $db.User -d $db.Name -tAc 'select count(*) from pg_catalog.pg_database' `
            -v ON_ERROR_STOP=1 -w 2>&1
        return ($LASTEXITCODE -eq 0 -and "$output" -match '^\s*\d+\s*$')
    } catch {
        return $false
    } finally {
        $env:PGPASSWORD = $previous
    }
}

function Get-BoServerState {
    param([string]$WorkDir, [int]$Port = 3000)

    $pidFile = Join-Path $WorkDir 'logs\server.pid'
    $recordedPid = 0
    if (Test-Path -LiteralPath $pidFile) {
        try { $recordedPid = [int]((Get-Content -LiteralPath $pidFile -TotalCount 1).Trim()) } catch { $recordedPid = 0 }
    }

    $process = $null
    if ($recordedPid -gt 0) {
        $process = Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessId -eq $recordedPid -and $_.CommandLine -match 'dist[\\/](main|bundle)\.js' }
    }
    if (-not $process) {
        $process = @(Get-BoServerProcesses) | Select-Object -First 1
    }

    return [pscustomobject]@{
        PidFile    = $pidFile
        RecordedPid = $recordedPid
        Running    = [bool]$process
        ProcessId  = $(if ($process) { $process.ProcessId } else { 0 })
        Listening  = (Test-BoPortOpen -Port $Port)
    }
}

function Write-BoServerPid {
    param([string]$WorkDir, [int]$ProcessId)

    $pidFile = Join-Path $WorkDir 'logs\server.pid'
    $dir = Split-Path -Parent $pidFile
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [System.IO.File]::WriteAllText($pidFile, "$ProcessId`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Clear-BoServerPid {
    param([string]$WorkDir)

    Remove-Item -LiteralPath (Join-Path $WorkDir 'logs\server.pid') -Force -ErrorAction SilentlyContinue
}

function Invoke-BoDatabaseDump {
    param($Paths, [string]$Destination, [hashtable]$Env)

    $db = Get-BoDatabaseSettings -Env $Env
    $pgDump = Find-BoPgTool -Paths $Paths -Name 'pg_dump'
    if (-not $pgDump) { throw 'pg_dump was not found next to the PostgreSQL installation.' }

    $previous = $env:PGPASSWORD
    $env:PGPASSWORD = $db.Password
    try {
        & $pgDump -h $db.Host -p $db.Port -U $db.User -d $db.Name -Fc -f $Destination 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Destination)) {
            throw "pg_dump failed with exit code $LASTEXITCODE."
        }
    } finally {
        $env:PGPASSWORD = $previous
    }

    Write-BoLog ("Database dump written: {0} ({1:N1} MB)" -f $Destination, ((Get-Item $Destination).Length / 1MB))
}

function Invoke-BoDatabaseRestore {
    param($Paths, [string]$Source, [hashtable]$Env)

    $db = Get-BoDatabaseSettings -Env $Env
    $pgRestore = Find-BoPgTool -Paths $Paths -Name 'pg_restore'
    $psql = Find-BoPgTool -Paths $Paths -Name 'psql'
    if (-not $pgRestore -or -not $psql) { throw 'pg_restore or psql was not found next to the PostgreSQL installation.' }

    $previous = $env:PGPASSWORD
    $env:PGPASSWORD = $db.Password
    $scratchDb = '{0}_restore_{1}' -f $db.Name, (Get-Date -Format 'HHmmss')
    try {
        & $psql -h $db.Host -p $db.Port -U $db.User -d postgres -v ON_ERROR_STOP=1 `
            -c "DROP DATABASE IF EXISTS \"$scratchDb\" WITH (FORCE);" `
            -c "CREATE DATABASE \"$scratchDb\" TEMPLATE template0 ENCODING 'UTF8';" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not create a scratch database for the restore check.' }

        & $pgRestore -h $db.Host -p $db.Port -U $db.User -d $scratchDb --no-owner --no-privileges --exit-on-error $Source 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'The old database dump is not restorable.' }

        # Replace the live database only after the dump proved valid.
        & $psql -h $db.Host -p $db.Port -U $db.User -d postgres -v ON_ERROR_STOP=1 `
            -c "DROP DATABASE IF EXISTS \"$($db.Name)\" WITH (FORCE);" `
            -c "CREATE DATABASE \"$($db.Name)\" TEMPLATE template0 ENCODING 'UTF8';" `
            -c "DROP DATABASE IF EXISTS \"$scratchDb\" WITH (FORCE);" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not recreate the BookOrbit database.' }

        & $pgRestore -h $db.Host -p $db.Port -U $db.User -d $db.Name --no-owner --no-privileges --exit-on-error $Source 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Restoring the database dump failed.' }
    } finally {
        $env:PGPASSWORD = $previous
    }

    Write-BoLog 'Database restored from the previous dump.'
}

function Get-BoReleaseInfo {
    param($Config)

    $repo = Get-BoConfigValue -Config $Config -Path 'repository' -Default ''
    $apiUrl = Get-BoConfigValue -Config $Config -Path 'apiUrl' -Default 'https://api.github.com'
    if (-not $repo) { throw 'No repository is configured in updater.config.json.' }
    if (-not $apiUrl.StartsWith('https://')) {
        # Plain HTTP is only accepted for loopback addresses (tests and local feeds).
        $uri = $null
        $isLoopback = [System.Uri]::TryCreate($apiUrl, [System.UriKind]::Absolute, [ref]$uri) -and $uri.IsLoopback
        if (-not $isLoopback) { throw 'apiUrl must use HTTPS.' }
    }

    $pattern = Get-BoConfigValue -Config $Config -Path 'tagPattern' -Default '^v?(\d+\.\d+\.\d+)$'
    $headers = @{
        'Accept'     = 'application/vnd.github+json'
        'User-Agent' = 'BookOrbit-Native-Updater'
    }
    $token = $env:GITHUB_TOKEN
    if ($token) { $headers['Authorization'] = "Bearer $token" }

    $all = New-Object System.Collections.Generic.List[object]
    $url = "$apiUrl/repos/$repo/releases?per_page=100"
    for ($page = 0; $page -lt 5; $page++) {
        $response = Invoke-RestMethod -Uri $url -Headers $headers -Method Get -TimeoutSec 30 -ErrorAction Stop
        if (-not $response) { break }
        foreach ($release in @($response)) { $all.Add($release) }
        if (@($response).Count -lt 100) { break }
        $url = "$apiUrl/repos/$repo/releases?per_page=100&page=$($page + 2)"
    }

    $releases = foreach ($release in $all) {
        if ($release.draft) { continue }
        if ($release.tag_name -notmatch $pattern) { continue }
        [pscustomobject]@{
            Version   = $Matches[1]
            Tag       = $release.tag_name
            Name      = $release.name
            Body      = $release.body
            HtmlUrl   = $release.html_url
            Published = $release.published_at
        }
    }

    return @($releases | Sort-Object { (ConvertTo-BoSemVer $_.Version)[0] }, { (ConvertTo-BoSemVer $_.Version)[1] }, { (ConvertTo-BoSemVer $_.Version)[2] } -Descending)
}

function Get-BoReleaseSummary {
    param([string[]]$Bodies, [string]$OlderThan)

    $bullets = New-Object System.Collections.Generic.List[string]
    foreach ($body in $Bodies) {
        if (-not $body) { continue }
        foreach ($line in ($body -split "`r?`n")) {
            $trimmed = $line.Trim()
            if ($trimmed -match '^#{1,6}\s') { continue }
            if ($trimmed -match '^[*-]\s+(.+)$') {
                $text = $Matches[1]
                $text = $text -replace '<!--.*?-->', ''
                $text = $text -replace '\[([^\]]+)\]\([^)]*\)', '$1'
                $text = $text -replace '\*\*|__|`', ''
                $text = $text -replace '\s{2,}', ' '
                if ($text.Trim()) { $bullets.Add($text.Trim()) }
            }
            if ($bullets.Count -ge 12) { return $bullets }
        }
    }
    return $bullets
}

function Write-BoLog {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')

    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "$stamp [$Level] $Message"
    switch ($Level) {
        'WARN' { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
}

function Get-BoUpdateState {
    param([string]$Path)

    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Save-BoUpdateState {
    param([string]$Path, [hashtable]$Values)

    $existing = Get-BoUpdateState -Path $Path
    $data = [ordered]@{}
    if ($existing) {
        foreach ($prop in $existing.PSObject.Properties) { $data[$prop.Name] = $prop.Value }
    }
    foreach ($key in $Values.Keys) { $data[$key] = $Values[$key] }

    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
    [System.IO.File]::WriteAllText($Path, (($data | ConvertTo-Json -Depth 6) + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
}

function New-BoScheduledTaskName {
    return 'BookOrbit Update Check'
}

function Test-BoAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Show-BoMessage {
    param([string]$Message, [string]$Title = 'BookOrbit', [string]$Kind = 'Info')

    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $icon = switch ($Kind) {
            'Warning' { [System.Windows.Forms.MessageBoxIcon]::Warning }
            'Error' { [System.Windows.Forms.MessageBoxIcon]::Error }
            default { [System.Windows.Forms.MessageBoxIcon]::Information }
        }
        [void][System.Windows.Forms.MessageBox]::Show($Message, $Title, [System.Windows.Forms.MessageBoxButtons]::OK, $icon)
    } catch {
        Write-Host $Message
    }
}
