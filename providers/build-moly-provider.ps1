#Requires -Version 5.1
<#
.SYNOPSIS
    Builds the native moly.hu metadata provider from source.

.DESCRIPTION
    The upstream package on GitHub Container Registry is a statically linked Linux
    binary, so it cannot run on Windows. The source is Rust and its dependencies are
    pure Rust, so the same code builds natively for Windows.

    This script clones (or updates) the source, builds the release executable and copies
    it beside this script, where start-moly-provider.ps1 looks for it.

    Needs the Rust toolchain with the MSVC target and the Visual Studio C++ build tools.

.PARAMETER Update
    Fetch the newest source before building.
#>
[CmdletBinding()]
param(
    [switch]$Update
)

$ErrorActionPreference = 'Stop'
$ProviderDir = $PSScriptRoot
$Source = Join-Path $ProviderDir 'moly'
$Exe = Join-Path $PSScriptRoot 'bookorbit-moly-provider.exe'
$Repo = 'https://github.com/FlyinPancake/bookorbit-moly-provider.git'

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    Write-Host 'cargo was not found. Install the Rust toolchain from https://rustup.rs first.' -ForegroundColor Red
    exit 1
}

if (-not (Test-Path -LiteralPath (Join-Path $Source 'Cargo.toml'))) {
    git clone --depth 1 $Repo $Source
    if ($LASTEXITCODE -ne 0) { exit 1 }
} elseif ($Update) {
    git -C $Source pull --ff-only
    if ($LASTEXITCODE -ne 0) { exit 1 }
}

$version = (Select-String -Path (Join-Path $Source 'Cargo.toml') -Pattern '^version = "(.+)"').Matches[0].Groups[1].Value
Write-Host "Building bookorbit-moly-provider $version for Windows..."

Push-Location -LiteralPath $Source
try {
    cargo build --release --locked
    if ($LASTEXITCODE -ne 0) { exit 1 }
} finally {
    Pop-Location
}

Copy-Item -LiteralPath (Join-Path $Source 'target\release\bookorbit-moly-provider.exe') -Destination $Exe -Force
Write-Host "Built: $Exe"
