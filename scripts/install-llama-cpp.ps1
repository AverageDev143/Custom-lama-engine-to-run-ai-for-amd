# Installs the Unsloth llama.cpp fork's Windows Vulkan prebuilt into a private per-user cache.
# Release assets and SHA-256 values are selected from the fork's published manifest.
[CmdletBinding()]
param([ValidateSet("auto","vulkan","cpu")][string]$Backend = "auto")
$ErrorActionPreference = "Stop"

$runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp\unsloth"
New-Item -ItemType Directory -Force -Path $runtimeRoot | Out-Null
$headers = @{ "User-Agent" = "AMD-Local-AI-Engine"; "Accept" = "application/vnd.github+json" }
$repo = "unslothai/llama.cpp"
$api = "https://api.github.com/repos/$repo/releases?per_page=30"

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

Write-Host "Checking Unsloth llama.cpp releases..." -ForegroundColor Cyan
$releases = @(Invoke-RestMethod -Uri $api -Headers $headers)
$chosen = $null
$chosenAsset = $null
$chosenHash = $null
$requestedKinds = if ($Backend -eq "cpu") { @("windows-cpu") } else { @("windows-vulkan","windows-cpu") }

foreach ($release in $releases) {
    if ($release.draft -or $release.prerelease) { continue }
    $assetMap = @{}
    foreach ($a in $release.assets) { $assetMap[[string]$a.name] = $a }
    $manifestAsset = $assetMap["llama-prebuilt-manifest.json"]
    $checksumsAsset = $assetMap["llama-prebuilt-sha256.json"]
    if (-not $manifestAsset -or -not $checksumsAsset) { continue }
    try {
        $manifest = Invoke-RestMethod -Uri $manifestAsset.browser_download_url -Headers @{ "User-Agent" = "AMD-Local-AI-Engine" }
        $checksums = Invoke-RestMethod -Uri $checksumsAsset.browser_download_url -Headers @{ "User-Agent" = "AMD-Local-AI-Engine" }
    } catch { continue }
    foreach ($kind in $requestedKinds) {
        $artifact = @($manifest.artifacts | Where-Object { $_.install_kind -eq $kind -and $assetMap.ContainsKey([string]$_.asset_name) } | Select-Object -First 1)
        if ($artifact.Count -eq 0) { continue }
        $assetName = [string]$artifact[0].asset_name
        $hashProperty = $checksums.artifacts.PSObject.Properties[$assetName]
        if (-not $hashProperty) { continue }
        $hashEntry = $hashProperty.Value
        if (-not $hashEntry -or [string]$hashEntry.sha256 -notmatch '^[0-9a-fA-F]{64}$') { continue }
        $chosen = $release
        $chosenAsset = $assetMap[$assetName]
        $chosenHash = [string]$hashEntry.sha256
        break
    }
    if ($chosen) { break }
}

if (-not $chosen) {
    throw "No published Unsloth Windows x64 $Backend prebuilt with a manifest-approved SHA-256 was found in the 30 most recent stable releases."
}
$tag = [string]$chosen.tag_name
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
        throw "Unsloth manifest SHA-256 verification failed for $($chosenAsset.name)."
    }
    if ($chosenAsset.digest -and $chosenAsset.digest -match '^sha256:([0-9a-fA-F]{64})$' -and $actualHash -ne $Matches[1].ToLowerInvariant()) {
        throw "GitHub's release digest disagrees with the Unsloth manifest digest."
    }
    Write-Host "Unsloth manifest SHA-256 verified." -ForegroundColor Green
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
