#Requires -Version 5.1
<#
.SYNOPSIS
    Builds the single-file server bundle that makes BookOrbit start in a few seconds.

.DESCRIPTION
    Node opens tens of thousands of module files when it starts the compiled server, and on
    Windows each of those opens is checked by the antivirus real-time scanner. Bundling the
    server into one file removes almost all of that work: measured start time drops from
    12-26 seconds to about 5.

    The bundle lives next to the sources in app\dist, so relative paths inside the
    application keep working. The start script uses a bundle only while it is not older
    than the file it was built from.

.PARAMETER Root
    The BookOrbit root folder. Defaults to the parent of this script's folder.

.PARAMETER Force
    Rebuild even when the bundle is newer than its source.
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$App = Join-Path $Root 'app'
$BundlerDir = Join-Path $Root 'tools\bundler'
$NodeModules = Join-Path $BundlerDir 'node_modules'

$esbuild = Join-Path $NodeModules '@esbuild\win32-x64\esbuild.exe'
if (-not (Test-Path -LiteralPath $esbuild)) {
    $esbuild = Join-Path $NodeModules 'esbuild\bin\esbuild'
}
if (-not (Test-Path -LiteralPath $esbuild)) {
    throw "esbuild was not found in $NodeModules. Run: npm install esbuild --prefix `"$BundlerDir`""
}

# Native binaries, WebAssembly payloads and optional peer packages must stay outside the
# bundle: they are loaded from disk or resolved at run time, and several of them are not
# installed at all (NestJS probes them with a try/catch).
$external = @(
    'sharp', 'pg-native', '7z-wasm', 'node-unrar-js', 'canvas', 'fsevents',
    'bufferutil', 'utf-8-validate', 'jsdom', 'jsdom/*',
    '@nestjs/microservices', '@nestjs/microservices/*', '@nestjs/graphql', '@nestjs/graphql/*',
    '@nestjs/platform-express', '@nestjs/axios', '@nestjs/typeorm', '@nestjs/sequelize',
    '@nestjs/mongoose', '@nestjs/swagger', '@nestjs/swagger/*',
    '@fastify/view', '@fastify/websocket',
    '@aws-sdk/*', '@azure/*', '@google-cloud/*', '@grpc/*', '@mikro-orm/*', '@prisma/*',
    'kafkajs', 'mqtt', 'amqplib', 'nats', 'ioredis', 'redis', 'cache-manager', 'cache-manager-*',
    'typeorm', 'sequelize', 'sequelize-typescript', 'mongoose', 'knex', 'prisma',
    'class-transformer/storage', '@swc/core', 'typescript'
)

function Build-Bundle {
    param([string]$Entry, [string]$OutFile)

    if (-not (Test-Path -LiteralPath $Entry)) { return $null }

    if (-not $Force -and (Test-Path -LiteralPath $OutFile)) {
        $entryTime = (Get-Item -LiteralPath $Entry).LastWriteTimeUtc
        $outTime = (Get-Item -LiteralPath $OutFile).LastWriteTimeUtc
        if ($outTime -ge $entryTime) {
            Write-Host ("  up to date: {0}" -f (Split-Path -Leaf $OutFile))
            return $OutFile
        }
    }

    $arguments = @(
        $Entry, '--bundle', '--platform=node', '--target=node24', '--format=cjs',
        "--outfile=$OutFile", '--log-level=error'
    )
    foreach ($name in $external) { $arguments += "--external:$name" }

    $started = Get-Date
    & $esbuild @arguments
    if ($LASTEXITCODE -ne 0) { throw "esbuild failed for $Entry (exit code $LASTEXITCODE)." }
    $size = [math]::Round((Get-Item -LiteralPath $OutFile).Length / 1MB, 1)
    $seconds = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
    Write-Host ("  built {0} ({1} MB, {2} s)" -f (Split-Path -Leaf $OutFile), $size, $seconds)
    return $OutFile
}

Write-Host "Building the BookOrbit server bundle in $App"

$server = Build-Bundle -Entry (Join-Path $App 'dist\main.js') -OutFile (Join-Path $App 'dist\bundle.js')
$migrate = Build-Bundle -Entry (Join-Path $App 'dist\scripts\migrate.js') -OutFile (Join-Path $App 'dist\scripts\bundle-migrate.js')

if (-not $server -and -not $migrate) {
    Write-Host 'Nothing to bundle: app\dist\main.js is missing.' -ForegroundColor Red
    exit 1
}

Write-Host 'Done.' -ForegroundColor Green
exit 0
