# Stops the AMD Local AI Engine server started by the launcher.
$ErrorActionPreference = "Stop"
$stateRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI"
$pidFile = Join-Path $stateRoot "server.pid"
if (-not (Test-Path $pidFile)) { Write-Host "No saved AMD Local AI server PID was found."; return }
$serverPid = 0
if (-not [int]::TryParse((Get-Content -LiteralPath $pidFile -Raw).Trim(),[ref]$serverPid)) {
    Remove-Item $pidFile -Force
    throw "The saved server PID file is invalid."
}
$process = Get-Process -Id $serverPid -ErrorAction SilentlyContinue
if ($process) {
    if ($process.ProcessName -ne "llama-server") {
        throw "Saved PID $serverPid now belongs to '$($process.ProcessName)', not llama-server. Refusing to stop it."
    }
    Stop-Process -Id $serverPid -Force
    Write-Host "Stopped AMD Local AI server (PID $serverPid)." -ForegroundColor Green
} else {
    Write-Host "The saved server process is no longer running."
}
Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
