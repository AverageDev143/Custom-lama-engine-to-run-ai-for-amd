# Installs the Unsloth llama.cpp fork's Windows Vulkan prebuilt into a private per-user cache.
# Uses pinned official Unsloth Windows x64 assets with GitHub-published SHA-256 digests.
[CmdletBinding()]
param([ValidateSet("auto","vulkan","cpu")][string]$Backend = "auto")
$ErrorActionPreference = "Stop"

$runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp\unsloth"
New-Item -ItemType Directory -Force -Path $runtimeRoot | Out-Null

function Get-AuthenticodeInventory([string]$Root) {
    @(Get-ChildItem -LiteralPath $Root -Recurse -File | Where-Object { $_.Extension -in @(".exe",".dll") } | ForEach-Object {
        $sig = Get-AuthenticodeSignature -LiteralPath $_.FullName
        [PSCustomObject]@{ Path=$_.FullName; Status=[string]$sig.Status; Signer=if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { "" } }
    })
}
function Test-SmartAppControlEnforcement {
    try {
        $v = (Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy" -Name "VerifiedAndReputablePolicyState" -ErrorAction Stop).VerifiedAndReputablePolicyState
        return ([int]$v -eq 1)
    } catch { return $false }
}
function Assert-RuntimeSignatures([string]$Root) {
    if (-not (Test-SmartAppControlEnforcement)) { return }
    $inventory = @(Get-AuthenticodeInventory -Root $Root)
    $bad = @($inventory | Where-Object { $_.Status -ne "Valid" })
    if ($bad.Count -gt 0) {
        $examples = ($bad | Select-Object -First 8 | ForEach-Object { "$($_.Status): $([IO.Path]::GetFileName($_.Path))" }) -join "; "
        throw "Smart App Control is enforcing. The Unsloth runtime contains EXE/DLL files Windows does not report as Authenticode-valid: $examples. The engine stopped before loading them. No Windows security settings were changed."
    }
}

# Pin official Unsloth Windows x64 assets and their GitHub-published SHA-256 digests.
$tag = "b13171-mix-ed41b12"
if ($Backend -eq "cpu") {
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
$installDir = Join-Path $runtimeRoot $tag
$existing = Get-ChildItem -LiteralPath $installDir -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if ($existing) {
    Assert-RuntimeSignatures -Root $existing.Directory.FullName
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
    Assert-RuntimeSignatures -Root $installed.Directory.FullName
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
