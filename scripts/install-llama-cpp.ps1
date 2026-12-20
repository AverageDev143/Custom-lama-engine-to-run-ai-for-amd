# Installs a private llama.cpp runtime in the per-user cache; never touches global PATH or other AI apps.
[CmdletBinding()]
param([ValidateSet("auto","vulkan","cpu")][string]$Backend = "auto")
$ErrorActionPreference = "Stop"

$runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp"
$legacyRoot = Join-Path (Split-Path $PSScriptRoot -Parent) ".runtime\llama.cpp"
New-Item -ItemType Directory -Force -Path $runtimeRoot | Out-Null
$headers = @{ "User-Agent" = "AMD-Local-AI-Engine"; "Accept" = "application/vnd.github+json" }

Write-Host "Checking official llama.cpp release assets..." -ForegroundColor Cyan
# The stable /releases/latest endpoint may contain only nightly-tag.txt.
# Windows binaries are published on the rolling bNNNNN prerelease releases.
$releases = @(Invoke-RestMethod -Uri "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=100" -Headers $headers)
$selectedRelease = $null
$asset = $null
$assetPattern = if ($Backend -eq "cpu") {
    '^llama-(?:b[0-9]+-)?bin-win-cpu-x64\.zip$'
} else {
    '^llama-(?:b[0-9]+-)?bin-win-vulkan-x64\.zip$'
}

foreach ($candidate in $releases) {
    $candidateAsset = @($candidate.assets | Where-Object { $_.name -match $assetPattern } | Select-Object -First 1)
    if ($candidateAsset.Count -gt 0) {
        $selectedRelease = $candidate
        $asset = $candidateAsset[0]
        break
    }
}

if (-not $asset -and $Backend -eq "auto") {
    Write-Warning "No Windows x64 Vulkan archive found in recent releases; looking for the CPU build."
    foreach ($candidate in $releases) {
        $candidateAsset = @($candidate.assets | Where-Object { $_.name -match '^llama-(?:b[0-9]+-)?bin-win-cpu-x64\.zip$' } | Select-Object -First 1)
        if ($candidateAsset.Count -gt 0) {
            $selectedRelease = $candidate
            $asset = $candidateAsset[0]
            break
        }
    }
}
if (-not $asset) {
    $sampleNames = @($releases | ForEach-Object { $_.assets } | ForEach-Object { $_.name } | Where-Object { $_ -match 'win-(vulkan|cpu)-x64' } | Select-Object -First 12)
    $diagnostic = if ($sampleNames.Count -gt 0) { $sampleNames -join ", " } else { "GitHub returned no Windows Vulkan/CPU x64 asset names." }
    throw "No compatible Windows x64 $Backend archive found in the 100 most recent llama.cpp releases. Windows asset names seen: $diagnostic"
}

# Derive the build tag from the matched asset when possible; this avoids PowerShell
# array unrolling of tag_name when the API response contains multiple releases.
$releaseTag = [string]$asset.name
if ($releaseTag -match '^llama-(b[0-9]+)-') {
    $releaseTag = $Matches[1]
} else {
    $releaseTag = [string](@($selectedRelease)[0].tag_name)
}
$installDir = Join-Path $runtimeRoot $releaseTag
$existing = Get-ChildItem -Path $installDir -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
# One-time migration from older project-local ZIP installs.
if (-not $existing -and (Test-Path $legacyRoot)) {
    $legacyServer = Get-ChildItem -Path $legacyRoot -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.FullName.Contains([IO.Path]::DirectorySeparatorChar + $releaseTag + [IO.Path]::DirectorySeparatorChar) } | Select-Object -First 1
    if ($legacyServer) {
        New-Item -ItemType Directory -Force -Path $installDir | Out-Null
        Copy-Item -Path (Join-Path $legacyServer.Directory.FullName "*") -Destination $installDir -Recurse -Force
        $existing = Get-ChildItem -Path $installDir -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($existing) { Write-Host "Migrated existing llama.cpp into the persistent user cache." -ForegroundColor Green }
    }
}
if ($existing) {
    Write-Host ("Using cached llama.cpp {0}" -f $releaseTag) -ForegroundColor Green
    Write-Output $existing.FullName
    return
}

$tempZip = Join-Path $env:TEMP ("amd-local-llama-" + [guid]::NewGuid().ToString("N") + ".zip")
# Extract from a short TEMP path to avoid legacy MAX_PATH failures caused by
# deeply nested project checkout paths.
$tempDir = Join-Path $env:TEMP ("alrt-" + [guid]::NewGuid().ToString("N"))
try {
    Write-Host ("Downloading {0} from {1} ({2:N1} MB)..." -f $asset.name,$releaseTag,($asset.size / 1MB)) -ForegroundColor Cyan
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $tempZip -Headers @{ "User-Agent" = "AMD-Local-AI-Engine" } -UseBasicParsing
    if (-not (Test-Path $tempZip) -or (Get-Item $tempZip).Length -lt 1MB) {
        throw "The llama.cpp archive download is missing or unexpectedly small."
    }

    # Verify the SHA-256 digest supplied by GitHub when available.
    if ($asset.digest -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
        $actualHash = (Get-FileHash -LiteralPath $tempZip -Algorithm SHA256).Hash.ToLowerInvariant()
        $expectedHash = $Matches[1].ToLowerInvariant()
        if ($actualHash -ne $expectedHash) {
            throw "SHA-256 verification failed for the downloaded llama.cpp archive."
        }
        Write-Host "Archive SHA-256 verified." -ForegroundColor DarkGray
    }

    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    Expand-Archive -LiteralPath $tempZip -DestinationPath $tempDir -Force
    $server = Get-ChildItem -Path $tempDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $server) { throw "The downloaded archive did not contain llama-server.exe." }

    New-Item -ItemType Directory -Force -Path $installDir | Out-Null
    Copy-Item -Path (Join-Path $server.Directory.FullName "*") -Destination $installDir -Recurse -Force
    $installed = Get-ChildItem -Path $installDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $installed) { throw "Installation completed but llama-server.exe could not be located." }

    Write-Host ("Installed isolated llama.cpp {0} ({1})" -f $releaseTag,$asset.name) -ForegroundColor Green
    Write-Output $installed.FullName
}
finally {
    if (Test-Path $tempZip) { Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
}
