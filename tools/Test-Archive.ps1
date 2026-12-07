# Verifies that every file below a source folder exists in a zip archive with the same
# content length, so a redundant copy can be deleted safely.
param(
    [Parameter(Mandatory = $true)][string]$SourceDir,
    [Parameter(Mandatory = $true)][string]$Archive
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$source = (Resolve-Path -LiteralPath $SourceDir).Path.TrimEnd('\')
$zip = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Archive).Path)
try {
    # Map relative path (with forward slashes) to uncompressed size.
    $index = @{}
    foreach ($entry in $zip.Entries) {
        if ($entry.Name -eq '') { continue }
        $index[$entry.FullName.Replace('\', '/')] = $entry.Length
    }

    $missing = New-Object System.Collections.Generic.List[string]
    $sizeMismatch = New-Object System.Collections.Generic.List[string]
    $sizeMismatchDetail = New-Object System.Collections.Generic.List[string]
    $checked = 0
    $files = Get-ChildItem -LiteralPath $source -Recurse -File
    foreach ($file in $files) {
        $rel = $file.FullName.Substring($source.Length + 1).Replace('\', '/')
        if (-not $index.ContainsKey($rel)) { $missing.Add($rel); continue }
        $checked++
        if ($index[$rel] -ne $file.Length) {
            $sizeMismatch.Add($rel)
            $sizeMismatchDetail.Add(('{0}: source={1} archive={2}' -f $rel, $file.Length, $index[$rel]))
        }
    }

    "source files: $($files.Count)"
    "archive entries with files: $($index.Count)"
    "matched by name: $checked"
    "missing from archive: $($missing.Count)"
    $missing | Select-Object -First 5
    "size mismatches: $($sizeMismatch.Count)"
    $sizeMismatchDetail | Select-Object -First 5

    if ($missing.Count -eq 0 -and $sizeMismatch.Count -eq 0) {
        "RESULT: archive is complete"
        exit 0
    }
    "RESULT: archive is NOT complete"
    exit 1
} finally {
    $zip.Dispose()
}
