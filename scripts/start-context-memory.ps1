[CmdletBinding()]
param(
    [int]$Port = 9931,
    [int]$UpstreamPort = 9932,
    [int]$PromptBudget = 3000,
    [int]$RetrievalLimit = 6,
    [string]$DatabasePath,
    [string]$UpstreamApiKey = "local-engine",
    [switch]$Stop
)
$ErrorActionPreference = "Stop"
$stateRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\memory"
New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null
$pidFile = Join-Path $stateRoot "context-proxy.pid"
$stdoutLog = Join-Path $stateRoot "context-proxy.stdout.log"
$stderrLog = Join-Path $stateRoot "context-proxy.stderr.log"
if ($Stop) {
    if (Test-Path $pidFile) {
        $proxyPid = 0
        if ([int]::TryParse((Get-Content $pidFile -Raw).Trim(),[ref]$proxyPid)) {
            $proc = Get-Process -Id $proxyPid -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -match "python") {
                Stop-Process -Id $proxyPid -Force
                Write-Host "Stopped SQLite context proxy (PID $proxyPid)."
            }
        }
        Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
    }
    return
}
$python = Get-Command python.exe -ErrorAction SilentlyContinue
if (-not $python) { $python = Get-Command python -ErrorAction Stop }
$scriptPath = Join-Path $PSScriptRoot "context-memory-proxy.py"
if (-not (Test-Path $scriptPath -PathType Leaf)) { throw "Context proxy not found: $scriptPath" }
if (-not $DatabasePath) { $DatabasePath = Join-Path $stateRoot "context.db" }
try {
    Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 2 -ErrorAction Stop | Out-Null
    throw "Port $Port already has a service. Stop it or select another port."
} catch {
    if ($_.Exception.Message -like "Port $Port already has a service*") { throw }
}
$arguments = @(
    '"' + $scriptPath + '"',
    "--listen","127.0.0.1",
    "--port","$Port",
    "--upstream","http://127.0.0.1:$UpstreamPort",
    "--db",('"' + $DatabasePath + '"'),
    "--prompt-budget","$PromptBudget",
    "--retrieval-limit","$RetrievalLimit",
    "--upstream-api-key",('"' + $UpstreamApiKey + '"')
)
$process = Start-Process -FilePath $python.Source -ArgumentList ($arguments -join " ") -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog
Set-Content -LiteralPath $pidFile -Value $process.Id -Encoding ASCII
$ready = $false
for ($i=0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 500
    if ($process.HasExited) { break }
    try {
        Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 1 -ErrorAction Stop | Out-Null
        $ready = $true
        break
    } catch {}
}
if (-not $ready) {
    if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
    if (Test-Path $stderrLog) { Get-Content $stderrLog -Tail 30 }
    throw "Context proxy did not become healthy."
}
Write-Host "SQLite context proxy is ready: http://127.0.0.1:$Port/v1"
Write-Host "llama-server upstream: http://127.0.0.1:$UpstreamPort"
Write-Host "Database: $DatabasePath"
Write-Host "Approximate prompt budget: $PromptBudget tokens; retrieval limit: $RetrievalLimit"
Write-Host "Stop it with: .\scripts\start-context-memory.ps1 -Stop"
