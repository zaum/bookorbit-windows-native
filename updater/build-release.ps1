#Requires -Version 5.1
<#
.SYNOPSIS
    Downloads the BookOrbit source for a release tag and builds a deployable app folder.

.DESCRIPTION
    This is the only step that needs network access to GitHub and the npm registry.
    It is normally called by update.ps1, but can be run on its own to rebuild a version.

    Steps:
      1. Download the release source archive and unpack it.
      2. Install dependencies with the pinned pnpm version.
      3. Build the server, the client and the shared packages.
      4. Produce a clean runtime folder: dist, public, migrations, bin, node_modules.

.PARAMETER Version
    Release version to build, for example 3.13.0.

.PARAMETER Tag
    Git tag name, defaults to "v" plus the version.

.PARAMETER Destination
    Output folder that receives the runtime app. It is replaced when it exists.

.PARAMETER KeepWork
    Leave the downloaded sources and build intermediates in the work folder.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Tag,
    [Parameter(Mandatory = $true)][string]$Destination,
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'

Get-Module | Where-Object { $_.Name -eq 'BookOrbit.NativeUpdater' } | Remove-Module -Force
Import-Module (Join-Path $PSScriptRoot 'BookOrbit.NativeUpdater.psm1') -Force

$paths = Get-BoNativePaths -Root $Root
$config = Get-BoNativeConfig -ConfigPath $paths.ConfigFile
if (-not $Tag) { $Tag = "v$Version" }

$workRoot = Join-Path $paths.Work "build-$Version"
$sourceRoot = Join-Path $workRoot 'source'
$archive = Join-Path $workRoot "source-$Tag.zip"

function Invoke-Step {
    param([string]$Title, [scriptblock]$Action)

    Write-BoLog $Title
    & $Action
    if ($LASTEXITCODE -ne 0) {
        throw "Step failed ($($LASTEXITCODE)): $Title"
    }
    $global:LASTEXITCODE = 0
}

try {
    if (Test-Path -LiteralPath $workRoot) { Remove-Item -LiteralPath $workRoot -Recurse -Force }
    New-Item -ItemType Directory -Path $workRoot -Force | Out-Null

    $downloadUrl = [string](Get-BoConfigValue -Config $config -Path 'build.downloadUrl' -Default 'https://github.com/bookorbit/bookorbit/archive/refs/tags/{tag}.zip')
    $downloadUrl = $downloadUrl.Replace('{tag}', $Tag)
    if (-not $downloadUrl.StartsWith('https://')) { throw "The build download URL must use HTTPS: $downloadUrl" }

    Write-BoLog "Downloading $downloadUrl"
    Invoke-WebRequest -Uri $downloadUrl -OutFile $archive -UseBasicParsing -TimeoutSec 300

    Write-BoLog 'Unpacking the source archive.'
    Expand-Archive -LiteralPath $archive -DestinationPath $workRoot -Force
    $unpacked = Get-ChildItem -LiteralPath $workRoot -Directory | Where-Object { $_.Name -like 'bookorbit-*' } | Select-Object -First 1
    if (-not $unpacked) { throw 'The source archive did not contain a project folder.' }
    Move-Item -LiteralPath $unpacked.FullName -Destination $sourceRoot

    $pnpmVersion = [string](Get-BoConfigValue -Config $config -Path 'build.pnpmVersion' -Default '11.22.0')
    $nodeMinimum = [string](Get-BoConfigValue -Config $config -Path 'build.nodeMinimumVersion' -Default '24')
    $nodeVersion = (node --version).TrimStart('v').Split('.')[0]
    if ([int]$nodeVersion -lt [int]$nodeMinimum) {
        throw "Node.js $nodeMinimum or newer is required, found $(node --version)."
    }

    $npm = (Get-Command npm.cmd -ErrorAction Stop).Source
    $pnpm = Join-Path $workRoot 'node_modules\.bin\pnpm.cmd'

    Invoke-Step -Title "Installing pnpm $pnpmVersion." -Action {
        & $npm install --prefix $workRoot "pnpm@$pnpmVersion" --no-audit --no-fund | Out-Null
    }

    Push-Location -LiteralPath $sourceRoot
    try {
        Invoke-Step -Title 'Installing workspace dependencies.' -Action {
            & $pnpm install --frozen-lockfile
        }

        Invoke-Step -Title 'Building the shared packages.' -Action {
            & $pnpm --config.verify-deps-before-run=false --filter '@bookorbit/types' build
            if ($LASTEXITCODE -ne 0) { return }
            & $pnpm --config.verify-deps-before-run=false --filter '@bookorbit/plugin-api' build
        }

        Invoke-Step -Title 'Building the web client.' -Action {
            & $pnpm --config.verify-deps-before-run=false --filter client run build-only
        }

        Invoke-Step -Title 'Building the server.' -Action {
            $serverDir = Join-Path $sourceRoot 'server'
            $nativeConfig = Join-Path $serverDir 'tsconfig.native.json'
            @'
{
  "extends": "./tsconfig.build.json",
  "compilerOptions": {
    "rootDir": "./src",
    "outDir": "./dist-nest",
    "incremental": false
  }
}
'@ | Set-Content -LiteralPath $nativeConfig -Encoding UTF8

            Push-Location -LiteralPath $serverDir
            try {
                # tsc is used instead of the Nest SWC builder: the SWC native addon
                # refuses to load in these Windows profiles, and tsc emits the same code.
                & (Join-Path $sourceRoot 'node_modules\.bin\tsc.cmd') -p tsconfig.native.json
            } finally {
                Pop-Location
            }
        }
    } finally {
        Pop-Location
    }

    Write-BoLog 'Preparing the runtime folder.'
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null

    $copies = @(
        @{ From = 'server\dist-nest'; To = 'dist' },
        @{ From = 'client\dist'; To = 'public' },
        @{ From = 'server\src\db\migrations'; To = 'migrations' },
        @{ From = 'server\bin'; To = 'bin' },
        @{ From = 'koreader-plugin'; To = 'koreader-plugin' }
    )
    foreach ($copy in $copies) {
        $from = Join-Path $sourceRoot $copy.From
        if (-not (Test-Path -LiteralPath $from)) { throw "Build output is missing: $from" }
        $to = Join-Path $Destination $copy.To
        New-Item -ItemType Directory -Path $to -Force | Out-Null
        Copy-Item -Path (Join-Path $from '*') -Destination $to -Recurse -Force
    }

    Write-BoLog 'Installing production dependencies of the server.'
    $deployDir = Join-Path $workRoot 'deploy'
    Push-Location -LiteralPath $sourceRoot
    try {
        & $pnpm --config.verify-deps-before-run=false --config.allow-unused-patches=true `
            --filter server deploy --prod --legacy $deployDir
        if ($LASTEXITCODE -ne 0) { throw 'pnpm deploy failed.' }
    } finally {
        Pop-Location
    }

    $deployedPackage = Join-Path $deployDir 'package.json'
    $package = Get-Content -LiteralPath $deployedPackage -Raw | ConvertFrom-Json
    $dependencies = [ordered]@{}
    foreach ($prop in $package.dependencies.PSObject.Properties) {
        if ("$($prop.Value)" -like 'workspace*') { continue }
        $dependencies[$prop.Name] = $prop.Value
    }
    [ordered]@{
        name         = 'bookorbit-server'
        version      = $Version
        private      = $true
        dependencies = $dependencies
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Destination 'package.json') -Encoding UTF8

    Push-Location -LiteralPath $Destination
    try {
        & $npm install --omit=dev --no-audit --no-fund --ignore-scripts --legacy-peer-deps | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'npm install failed for the runtime folder.' }
    } finally {
        Pop-Location
    }

    # Workspace packages and date-fns are resolved outside the workspace by npm, so
    # copy them from the build tree afterwards.
    $workspace = Join-Path $Destination 'node_modules\@bookorbit'
    New-Item -ItemType Directory -Path $workspace -Force | Out-Null
    foreach ($name in 'types', 'plugin-api') {
        $from = Join-Path $sourceRoot "packages\$name"
        $to = Join-Path $workspace $name
        New-Item -ItemType Directory -Path $to -Force | Out-Null
        Copy-Item -Path (Join-Path $from 'dist') -Destination $to -Recurse -Force
        Copy-Item -LiteralPath (Join-Path $from 'package.json') -Destination $to -Force
    }

    $dateFns = Get-ChildItem -LiteralPath (Join-Path $sourceRoot 'node_modules\.pnpm') -Directory |
        Where-Object { $_.Name -like 'date-fns@*' -and $_.Name -notlike 'date-fns-tz*' } | Select-Object -First 1
    if ($dateFns) {
        Copy-Item -Path (Join-Path $dateFns.FullName 'node_modules\*') -Destination (Join-Path $Destination 'node_modules') -Recurse -Force
    } else {
        Invoke-Step -Title 'Installing date-fns.' -Action {
            Push-Location -LiteralPath $Destination
            try { & $npm install --omit=dev --no-audit --no-fund --ignore-scripts --legacy-peer-deps "date-fns@4" | Out-Null }
            finally { Pop-Location }
        }
    }

    $required = 'dist\main.js', 'dist\scripts\migrate.js', 'public\index.html', 'package.json', 'node_modules\pg\package.json'
    foreach ($item in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $Destination $item))) {
            throw "The runtime folder is incomplete: $item is missing."
        }
    }

    Write-BoLog "Build finished: $Destination"
} catch {
    Write-BoLog $_.Exception.Message 'ERROR'
    if (-not $KeepWork) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    throw
}

if (-not $KeepWork) {
    Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
}
