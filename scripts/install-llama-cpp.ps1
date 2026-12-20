# Installs the Unsloth llama.cpp fork's Windows Vulkan prebuilt into a private per-user cache.
# Uses pinned official Unsloth Windows x64 assets with GitHub-published SHA-256 digests.
[CmdletBinding()]
param([ValidateSet("auto","vulkan","cpu","upstream-vulkan")][string]$Backend = "auto")
$ErrorActionPreference = "Stop"

$runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp\unsloth"
New-Item -ItemType Directory -Force -Path $runtimeRoot | Out-Null

# Pin official Unsloth Windows x64 assets and their GitHub-published SHA-256 digests.
$tag = "b13171-mix-ed41b12"
$runtimeFamily = "unsloth"
if ($Backend -eq "upstream-vulkan") {
    $tag = "b13526"
    $runtimeFamily = "upstream"
    $assetName = "llama-b13526-bin-win-vulkan-x64.zip"
    $chosenHash = "c33bd0cfc352f926aed876feee6648c48e95ca96c06e4bf4a2d8024ff1ceeb61"
    $downloadUrl = "https://github.com/ggml-org/llama.cpp/releases/download/$tag/$assetName"
    $chosenAsset = [PSCustomObject]@{ name=$assetName; browser_download_url=$downloadUrl; size=31107162 }
    $selectedBackend = "vulkan"
} elseif ($Backend -eq "cpu") {
    $assetName = "app-b13171-mix-ed41b12-windows-x64-cpu.zip"
    $chosenHash = "bd0c06fc55948147d298a35ae8fd7d50952cdf277598e5345632c91fc9bfe6f7"
} else {
    $assetName = "app-b13171-mix-ed41b12-windows-x64-vulkan.zip"
    $chosenHash = "f868443d144d3bcc2ae2b13b8c93f787f47cb09ba1cb88694b399ccd12277cfc"
}
$downloadUrl = "https://github.com/unslothai/llama.cpp/releases/download/$tag/$assetName"
$chosenAsset = [PSCustomObject]@{
    name = $assetName
    browser_download_url = $downloadUrl
    size = if ($Backend -eq "cpu") { 20464202 } else { 27358908 }
}
if ($Backend -ne "upstream-vulkan") {
    $selectedBackend = if ($Backend -eq "cpu") { "cpu" } else { "vulkan" }
}
$installDir = Join-Path (Join-Path (Join-Path $runtimeRoot $runtimeFamily) $tag) $selectedBackend
$existing = Get-ChildItem -LiteralPath $installDir -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if ($existing) {
    Write-Host "Using cached Unsloth llama.cpp $tag" -ForegroundColor Green
    Write-Output $existing.FullName
    return
}

$tempZip = Join-Path $env:TEMP ("amd-unsloth-llama-" + [guid]::NewGuid().ToString("N") + ".zip")
$tempDir = Join-Path $env:TEMP ("aulrt-" + [guid]::NewGuid().ToString("N"))
try {
    Write-Host ("Downloading {0} from {1} ({2:N1} MB)..." -f $chosenAsset.name,$tag,($chosenAsset.size / 1MB)) -ForegroundColor Cyan
    Invoke-WebRequest -Uri $chosenAsset.browser_download_url -OutFile $tempZip -Headers @{ "User-Agent" = "AMD-Local-AI-Engine" } -UseBasicParsing
    $actualHash = (Get-FileHash -LiteralPath $tempZip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $chosenHash.ToLowerInvariant()) {
        throw "GitHub release asset SHA-256 verification failed for $($chosenAsset.name)."
    }
    Write-Host "GitHub release asset SHA-256 verified." -ForegroundColor Green
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    Expand-Archive -LiteralPath $tempZip -DestinationPath $tempDir -Force
    $server = Get-ChildItem -LiteralPath $tempDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $server) { throw "The selected Unsloth archive did not contain llama-server.exe." }
    New-Item -ItemType Directory -Force -Path $installDir | Out-Null
    Copy-Item -Path (Join-Path $server.Directory.FullName "*") -Destination $installDir -Recurse -Force
    $installed = Get-ChildItem -LiteralPath $installDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $installed) { throw "Unsloth runtime extraction completed but llama-server.exe is missing." }
    Write-Host ("Installed Unsloth llama.cpp {0} ({1})" -f $tag,$chosenAsset.name) -ForegroundColor Green
    Write-Output $installed.FullName
}
catch {
    if (Test-Path -LiteralPath $installDir) { Remove-Item -LiteralPath $installDir -Recurse -Force -ErrorAction SilentlyContinue }
    throw
}
finally {
    if (Test-Path -LiteralPath $tempZip) { Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
}
