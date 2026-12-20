[CmdletBinding()]
param([int]$Port = 9931,[string]$ApiKey = "local-engine",[string]$Model)
$ErrorActionPreference = "Stop"
$baseUrl = "http://127.0.0.1:$Port/v1"
try {
    $headers = @{ Authorization = "Bearer $ApiKey" }
    $catalog = Invoke-RestMethod -Uri "$baseUrl/models" -Headers $headers -TimeoutSec 5
} catch {
    throw "Cannot reach the local OpenAI API at $baseUrl. Start the engine first with .\run-ai.ps1. Details: $_"
}
if (-not $Model) { $Model = [string]$catalog.data[0].id }
if ([string]::IsNullOrWhiteSpace($Model)) { throw "The server returned no model ID from /v1/models." }
$env:OPENAI_BASE_URL = $baseUrl
$env:OPENAI_API_KEY = $ApiKey
$env:OPENAI_MODEL = $Model
$env:LLM_MODEL = $Model
Write-Host "OpenAI-compatible environment configured for this PowerShell session:" -ForegroundColor Green
Write-Host "  OPENAI_BASE_URL=$baseUrl"
Write-Host "  OPENAI_MODEL=$Model"
$hermes = Get-Command "hermes" -ErrorAction SilentlyContinue
if ($hermes) {
    Write-Host ""
    Write-Host "Configuring Hermes Agent..." -ForegroundColor Cyan
    & $hermes.Source config set model.provider custom
    if ($LASTEXITCODE -ne 0) { throw "Hermes could not save model.provider." }
    & $hermes.Source config set model.base_url $baseUrl
    if ($LASTEXITCODE -ne 0) { throw "Hermes could not save model.base_url." }
    & $hermes.Source config set model.default $Model
    if ($LASTEXITCODE -ne 0) { throw "Hermes could not save model.default." }
    & $hermes.Source config set OPENAI_API_KEY $ApiKey
    if ($LASTEXITCODE -ne 0) { throw "Hermes could not save OPENAI_API_KEY." }
    Write-Host "Hermes now points to the local engine. Run: hermes" -ForegroundColor Green
} else {
    Write-Host ""
    Write-Host "Hermes CLI was not found. Install Hermes, then run hermes model and select Custom endpoint." -ForegroundColor Yellow
    Write-Host "URL: $baseUrl | API key: $ApiKey | Model: $Model"
}
Write-Host ""
Write-Host "Other OpenAI-compatible clients can use:" -ForegroundColor Cyan
Write-Host "  Base URL: $baseUrl"
Write-Host "  API key:  $ApiKey"
Write-Host "  Model:    $Model"
Write-Host ""
Write-Host "Google Antigravity CLI uses Gemini-compatible requests, not OpenAI chat completions."
Write-Host "It cannot connect directly to this endpoint. Use Hermes or another OpenAI-compatible client."
Write-Host "These variables are set only in this PowerShell session; run this script again in new terminals."
