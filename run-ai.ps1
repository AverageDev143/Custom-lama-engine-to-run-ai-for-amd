# One-command entry point for the Windows local inference engine.
# Usage:
#   .\run-ai.ps1
#   .\run-ai.ps1 "D:\Models\model.gguf"
#   .\run-ai.ps1 -Context 4096 -GpuLayers auto
[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments=$true)]
    [string[]]$Arguments
)

$ErrorActionPreference = "Stop"
$launcher = Join-Path $PSScriptRoot "scripts\amd-local-launch.ps1"
if (-not (Test-Path $launcher -PathType Leaf)) {
    throw "Engine launcher not found: $launcher"
}

& $launcher @Arguments
exit $LASTEXITCODE
