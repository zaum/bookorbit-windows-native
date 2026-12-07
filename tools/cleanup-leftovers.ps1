# Cleans up leftovers from the Docker era and from the build experiments.
# Every removal is reported; nothing that the running system needs is touched.
$ErrorActionPreference = 'Stop'

$removed = New-Object System.Collections.Generic.List[object]
function Remove-Safely {
    param([string]$Path, [string]$Why)

    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Host "skip   $Path (not present)"
        return
    }
    $size = (Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    Remove-Item -LiteralPath $Path -Recurse -Force
    $removed.Add([pscustomobject]@{ Path = $Path; MB = [math]::Round($size / 1MB, 1); Why = $Why })
    Write-Host ("removed {0} ({1:N1} MB) - {2}" -f $Path, ($size / 1MB), $Why) -ForegroundColor Green
}

Write-Host '=== 1. Docker-era leftovers ==='
# The old app data is archived in <root>\backup\docker-appdata.zip.
Remove-Safely 'C:\Users\<you>\bookorbit\data\app' 'old Docker app data (covers, book-dock, read-aloud); archived'
Remove-Safely 'C:\Users\<you>\bookorbit\data' 'now empty Docker data parent folder'

Write-Host ''
Write-Host '=== 2. Old update kit for Docker (superseded by the native updater) ==='
$kit = '<old update kit folder>'
foreach ($item in 'updater', 'scripts', 'docs', '.github', 'tests',
                 'bookorbit.update.json', 'bookorbit.update.official.json',
                 'docker-compose.update.example.yml', 'README.UPDATE-KIT.md',
                 'Setup-BookOrbitUpdateKit.ps1') {
    Remove-Safely (Join-Path $kit $item) 'legacy Docker update kit'
}

Write-Host ''
Write-Host '=== 3. Build leftovers of the desktop app ==='
# node_modules and dist are rebuildable with build-desktop.ps1.
Remove-Safely (Join-Path $kit 'desktop\node_modules') 'Electron download used only for building'

Write-Host ''
Write-Host '=== 4. Stale check state of the legacy kit ==='
Remove-Safely '<data-root>\state\last-check.json' 'old check result pointing at version 3.5.0'
Remove-Safely '<data-root>\state\last-check.json.bak' 'backup of the old check result'

Write-Host ''
Write-Host '=== 5. Docker images of the old stack ==='
# Only the BookOrbit stack images are listed; other Docker images are left alone.
# Removing them needs a running Docker daemon, which is normally off now.
$images = @('ghcr.io/bookorbit/bookorbit:3.5.0', 'pgvector/pgvector:pg18')
$daemon = $false
try { $null = & docker info 2>&1; $daemon = ($LASTEXITCODE -eq 0) } catch { $daemon = $false }

if (-not $daemon) {
    Write-Host 'skip   docker daemon is not running' -ForegroundColor Yellow
    Write-Host '       To reclaim the image space, start Docker Desktop once and run:'
    Write-Host ('       docker rmi ' + ($images -join ' '))
} else {
    foreach ($image in $images) {
        $exists = docker images --format '{{.Repository}}:{{.Tag}}' 2>$null | Where-Object { $_ -eq $image }
        if (-not $exists) { Write-Host "skip   image $image (not present)"; continue }
        & docker rmi $image 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "removed image $image" -ForegroundColor Green
            $removed.Add([pscustomobject]@{ Path = "docker image $image"; MB = 0; Why = 'old Docker stack' })
        } else {
            Write-Host "could not remove image $image" -ForegroundColor Yellow
        }
    }
}

Write-Host ''
$total = ($removed | Measure-Object -Property MB -Sum).Sum
Write-Host ("Done. {0} items removed, about {1:N0} MB freed (plus docker images)." -f $removed.Count, $total) -ForegroundColor Cyan
