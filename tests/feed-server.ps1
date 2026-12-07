# Minimal loopback HTTP server used by the updater test, run as its own process.
param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$JsonFile,
    [Parameter(Mandatory = $true)][string]$StopFile
)

$body = [System.IO.File]::ReadAllBytes($JsonFile)
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
try {
    $listener.Start()
} catch {
    Write-Error "Feed listener could not start: $($_.Exception.Message)"
    exit 1
}

while (-not (Test-Path -LiteralPath $StopFile)) {
    try {
        $context = $null
        $context = $listener.GetContext()
    } catch {
        continue
    }
    try {
        $context.Response.ContentType = 'application/json'
        $context.Response.ContentLength64 = $body.Length
        $context.Response.OutputStream.Write($body, 0, $body.Length)
    } catch {
        # the caller may have gone away, which is fine
    } finally {
        if ($context) { $context.Response.Close() }
    }
}

$listener.Stop()
$listener.Close()
