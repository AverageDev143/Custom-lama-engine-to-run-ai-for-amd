# Builds and installs the project's only inference runtime:
# official ggml-org/llama.cpp stable v1.2.0 with the Vulkan backend.
[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"

$tag = "v1.2.0"
$expectedCommit = "7b923e60af99239b876f33c192b736623ab573cf"
$runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp\upstream\$tag\vulkan"
$serverName = "llama-server.exe"
$quantizerName = "llama-quantize.exe"

# Reuse only a complete install whose manifest matches the pinned source.
$manifestPath = Join-Path $runtimeRoot "amd-local-runtime.json"
if ((Test-Path -LiteralPath (Join-Path $runtimeRoot $serverName)) -and
    (Test-Path -LiteralPath (Join-Path $runtimeRoot $quantizerName)) -and
    (Test-Path -LiteralPath $manifestPath)) {
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($manifest.project -eq "ggml-org/llama.cpp" -and
            $manifest.tag -eq $tag -and $manifest.commit -eq $expectedCommit -and
            $manifest.backend -eq "Vulkan") {
            Write-Host "Using verified official llama.cpp $tag Vulkan runtime." -ForegroundColor Green
            Write-Output (Join-Path $runtimeRoot $serverName)
            return
        }
    } catch {}
    Write-Warning "Existing official runtime manifest is missing or mismatched; rebuilding it."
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
    throw "No Visual Studio installation with the x64 C++ toolchain was found."
}
$vsDevCmd = Join-Path $vsPath "Common7\Tools\VsDevCmd.bat"
if (-not (Test-Path -LiteralPath $vsDevCmd -PathType Leaf)) {
    throw "Visual Studio developer environment script was not found: $vsDevCmd"
}
if ([string]::IsNullOrWhiteSpace($env:VULKAN_SDK)) {
    throw "The LunarG Vulkan SDK is required. Install it and retry; the installer will not substitute a CPU build."
}
$vulkanHeader = Join-Path $env:VULKAN_SDK "Include\vulkan\vulkan.h"
$vulkanImport = Join-Path $env:VULKAN_SDK "Lib\vulkan-1.lib"
if (-not (Test-Path -LiteralPath $vulkanHeader) -or -not (Test-Path -LiteralPath $vulkanImport)) {
    throw "VULKAN_SDK is set, but the Vulkan header or import library is missing. Repair the Vulkan SDK installation."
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
    Write-Host "Verified official source commit $actualCommit." -ForegroundColor Green

    $configureArgs = @(
        "-S",$sourceDir,"-B",$buildDir,"-G","Ninja",
        "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_C_COMPILER=cl","-DCMAKE_CXX_COMPILER=cl",
        "-DGGML_VULKAN=ON",
        "-DLLAMA_BUILD_SERVER=ON",
        "-DLLAMA_BUILD_TOOLS=ON",
        "-DLLAMA_BUILD_TESTS=OFF",
        "-DLLAMA_CURL=OFF"
    )
    Write-Host "Configuring official stable Vulkan build..." -ForegroundColor Cyan
    & cmake @configureArgs
    if ($LASTEXITCODE -ne 0) { throw "CMake configuration failed for official llama.cpp $tag Vulkan." }

    Write-Host "Building llama-server and llama-quantize..." -ForegroundColor Cyan
    & cmake --build $buildDir --target llama-server llama-quantize --parallel
    if ($LASTEXITCODE -ne 0) { throw "Official llama.cpp Vulkan build failed." }

    $buildBin = Join-Path $buildDir "bin"
    if (-not (Test-Path -LiteralPath $buildBin -PathType Container)) {
        throw "Build completed without the expected output directory: $buildBin"
    }
    Copy-Item -Path (Join-Path $buildBin "*") -Destination $stageDir -Recurse -Force
    $stagedServer = Get-ChildItem -LiteralPath $stageDir -Filter $serverName -File -Recurse | Select-Object -First 1
    $stagedQuantizer = Get-ChildItem -LiteralPath $stageDir -Filter $quantizerName -File -Recurse | Select-Object -First 1
    if (-not $stagedServer -or -not $stagedQuantizer) {
        throw "The build did not produce both llama-server.exe and llama-quantize.exe."
    }
    $deviceOutput = (& $stagedServer.FullName --list-devices 2>&1 | ForEach-Object { "$_" }) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0 -or $deviceOutput -notmatch '(?i)Vulkan') {
        throw "The built server did not enumerate Vulkan. Refusing to install it. Output: $deviceOutput"
    }
    $manifest = [PSCustomObject]@{
        project = "ggml-org/llama.cpp"
        tag = $tag
        commit = $actualCommit
        backend = "Vulkan"
        build_type = "Release"
        built_utc = [DateTime]::UtcNow.ToString("o")
        server = $serverName
        quantizer = $quantizerName
    }
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $stageDir "amd-local-runtime.json") -Encoding UTF8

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
    Write-Host "Installed official llama.cpp $tag Vulkan runtime." -ForegroundColor Green
    Write-Output (Join-Path $runtimeRoot $serverName)
}
finally {
    if (Test-Path -LiteralPath $workRoot) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
