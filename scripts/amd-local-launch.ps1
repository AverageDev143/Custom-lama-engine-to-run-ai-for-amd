[CmdletBinding()]
param(
    [Parameter(Position=0)][string]$Model,
    [string]$ServerPath,
    [int]$Context = 8192,
    [int]$Parallel = 1,
    [int]$Port = 9931,
    [int]$FitTargetMiB = 1024,
    [switch]$NoMoeCacheFit,
    [switch]$NoLazyLoading,
    [switch]$NoMetrics,
    [Parameter(ValueFromRemainingArguments=$true)][string[]]$ExtraArgs
)
$ErrorActionPreference = "Stop"
if (-not $Model) {
    $python = Get-Command "py" -ErrorAction SilentlyContinue
    if ($python) { $pythonExe = $python.Source; $pythonArgs = @("-3") }
    else {
        $python = Get-Command "python" -ErrorAction SilentlyContinue
        if (-not $python) { throw "Python 3 is required for automatic model discovery. Pass a GGUF path manually or install Python 3." }
        $pythonExe = $python.Source; $pythonArgs = @()
    }
    $scanner = Join-Path $PSScriptRoot "discover-local-models.py"
    $jsonText = (& $pythonExe @pythonArgs $scanner --format gguf --json) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0) { throw "Local model discovery failed." }
    $models = @(ConvertFrom-Json -InputObject $jsonText)
    if ($models.Count -eq 0) { throw "No GGUF models found in LM Studio or Unsloth/Hugging Face caches. Use -Model or set LOCAL_AI_MODEL_PATHS." }
    Write-Host "Discovered GGUF models:" -ForegroundColor Cyan
    for ($i=0; $i -lt $models.Count; $i++) {
        Write-Host ("[{0}] {1} | {2} GiB | {3}" -f ($i+1),$models[$i].name,$models[$i].size_gib,$models[$i].source)
        Write-Host ("    {0}" -f $models[$i].display_path)
    }
    $choice = Read-Host "Select model number"
    $index = 0
    if (-not [int]::TryParse($choice,[ref]$index) -or $index -lt 1 -or $index -gt $models.Count) { throw "Invalid model selection." }
    $Model = $models[$index-1].path
}
if (-not $ServerPath) {
    $candidates = @(
        (Join-Path $PSScriptRoot "..\build\bin\llama-server.exe"),
        (Join-Path $PSScriptRoot "..\build\bin\Release\llama-server.exe"),
        (Join-Path $PSScriptRoot "..\build\bin\RelWithDebInfo\llama-server.exe")
    )
    $ServerPath = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $ServerPath) {
    $cmd = Get-Command "llama-server.exe" -ErrorAction SilentlyContinue
    if ($cmd) { $ServerPath = $cmd.Source }
}
if (-not $ServerPath -or -not (Test-Path $ServerPath)) { throw "llama-server.exe not found. Build llama.cpp or pass -ServerPath." }
if (-not (Test-Path $Model)) { throw "Model file not found: $Model" }
if ($Context -lt 512 -or $Parallel -lt 1) { throw "Context must be >= 512 and Parallel must be >= 1." }

$os = Get-CimInstance Win32_OperatingSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$computer = Get-CimInstance Win32_ComputerSystem
$ramGiB = [math]::Round($computer.TotalPhysicalMemory / 1GB, 1)
Write-Host ""
Write-Host "AMD Local Engine - adaptive launch" -ForegroundColor Cyan
Write-Host ("CPU: {0}" -f $cpu.Name)
Write-Host ("RAM: {0} GiB total; {1} GiB currently free" -f $ramGiB, [math]::Round($os.FreePhysicalMemory / 1MB, 1))
Write-Host "GPU inventory:"
Get-CimInstance Win32_VideoController | ForEach-Object {
    $vram = if ($_.AdapterRAM) { [math]::Round($_.AdapterRAM / 1GB, 1) } else { "shared/unknown" }
    Write-Host (" - {0} ({1} GiB reported)" -f $_.Name, $vram)
}
Write-Host ""
Write-Host "llama.cpp devices:"
& $ServerPath --list-devices
if ($LASTEXITCODE -ne 0) { throw "Device enumeration failed with exit code $LASTEXITCODE." }

$argsList = @("--model",(Resolve-Path $Model).Path,"--ctx-size","$Context","--parallel","$Parallel","--fit","on","--fit-target","$FitTargetMiB","--host","127.0.0.1","--port","$Port","--slots")
if (-not $NoMetrics) { $argsList += "--metrics" }
if (-not $NoMoeCacheFit) { $argsList += "--moe-cache-fit" }
if (-not $NoLazyLoading) { $argsList += @("--lazy-mode","auto") }
if ($env:LLAMA_MOE_CACHE_CPU_SHARE) {
    $share = 0.0
    if (-not [double]::TryParse($env:LLAMA_MOE_CACHE_CPU_SHARE,[ref]$share) -or $share -lt 0 -or $share -gt 1) { throw "LLAMA_MOE_CACHE_CPU_SHARE must be between 0 and 1." }
    $argsList += @("--moe-cache-cpu-share","$share")
}
if ($ExtraArgs) { $argsList += $ExtraArgs }
Write-Host ""
Write-Host "Starting local API at http://127.0.0.1:$Port" -ForegroundColor Green
if (-not $NoMetrics) { Write-Host "Metrics: http://127.0.0.1:$Port/metrics" }
Write-Host "Slots:   http://127.0.0.1:$Port/slots"
Write-Host "Use Ctrl+C to stop. Extra arguments are appended."
& $ServerPath @argsList
exit $LASTEXITCODE
