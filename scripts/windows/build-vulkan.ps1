[CmdletBinding()]
param(
    [ValidateRange(1,64)][int]$Jobs = 4,
    [string]$BuildDirectory = "build-vulkan"
)
$ErrorActionPreference = "Stop"
$root = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$build = Join-Path $root $BuildDirectory

if (-not (Get-Command cmake -ErrorAction SilentlyContinue)) {
    throw "CMake is required. Install CMake and Visual Studio 2022 C++ build tools."
}
if (-not (Get-Command ninja -ErrorAction SilentlyContinue)) {
    throw "Ninja is required. Install Ninja and ensure ninja.exe is on PATH."
}

Write-Host "Configuring isolated Windows Release + Vulkan build at $build" -ForegroundColor Cyan
$configureArgs = @("-S",$root,"-B",$build,"-G","Ninja","-DCMAKE_BUILD_TYPE=Release","-DGGML_VULKAN=ON","-DGGML_NATIVE=ON","-DLLAMA_BUILD_SERVER=ON")
& cmake @configureArgs
if ($LASTEXITCODE -ne 0) { throw "CMake configure failed with exit code $LASTEXITCODE." }

& cmake --build $build --target llama-server --parallel $Jobs
if ($LASTEXITCODE -ne 0) { throw "llama-server build failed with exit code $LASTEXITCODE." }

$server = Join-Path $build "bin\llama-server.exe"
if (-not (Test-Path $server)) { throw "Build completed but llama-server.exe was not found at $server." }
Write-Host "Build complete. Devices reported by this binary:" -ForegroundColor Green
& $server --list-devices
if ($LASTEXITCODE -ne 0) { throw "Device enumeration failed." }
Write-Host "To launch with detected Vulkan offload:"
Write-Host ('.\scripts\amd-local-launch.ps1 -ServerPath "'+$server+'" -GpuLayers auto -Model "D:\Models\model.gguf"')
Write-Host "To force CPU-only comparison:"
Write-Host ('.\scripts\amd-local-launch.ps1 -ServerPath "'+$server+'" -GpuLayers 0 -Model "D:\Models\model.gguf"')
