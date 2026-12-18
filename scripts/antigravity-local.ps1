[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"
$root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$settingsDir = Join-Path $HOME ".gemini\antigravity-cli"
$settings = Join-Path $settingsDir "settings.json"
$backup = $null
$oldGeminiKey = $env:GEMINI_API_KEY
$oldGeminiBase = $env:GOOGLE_GEMINI_BASE_URL
$server = $null
$gateway = $null
$agy = Get-Command "agy" -ErrorAction SilentlyContinue
if (-not $agy) { throw "Antigravity CLI command 'agy' was not found. Install Antigravity CLI and sign in once first." }
$python = Get-Command "python" -ErrorAction SilentlyContinue
if (-not $python) { $python = Get-Command "py" -ErrorAction SilentlyContinue }
if (-not $python) { throw "Python 3 is required." }
$pythonExe = $python.Source
$pythonPrefix = @()
if ($python.Name -eq "py.exe") { $pythonPrefix = @("-3") }

try {
    if (-not (Test-Path $settingsDir)) { New-Item -ItemType Directory -Path $settingsDir -Force | Out-Null }
    if (Test-Path $settings) {
        $backup = "$settings.local-ai-backup"
        Copy-Item $settings $backup -Force
        $config = Get-Content $settings -Raw | ConvertFrom-Json
    } else {
        $config = [pscustomobject]@{}
    }
    $config | Add-Member -NotePropertyName modelProvider -NotePropertyValue "gemini" -Force
    [System.IO.File]::WriteAllText($settings, ($config | ConvertTo-Json -Depth 30), (New-Object System.Text.UTF8Encoding($false)))

    Write-Host "Starting AMD Local Engine with adaptive llama.cpp memory fitting..." -ForegroundColor Cyan
    $launcher = Join-Path $PSScriptRoot "amd-local-launch.ps1"
    $server = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile","-ExecutionPolicy","Bypass","-File",$launcher) -PassThru -NoNewWindow
    $ready = $false
    for ($i=0; $i -lt 600; $i++) {
        if ($server.HasExited) { throw "Local model launcher exited before the server became ready. Check its error above." }
        try {
            $null = Invoke-RestMethod "http://127.0.0.1:9931/health" -TimeoutSec 2
            $ready = $true
            break
        } catch { Start-Sleep -Seconds 1 }
    }
    if (-not $ready) { throw "Model server did not become healthy within 10 minutes." }

    Write-Host "Starting Gemini protocol adapter for Antigravity CLI..." -ForegroundColor Cyan
    $adapter = Join-Path $PSScriptRoot "antigravity-gemini-gateway.py"
    $gateway = Start-Process -FilePath $pythonExe -ArgumentList ($pythonPrefix + @($adapter,"--port","9933")) -PassThru -NoNewWindow
    $gatewayReady = $false
    for ($i=0; $i -lt 30; $i++) {
        if ($gateway.HasExited) { throw "Antigravity protocol adapter exited during startup." }
        try {
            $null = Invoke-RestMethod "http://127.0.0.1:9933/" -TimeoutSec 2
            $gatewayReady = $true
            break
        } catch { Start-Sleep -Milliseconds 500 }
    }
    if (-not $gatewayReady) { throw "Antigravity protocol adapter did not become ready." }

    $env:GEMINI_API_KEY = "local-runtime"
    $env:GOOGLE_GEMINI_BASE_URL = "http://127.0.0.1:9933"
    Write-Host "Antigravity CLI -> local Gemini adapter -> context gateway -> llama.cpp" -ForegroundColor Green
    Write-Host "Starting agy. Ctrl+C exits Antigravity and shuts down the local runtime."
    agy
}
finally {
    if ($gateway -and -not $gateway.HasExited) { Stop-Process -Id $gateway.Id -Force -ErrorAction SilentlyContinue }
    if ($server -and -not $server.HasExited) {
        try { taskkill.exe /PID $server.Id /T /F | Out-Null } catch {}
    }
    if ($backup -and (Test-Path $backup)) {
        Copy-Item $backup $settings -Force
        Remove-Item $backup -Force
    } elseif (Test-Path $settings) {
        Remove-Item $settings -Force
    }
    if ($null -eq $oldGeminiKey) { Remove-Item Env:\GEMINI_API_KEY -ErrorAction SilentlyContinue } else { $env:GEMINI_API_KEY = $oldGeminiKey }
    if ($null -eq $oldGeminiBase) { Remove-Item Env:\GOOGLE_GEMINI_BASE_URL -ErrorAction SilentlyContinue } else { $env:GOOGLE_GEMINI_BASE_URL = $oldGeminiBase }
}
