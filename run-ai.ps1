# One-command entry point for the Windows local inference engine.
# Usage:
#   .\run-ai.ps1
#   .\run-ai.ps1 "D:\Models\model.gguf"
#   .\run-ai.ps1 "D:\Models\model.gguf" -Context 4096 -GpuLayers auto
$ErrorActionPreference = "Stop"
$launcher = Join-Path $PSScriptRoot "scripts\amd-local-launch.ps1"
if (-not (Test-Path $launcher -PathType Leaf)) {
    throw "Engine launcher not found: $launcher"
}

# Keep arguments untouched so every option supported by the underlying launcher
# (including future options) can be forwarded without duplicating its parameter list.
& $launcher @args
exit $LASTEXITCODE
