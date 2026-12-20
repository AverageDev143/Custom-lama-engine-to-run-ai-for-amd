# Installs private llama.cpp runtimes into a per-user cache.
# Unsloth uses its pinned, SHA-256-verified prebuilt. Official upstream stable
# is built from an exact tagged commit with Vulkan enabled because v1.2.0
# does not publish a Windows Vulkan binary asset.
[CmdletBinding()]
param([ValidateSet("auto","vulkan","cpu","upstream-vulkan")][string]$Backend = "auto")
$ErrorActionPreference = "Stop"

$runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp"
$runtimeFamily = "unsloth"
$tag = "b13171-mix-ed41b12"
$installDir = $null

if ($Backend -eq "upstream-vulkan") {
    $runtimeFamily = "upstream"
    $tag = "v1.2.0"
    $selectedBackend = "vulkan"
    $expectedCommit = "7b923e60af99239b876f33c192b736623ab573cf"
    $installDir = Join-Path (Join-Path (Join-Path $runtimeRoot $runtimeFamily) $tag) $selectedBackend

    $existingServer = Get-ChildItem -LiteralPath $installDir -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    $existingQuantizer = Get-ChildItem -LiteralPath $installDir -Filter "llama-quantize.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($existingServer -and $existingQuantizer) {
        Write-Host "Using cached official llama.cpp $tag Vulkan build." -ForegroundColor Green
        Write-Output $existingServer.FullName
        return
    }

    foreach ($tool in @("git","cmake")) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "Official llama.cpp $tag must be built from source: '$tool' is missing. Install Git and CMake, then retry."
        }
    }

    $vswhere = Join-Path ($env:ProgramFiles + " (x86)") "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) {
        throw "Visual Studio C++ Build Tools are required. Install Visual Studio 2022 or newer with the Desktop development with C++ workload."
    }
    $vsPath = (& $vswhere -latest -products "*" -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($vsPath)) {
        throw "No Visual Studio installation with the x64 C++ toolchain was found. Install the Desktop development with C++ workload."
    }
    $vsDevCmd = Join-Path $vsPath "Common7\Tools\VsDevCmd.bat"
    if (-not (Test-Path -LiteralPath $vsDevCmd -PathType Leaf)) {
        throw "Visual Studio developer environment script was not found: $vsDevCmd"
    }

    if ([string]::IsNullOrWhiteSpace($env:VULKAN_SDK)) {
        throw "The Vulkan SDK is required to compile llama.cpp with GGML_VULKAN=ON. Install the official LunarG Vulkan SDK and retry."
    }
    $vulkanHeader = Join-Path $env:VULKAN_SDK "Include\vulkan\vulkan.h"
    $vulkanImport = Join-Path $env:VULKAN_SDK "Lib\vulkan-1.lib"
    if (-not (Test-Path -LiteralPath $vulkanHeader) -or -not (Test-Path -LiteralPath $vulkanImport)) {
        throw "VULKAN_SDK is set, but its Include\vulkan\vulkan.h or Lib\vulkan-1.lib is missing. Repair the Vulkan SDK installation."
    }

    $envLines = & $env:ComSpec /d /s /c ('call "' + $vsDevCmd + '" -no_logo -arch=x64 -host_arch=x64 && set')
    if ($LASTEXITCODE -ne 0) { throw "Could not initialize the Visual Studio x64 C++ build environment." }
    foreach ($line in $envLines) {
        if ($line -match '^([^=]+)=(.*)$') {
            [Environment]::SetEnvironmentVariable($matches[1],$matches[2],"Process")
        }
    }

    $ninja = Get-Command "ninja" -ErrorAction SilentlyContinue
    if (-not $ninja) {
        $vsNinja = Join-Path $vsPath "Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe"
        if (Test-Path -LiteralPath $vsNinja -PathType Leaf) {
            $env:PATH = (Split-Path $vsNinja -Parent) + ";" + $env:PATH
        } else {
            throw "Ninja was not found. Install Ninja or the Visual Studio CMake tools component."
        }
    }

    $workRoot = Join-Path $env:TEMP ("amd-llama-v1.2.0-" + [guid]::NewGuid().ToString("N"))
    $sourceDir = Join-Path $workRoot "source"
    $buildDir = Join-Path $workRoot "build"
    $stageDir = Join-Path $workRoot "stage"
    try {
        New-Item -ItemType Directory -Force -Path $workRoot,$stageDir | Out-Null
        Write-Host "Cloning official llama.cpp tag $tag..." -ForegroundColor Cyan
        & git clone --filter=blob:none --no-checkout https://github.com/ggml-org/llama.cpp.git $sourceDir
        if ($LASTEXITCODE -ne 0) { throw "Could not clone the official llama.cpp repository." }
        & git -C $sourceDir checkout --detach $tag
        if ($LASTEXITCODE -ne 0) { throw "Could not check out official llama.cpp tag $tag." }
        $actualCommit = (& git -C $sourceDir rev-parse HEAD).Trim()
        if ($actualCommit -ne $expectedCommit) {
            throw "Stable source commit mismatch. Expected $expectedCommit; got $actualCommit. Refusing to build."
        }
        Write-Host "Verified source tag $tag at commit $actualCommit." -ForegroundColor Green

        Write-Host "Configuring official Vulkan build..." -ForegroundColor Cyan
        $configureArgs = @(
            "-S",$sourceDir,
            "-B",$buildDir,
            "-G","Ninja",
            "-DCMAKE_BUILD_TYPE=Release",
            "-DCMAKE_C_COMPILER=cl",
            "-DCMAKE_CXX_COMPILER=cl",
            "-DGGML_VULKAN=ON",
            "-DLLAMA_BUILD_SERVER=ON",
            "-DLLAMA_BUILD_TOOLS=ON",
            "-DLLAMA_BUILD_TESTS=OFF",
            "-DLLAMA_CURL=OFF"
        )
        & cmake @configureArgs
        if ($LASTEXITCODE -ne 0) { throw "CMake configuration failed for official llama.cpp $tag Vulkan." }

        Write-Host "Building llama-server and llama-quantize. This can take several minutes..." -ForegroundColor Cyan
        & cmake --build $buildDir --target llama-server llama-quantize --parallel
        if ($LASTEXITCODE -ne 0) { throw "Official llama.cpp Vulkan build failed." }

        $buildBin = Join-Path $buildDir "bin"
        if (-not (Test-Path -LiteralPath $buildBin -PathType Container)) {
            throw "Build completed without the expected output directory: $buildBin"
        }
        Copy-Item -Path (Join-Path $buildBin "*") -Destination $stageDir -Recurse -Force
        $stagedServer = Get-ChildItem -LiteralPath $stageDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
        $stagedQuantizer = Get-ChildItem -LiteralPath $stageDir -Filter "llama-quantize.exe" -File -Recurse | Select-Object -First 1
        if (-not $stagedServer -or -not $stagedQuantizer) {
            throw "The build did not produce both llama-server.exe and llama-quantize.exe."
        }

        $deviceOutput = (& $stagedServer.FullName --list-devices 2>&1 | ForEach-Object { "$_" }) -join [Environment]::NewLine
        if ($LASTEXITCODE -ne 0 -or $deviceOutput -notmatch '(?i)Vulkan') {
            throw "The newly built server did not enumerate a Vulkan backend. Refusing to install it. Output: $deviceOutput"
        }

        $manifest = [PSCustomObject]@{
            project = "ggml-org/llama.cpp"
            tag = $tag
            commit = $actualCommit
            backend = "Vulkan"
            build_type = "Release"
            built_utc = [DateTime]::UtcNow.ToString("o")
            server = "llama-server.exe"
            quantizer = "llama-quantize.exe"
        }
        $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $stageDir "amd-local-runtime.json") -Encoding UTF8

        New-Item -ItemType Directory -Force -Path (Split-Path $installDir -Parent) | Out-Null
        if (Test-Path -LiteralPath $installDir) {
            Remove-Item -LiteralPath $installDir -Recurse -Force
        }
        Move-Item -LiteralPath $stageDir -Destination $installDir
        $installedServer = Get-ChildItem -LiteralPath $installDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
        if (-not $installedServer) { throw "Runtime installation completed but llama-server.exe is missing." }
        Write-Host "Installed official llama.cpp $tag (Vulkan) from the pinned stable source commit." -ForegroundColor Green
        Write-Output $installedServer.FullName
        return
    }
    finally {
        if (Test-Path -LiteralPath $workRoot) {
            Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

if ($Backend -eq "cpu") {
    $selectedBackend = "cpu"
    $assetName = "app-b13171-mix-ed41b12-windows-x64-cpu.zip"
    $chosenHash = "bd0c06fc55948147d298a35ae8fd7d50952cdf277598e5345632c91fc9bfe6f7"
    $downloadUrl = "https://github.com/unslothai/llama.cpp/releases/download/$tag/$assetName"
    $assetSize = 20464202
} else {
    $selectedBackend = "vulkan"
    $assetName = "app-b13171-mix-ed41b12-windows-x64-vulkan.zip"
    $chosenHash = "f868443d144d3bcc2ae2b13b8c93f787f47cb09ba1cb88694b399ccd12277cfc"
    $downloadUrl = "https://github.com/unslothai/llama.cpp/releases/download/$tag/$assetName"
    $assetSize = 27358908
}
$chosenAsset = [PSCustomObject]@{ name=$assetName; browser_download_url=$downloadUrl; size=$assetSize }
$installDir = Join-Path (Join-Path (Join-Path $runtimeRoot $runtimeFamily) $tag) $selectedBackend
New-Item -ItemType Directory -Force -Path $installDir | Out-Null
$existing = Get-ChildItem -LiteralPath $installDir -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if ($existing) {
    Write-Host "Using cached $runtimeFamily llama.cpp $tag" -ForegroundColor Green
    Write-Output $existing.FullName
    return
}

$tempZip = Join-Path $env:TEMP ("amd-llama-" + [guid]::NewGuid().ToString("N") + ".zip")
$tempDir = Join-Path $env:TEMP ("amdllrt-" + [guid]::NewGuid().ToString("N"))
try {
    Write-Host ("Downloading {0} ({1:N1} MB)..." -f $chosenAsset.name,($chosenAsset.size / 1MB)) -ForegroundColor Cyan
    Invoke-WebRequest -Uri $chosenAsset.browser_download_url -OutFile $tempZip -Headers @{ "User-Agent" = "AMD-Local-AI-Engine" } -UseBasicParsing
    $actualHash = (Get-FileHash -LiteralPath $tempZip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $chosenHash.ToLowerInvariant()) {
        throw "GitHub release asset SHA-256 verification failed for $($chosenAsset.name)."
    }
    Write-Host "GitHub release asset SHA-256 verified." -ForegroundColor Green
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    Expand-Archive -LiteralPath $tempZip -DestinationPath $tempDir -Force
    $server = Get-ChildItem -LiteralPath $tempDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $server) { throw "The selected archive did not contain llama-server.exe." }
    Copy-Item -Path (Join-Path $server.Directory.FullName "*") -Destination $installDir -Recurse -Force
    $installed = Get-ChildItem -LiteralPath $installDir -Filter "llama-server.exe" -File -Recurse | Select-Object -First 1
    if (-not $installed) { throw "Runtime extraction completed but llama-server.exe is missing." }
    Write-Host ("Installed {0} llama.cpp {1}" -f $runtimeFamily,$tag) -ForegroundColor Green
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