# Installs the official upstream Windows x64 Vulkan release artifact for llama.cpp v1.2.0.
# No local compiler, CMake, Ninja, Git, Vulkan SDK, or system-wide install is required.
[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$tag = "v1.2.0"
$releaseBuildTag = "b13368"
$expectedCommit = "7b923e60af99239b876f33c192b736623ab573cf"
$expectedSha256 = "77549767d85ad0fa04d8c5823394baad7b24ee032e2f444b065c65d51e125a07"
$archiveUrl = "https://github.com/ggml-org/llama.cpp/releases/download/$releaseBuildTag/llama-$releaseBuildTag-bin-win-vulkan-x64.zip"
$runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp\upstream\$tag\vulkan"
$serverName = "llama-server.exe"
$quantizerName = "llama-quantize.exe"
$manifestPath = Join-Path $runtimeRoot "amd-local-runtime.json"

# Reuse only a complete install from this exact upstream source commit and artifact.
if ((Test-Path -LiteralPath (Join-Path $runtimeRoot $serverName)) -and
    (Test-Path -LiteralPath (Join-Path $runtimeRoot $quantizerName)) -and
    (Test-Path -LiteralPath $manifestPath)) {
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($manifest.project -eq "ggml-org/llama.cpp" -and
            $manifest.tag -eq $tag -and $manifest.commit -eq $expectedCommit -and
            $manifest.backend -eq "Vulkan" -and $manifest.sha256 -eq $expectedSha256) {
            Write-Host "Using verified isolated official llama.cpp $tag Vulkan runtime." -ForegroundColor Green
            Write-Output (Join-Path $runtimeRoot $serverName)
            return
        }
    } catch {}
    Write-Warning "Existing runtime manifest is missing or mismatched; replacing only the private AMDLocalAI runtime."
}

$workRoot = Join-Path $env:TEMP ("amd-llama-v1.2.0-" + [guid]::NewGuid().ToString("N"))
$archivePath = Join-Path $workRoot "llama-vulkan.zip"
$extractDir = Join-Path $workRoot "extract"
$stageDir = Join-Path $workRoot "stage"
try {
    New-Item -ItemType Directory -Force -Path $workRoot,$extractDir,$stageDir | Out-Null

    Write-Host "Downloading official ggml-org Windows x64 Vulkan artifact for stable v1.2.0..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $archiveUrl -OutFile $archivePath -UseBasicParsing
    $actualSha256 = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualSha256 -ne $expectedSha256) {
        throw "Official runtime archive SHA-256 mismatch. Expected $expectedSha256; got $actualSha256. Nothing was installed."
    }
    Write-Host "Official release archive checksum verified." -ForegroundColor Green

    Expand-Archive -LiteralPath $archivePath -DestinationPath $extractDir -Force
    $stagedServer = Get-ChildItem -LiteralPath $extractDir -Filter $serverName -File -Recurse | Select-Object -First 1
    $stagedQuantizer = Get-ChildItem -LiteralPath $extractDir -Filter $quantizerName -File -Recurse | Select-Object -First 1
    if (-not $stagedServer -or -not $stagedQuantizer) {
        throw "The verified upstream archive did not contain both llama-server.exe and llama-quantize.exe."
    }

    # Copy the complete release directory so all required DLLs and backend
    # libraries remain beside the executables. Keep the archive's relative layout.
    $releaseRoot = $stagedServer.Directory.FullName
    Copy-Item -Path (Join-Path $releaseRoot "*") -Destination $stageDir -Recurse -Force
    $serverInStage = Join-Path $stageDir $serverName
    $quantizerInStage = Join-Path $stageDir $quantizerName
    if (-not (Test-Path -LiteralPath $serverInStage) -or -not (Test-Path -LiteralPath $quantizerInStage)) {
        throw "Could not stage the official runtime executables at the isolated install root."
    }

    Write-Host "Checking that the downloaded server exposes the Vulkan backend..." -ForegroundColor Cyan
    $deviceOutput = (& $serverInStage --list-devices 2>&1 | ForEach-Object { "$_" }) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0 -or $deviceOutput -notmatch '(?i)Vulkan') {
        throw "The official server did not enumerate Vulkan. Refusing to install it. Output: $deviceOutput"
    }

    $manifest = [PSCustomObject]@{
        project = "ggml-org/llama.cpp"
        tag = $tag
        release_build_tag = $releaseBuildTag
        commit = $expectedCommit
        backend = "Vulkan"
        artifact = [IO.Path]::GetFileName($archiveUrl)
        sha256 = $actualSha256
        installed_utc = [DateTime]::UtcNow.ToString("o")
        server = $serverName
        quantizer = $quantizerName
    }
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $stageDir "amd-local-runtime.json") -Encoding UTF8

    # Atomic-ish swap with rollback; only the private AMDLocalAI runtime is touched.
    $parent = Split-Path $runtimeRoot -Parent
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    $backupDir = "$runtimeRoot.previous"
    if (Test-Path -LiteralPath $backupDir) { Remove-Item -LiteralPath $backupDir -Recurse -Force }
    if (Test-Path -LiteralPath $runtimeRoot) { Move-Item -LiteralPath $runtimeRoot -Destination $backupDir }
    try {
        Move-Item -LiteralPath $stageDir -Destination $runtimeRoot
    } catch {
        if ((Test-Path -LiteralPath $backupDir) -and -not (Test-Path -LiteralPath $runtimeRoot)) {
            Move-Item -LiteralPath $backupDir -Destination $runtimeRoot
        }
        throw
    }

    Write-Host "Installed isolated official llama.cpp $tag Vulkan runtime." -ForegroundColor Green
    Write-Output (Join-Path $runtimeRoot $serverName)
}
finally {
    if (Test-Path -LiteralPath $workRoot) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}