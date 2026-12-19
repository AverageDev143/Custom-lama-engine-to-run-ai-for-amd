[CmdletBinding()]
param(
    [Parameter(Position=0)][string]$Model,
    [string]$ServerPath,
    [int]$Context = 4096,
    [int]$Parallel = 1,
    [int]$Port = 9931,
    [int]$FitTargetMiB = 1024,
    [ValidatePattern('^(auto|[0-9]+)    [switch]$AllowLowMemory,
    [switch]$NoMoeCacheFit,
    [switch]$NoLazyLoading,
    [switch]$NoMetrics,
    [Parameter(ValueFromRemainingArguments=$true)][string[]]$ExtraArgs
)
$ErrorActionPreference = "Stop"
function Get-PythonCommand {
    $py = Get-Command "py" -ErrorAction SilentlyContinue
    if ($py) { return @{ Exe = $py.Source; Args = @("-3") } }
    $python = Get-Command "python" -ErrorAction SilentlyContinue
    if ($python) { return @{ Exe = $python.Source; Args = @() } }
    throw "Python 3 is required for model discovery and memory preflight."
}
$pythonCommand = Get-PythonCommand
$pythonArgs = $pythonCommand.Args
if (-not $Model) {
    $scanner = Join-Path $PSScriptRoot "discover-local-models.py"
    $jsonText = (& $pythonCommand.Exe @pythonArgs $scanner --format gguf --json) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0) { throw "Local model discovery failed." }
    $models = @(ConvertFrom-Json -InputObject $jsonText)
    if ($models.Count -eq 0) { throw "No GGUF models found. Use -Model or set LOCAL_AI_MODEL_PATHS." }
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
if (-not (Test-Path $Model -PathType Leaf)) { throw "Model file not found: $Model" }
if ($Context -lt 512 -or $Parallel -lt 1) { throw "Context must be >= 512 and Parallel must be >= 1." }
$preflight = Join-Path $PSScriptRoot "preflight-model.py"
$preflightArgs = @($preflight, (Resolve-Path $Model).Path, "--requested-context", "$Context", "--json")
if ($AllowLowMemory) { $preflightArgs += "--allow-low-memory" }
$preflightJson = (& $pythonCommand.Exe @pythonArgs @preflightArgs) -join [Environment]::NewLine
$preflightExit = $LASTEXITCODE
if ($preflightExit -ne 0) {
    if ($preflightExit -eq 3) { throw "Memory safety check blocked launch. Close other applications or explicitly use -AllowLowMemory." }
    throw "Model memory preflight failed (exit $preflightExit)."
}
$preflightResult = ConvertFrom-Json -InputObject $preflightJson
if ($preflightResult.risk -eq "high") {
    Write-Warning "The model file is much larger than currently available RAM. Heavy paging may freeze Windows."
    $confirm = Read-Host "Continue anyway? Type YES to continue"
    if ($confirm -cne "YES") { throw "Launch cancelled by memory safety guard." }
}
if ($Context -gt $preflightResult.recommended_context) {
    Write-Warning "Reducing context from $Context to $($preflightResult.recommended_context) to protect available RAM."
    $Context = [int]$preflightResult.recommended_context
}
Write-Host ("Preflight: {0} GiB model; {1} GiB RAM available; risk={2}" -f $preflightResult.model_size_gib,$preflightResult.available_ram_gib,$preflightResult.risk) -ForegroundColor Cyan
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
$os = Get-CimInstance Win32_OperatingSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$computer = Get-CimInstance Win32_ComputerSystem
$ramGiB = [math]::Round($computer.TotalPhysicalMemory / 1GB, 1)
Write-Host ""
Write-Host "AMD Local Engine - protected launch" -ForegroundColor Cyan
Write-Host ("CPU: {0}" -f $cpu.Name)
Write-Host ("RAM: {0} GiB total; {1} GiB currently free" -f $ramGiB, [math]::Round($os.FreePhysicalMemory / 1MB, 1))
Write-Host "GPU inventory:"
Get-CimInstance Win32_VideoController | ForEach-Object {
    $vram = if ($_.AdapterRAM) { [math]::Round($_.AdapterRAM / 1GB, 1) } else { "shared/unknown" }
    Write-Host (" - {0} ({1} GiB reported)" -f $_.Name, $vram)
}
Write-Host ""
Write-Host "llama.cpp devices:"
$deviceOutput = (& $ServerPath --list-devices 2>&1 | Out-String)
$deviceExit = $LASTEXITCODE
Write-Host $deviceOutput
if ($deviceExit -ne 0) { throw "Device enumeration failed with exit code $deviceExit." }
if ($GpuLayers -eq "auto") {
    if ($deviceOutput -match '(?im)^\\s*Vulkan[0-9]*:') {
        $GpuLayers = "99"
        Write-Host "Vulkan device detected; requesting GPU layer offload with memory fitting enabled." -ForegroundColor Green
    } else {
        $GpuLayers = "0"
        Write-Warning "No Vulkan device reported by this server. Keeping CPU inference."
    }
}
$argsList = @(
    "--model",(Resolve-Path $Model).Path,
    "--ctx-size","$Context",
    "--parallel","$Parallel",
    "--batch-size","256",
    "--ubatch-size","128",
    "--fit","on",
    "--fit-ctx","1024",
    "--fit-target","$FitTargetMiB",
    "--host","127.0.0.1",
    "--port","$Port",
    "--slots"
)
$argsList += @("--n-gpu-layers", $GpuLayers)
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
Write-Host ("Safety: context={0}, batch=256, ubatch=128, fit margin={1} MiB, parallel={2}" -f $Context,$FitTargetMiB,$Parallel)
Write-Host "Use Ctrl+C to stop. Extra arguments are appended."
& $ServerPath @argsList
exit $LASTEXITCODE
)][string]$GpuLayers = "0",
    [switch]$AllowLowMemory,
    [switch]$NoMoeCacheFit,
    [switch]$NoLazyLoading,
    [switch]$NoMetrics,
    [Parameter(ValueFromRemainingArguments=$true)][string[]]$ExtraArgs
)
$ErrorActionPreference = "Stop"
function Get-PythonCommand {
    $py = Get-Command "py" -ErrorAction SilentlyContinue
    if ($py) { return @{ Exe = $py.Source; Args = @("-3") } }
    $python = Get-Command "python" -ErrorAction SilentlyContinue
    if ($python) { return @{ Exe = $python.Source; Args = @() } }
    throw "Python 3 is required for model discovery and memory preflight."
}
$pythonCommand = Get-PythonCommand
$pythonArgs = $pythonCommand.Args
if (-not $Model) {
    $scanner = Join-Path $PSScriptRoot "discover-local-models.py"
    $jsonText = (& $pythonCommand.Exe @pythonArgs $scanner --format gguf --json) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0) { throw "Local model discovery failed." }
    $models = @(ConvertFrom-Json -InputObject $jsonText)
    if ($models.Count -eq 0) { throw "No GGUF models found. Use -Model or set LOCAL_AI_MODEL_PATHS." }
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
if (-not (Test-Path $Model -PathType Leaf)) { throw "Model file not found: $Model" }
if ($Context -lt 512 -or $Parallel -lt 1) { throw "Context must be >= 512 and Parallel must be >= 1." }
$preflight = Join-Path $PSScriptRoot "preflight-model.py"
$preflightArgs = @($preflight, (Resolve-Path $Model).Path, "--requested-context", "$Context", "--json")
if ($AllowLowMemory) { $preflightArgs += "--allow-low-memory" }
$preflightJson = (& $pythonCommand.Exe @pythonArgs @preflightArgs) -join [Environment]::NewLine
$preflightExit = $LASTEXITCODE
if ($preflightExit -ne 0) {
    if ($preflightExit -eq 3) { throw "Memory safety check blocked launch. Close other applications or explicitly use -AllowLowMemory." }
    throw "Model memory preflight failed (exit $preflightExit)."
}
$preflightResult = ConvertFrom-Json -InputObject $preflightJson
if ($preflightResult.risk -eq "high") {
    Write-Warning "The model file is much larger than currently available RAM. Heavy paging may freeze Windows."
    $confirm = Read-Host "Continue anyway? Type YES to continue"
    if ($confirm -cne "YES") { throw "Launch cancelled by memory safety guard." }
}
if ($Context -gt $preflightResult.recommended_context) {
    Write-Warning "Reducing context from $Context to $($preflightResult.recommended_context) to protect available RAM."
    $Context = [int]$preflightResult.recommended_context
}
Write-Host ("Preflight: {0} GiB model; {1} GiB RAM available; risk={2}" -f $preflightResult.model_size_gib,$preflightResult.available_ram_gib,$preflightResult.risk) -ForegroundColor Cyan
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
$os = Get-CimInstance Win32_OperatingSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$computer = Get-CimInstance Win32_ComputerSystem
$ramGiB = [math]::Round($computer.TotalPhysicalMemory / 1GB, 1)
Write-Host ""
Write-Host "AMD Local Engine - protected launch" -ForegroundColor Cyan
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
$argsList = @(
    "--model",(Resolve-Path $Model).Path,
    "--ctx-size","$Context",
    "--parallel","$Parallel",
    "--batch-size","256",
    "--ubatch-size","128",
    "--fit","on",
    "--fit-ctx","1024",
    "--fit-target","$FitTargetMiB",
    "--host","127.0.0.1",
    "--port","$Port",
    "--slots"
)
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
Write-Host ("Safety: context={0}, batch=256, ubatch=128, fit margin={1} MiB, parallel={2}" -f $Context,$FitTargetMiB,$Parallel)
Write-Host "Use Ctrl+C to stop. Extra arguments are appended."
& $ServerPath @argsList
exit $LASTEXITCODE
