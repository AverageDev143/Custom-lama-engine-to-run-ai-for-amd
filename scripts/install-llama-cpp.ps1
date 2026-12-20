# Installs a private llama.cpp runtime under this project; never touches global PATH or other AI apps.
[CmdletBinding()]
param([ValidateSet("auto","vulkan","cpu")][string]$Backend = "auto")
$ErrorActionPreference = "Stop"
$runtimeRoot = Join-Path (Split-Path $PSScriptRoot -Parent) ".runtime\llama.cpp"
New-Item -ItemType Directory -Force -Path $runtimeRoot | Out-Null
$headers = @{ "User-Agent" = "AMD-Local-AI-Engine"; "Accept" = "application/vnd.github+json" }
Write-Host "Checking the official llama.cpp releases..." -ForegroundColor Cyan
$release = Invoke-RestMethod -Uri "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest" -Headers $headers
$assets = @($release.assets)
$asset = $null
if ($Backend -ne "cpu") { $asset = $assets | Where-Object { $_.name -match "win-vulkan-x64\.zip$" } | Select-Object -First 1 }
if (-not $asset -and $Backend -eq "auto") { Write-Warning "No Vulkan archive in this release; falling back to CPU." }
if (-not $asset -and $Backend -ne "vulkan") { $asset = $assets | Where-Object { $_.name -match "win-cpu-x64\.zip$" } | Select-Object -First 1 }
if (-not $asset) { throw "No compatible Windows x64 $Backend archive found in the latest stable llama.cpp release." }
$installDir = Join-Path $runtimeRoot ([string]$release.tag_name)
$existing = Get-ChildItem -Path $installDir -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if ($existing) { Write-Host ("Using project-local llama.cpp {0}" -f $release.tag_name) -ForegroundColor Green; Write-Output $existing.FullName; return }
$tempZip = Join-Path $env:TEMP ("amd-local-llama-" + [guid]::NewGuid().ToString("N") + ".zip")
$tempDir = Join-Path $runtimeRoot (".install-" + [guid]::NewGuid().ToString("N"))
try {
    Write-Host ("Downloading {0} ({1:N0} MB)..." -f $asset.name,($asset.size / 1MB)) -ForegroundColor Cyan
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $tempZip -Headers @{ "User-Agent" = "AMD-Local-AI-Engine" } -UseBasicParsing
    if (-not (Test-Path $tempZip) -or (Get-Item $tempZip).Length -lt 1MB) { throw "The llama.cpp archive download is missing or unexpectedly small." }
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    Expand-Archive -LiteralPath $tempZip -DestinationPath $tempDir -Force
    $server = Get-ChildItem -Path $tempDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $server) { throw "The downloaded archive did not contain llama-server.exe." }
    New-Item -ItemType Directory -Force -Path $installDir | Out-Null
    Copy-Item -Path (Join-Path $server.Directory.FullName "*") -Destination $installDir -Recurse -Force
    $installed = Get-ChildItem -Path $installDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $installed) { throw "Installation completed but llama-server.exe could not be located." }
    Write-Host ("Installed isolated llama.cpp {0} ({1})" -f $release.tag_name,$asset.name) -ForegroundColor Green
    Write-Output $installed.FullName
}
finally {
    if (Test-Path $tempZip) { Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
}
