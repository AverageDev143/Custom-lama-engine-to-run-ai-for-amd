[CmdletBinding()]
param(
    [Parameter(Position=0)][string]$Model,
    [string]$ServerPath,
    [int]$Context = 4096,
    [int]$Parallel = 1,
    [int]$Port = 9931,
    [int]$FitTargetMiB = 1024,
    [ValidatePattern('^(auto|[0-9]+)$')][string]$GpuLayers = "auto",
    [ValidateSet("none","auto","draft-mtp","draft-simple","draft-eagle3","draft-dflash","draft-dflash2","draft-dspark","draft-lilicorr","ngram-cache","ngram-simple","ngram-map-k","ngram-map-k4v","ngram-mod")][string]$SpecType = "none",
    [ValidateRange(1,64)][int]$SpecDraftNMax = 3,
    [string]$SpecDraftModel,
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
    while ($models.Count -eq 1 -and $models[0] -is [array]) { $models = @($models[0]) }
    if ($models.Count -eq 0) { throw "No GGUF models found. Use -Model or set LOCAL_AI_MODEL_PATHS." }

    # Keep the menu compact: show names and sizes first; reveal full paths only
    # for the selected item. Search and paging operate on the discovered list.
    $models = @($models | Sort-Object -Property source,name,path)
    $filtered = @($models)
    $pageSize = 12
    $page = 0
    while ($true) {
        $pageCount = [math]::Max(1,[math]::Ceiling($filtered.Count / $pageSize))
        if ($page -ge $pageCount) { $page = $pageCount - 1 }
        $first = $page * $pageSize
        $last = [math]::Min($first + $pageSize - 1,$filtered.Count - 1)
        Write-Host ""
        Write-Host "LOCAL GGUF MODELS" -ForegroundColor Cyan
        $shownStart = 0; $shownEnd = 0
        if ($filtered.Count -gt 0) { $shownStart = $first + 1; $shownEnd = $last + 1 }
        Write-Host ("Showing {0}-{1} of {2} | Page {3}/{4}" -f $shownStart,$shownEnd,$filtered.Count,($page+1),$pageCount) -ForegroundColor DarkGray
        if ($filtered.Count -eq 0) {
            Write-Host "No models match that search." -ForegroundColor Yellow
        } else {
            Write-Host (" {0,-4} {1,-42} {2,9}  {3}" -f "No.","MODEL","SIZE","SOURCE") -ForegroundColor DarkGray
            for ($i=$first; $i -le $last; $i++) {
                $item = $filtered[$i]
                $modelName = [string]$item.name
                if ($modelName.Length -gt 40) { $modelName = $modelName.Substring(0,37) + "..." }
                $size = "{0:N2} GiB" -f [double]$item.size_gib
                $source = [string]$item.source
                if ($source.Length -gt 20) { $source = $source.Substring(0,17) + "..." }
                Write-Host (" {0,-4} {1,-42} {2,9}  {3}" -f ($i+1),$modelName,$size,$source)
            }
        }
        Write-Host ""
        Write-Host "Enter number to select | text to search | / to clear | n/p page | q quit" -ForegroundColor Gray
        $choice = (Read-Host "Model").Trim()
        if ($choice -match '^(q|quit)$') { throw "Model selection cancelled." }
        if ($choice -eq "/") { $filtered = @($models); $page = 0; continue }
        if ($choice -match '^(n|next)$') { if ($page + 1 -lt $pageCount) { $page++ }; continue }
        if ($choice -match '^(p|prev|previous)$') { if ($page -gt 0) { $page-- }; continue }
        $index = 0
        if ([int]::TryParse($choice,[ref]$index)) {
            if ($index -lt 1 -or $index -gt $filtered.Count) {
                Write-Host "Enter a number shown in the list." -ForegroundColor Yellow
                continue
            }
            $selected = $filtered[$index-1]
            Write-Host ""
            Write-Host ("Selected: {0}" -f $selected.name) -ForegroundColor Green
            Write-Host ("Path: {0}" -f $selected.display_path) -ForegroundColor DarkGray
            $Model = $selected.path
            break
        }
        if ([string]::IsNullOrWhiteSpace($choice)) { continue }
        $needle = $choice.TrimStart('/').ToLowerInvariant()
        $filtered = @($models | Where-Object {
            $_.name.ToLowerInvariant().Contains($needle) -or
            $_.source.ToLowerInvariant().Contains($needle) -or
            $_.display_path.ToLowerInvariant().Contains($needle)
        })
        $page = 0
    }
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
    # Prefer this project's own runtime and build outputs. Never borrow a
    # globally installed server that may belong to LM Studio or another app.
    $runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp"
    $candidates = @(
        (Join-Path $runtimeRoot "current\llama-server.exe"),
        (Join-Path $PSScriptRoot "..\build\bin\llama-server.exe"),
        (Join-Path $PSScriptRoot "..\build\bin\Release\llama-server.exe"),
        (Join-Path $PSScriptRoot "..\build\bin\RelWithDebInfo\llama-server.exe"),
        (Join-Path $PSScriptRoot "..\build-x64-windows-vulkan-release\bin\llama-server.exe"),
        (Join-Path $PSScriptRoot "..\build-x64-windows-vulkan-release\bin\Release\llama-server.exe")
    )
    $ServerPath = $candidates | Where-Object { Test-Path $_ -PathType Leaf } | Select-Object -First 1
    if (-not $ServerPath) {
        # Versioned installs live below .runtime\\llama.cpp\\<build-tag>, not
        # necessarily in a fixed "current" directory. Search the private tree first.
        $privateServer = Get-ChildItem -Path $runtimeRoot -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object -Property FullName -Descending | Select-Object -First 1
        if ($privateServer) { $ServerPath = $privateServer.FullName }
    }
    if (-not $ServerPath) {
        $installer = Join-Path $PSScriptRoot "install-llama-cpp.ps1"
        if (-not (Test-Path $installer -PathType Leaf)) { throw "Private llama.cpp installer not found: $installer" }
        # The installer may emit status text as well as its path. Do not trust
        # pipeline output; verify the installed executable directly on disk.
        & $installer -Backend auto
        $privateServer = Get-ChildItem -Path $runtimeRoot -Filter "llama-server.exe" -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object -Property FullName -Descending | Select-Object -First 1
        if ($privateServer) { $ServerPath = $privateServer.FullName }
    }
}
if (-not $ServerPath -or -not (Test-Path $ServerPath -PathType Leaf)) { throw "llama-server.exe is unavailable. Re-run to install the private runtime, or pass -ServerPath explicitly." }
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
if ($deviceExit -ne 0) {
    Write-Warning "llama.cpp device enumeration failed (exit $deviceExit). Continuing safely without automatic GPU offload."
    if ($GpuLayers -eq "auto") { $GpuLayers = "0" }
}
if ($GpuLayers -eq "auto") {
    if ($deviceOutput -match '(?im)^\s*Vulkan[0-9]*:') {
        $GpuLayers = "99"
        Write-Host "Vulkan backend detected; requesting GPU offload with memory fitting enabled." -ForegroundColor Green
    } else {
        $GpuLayers = "0"
        Write-Warning "No Vulkan device reported by this llama-server build. Keeping CPU inference."
    }
}
$argsList = @(
    "--model",(Resolve-Path $Model).Path,
    "--n-gpu-layers",$GpuLayers,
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
if ($SpecType -eq "auto") {
    $selector = Join-Path $PSScriptRoot "auto-spec.ps1"
    if (-not (Test-Path $selector -PathType Leaf)) { throw "Automatic selector not found: $selector" }
    & $selector -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -FitTargetMiB $FitTargetMiB -GpuLayers $GpuLayers
    exit $LASTEXITCODE
}
if ($SpecType -ne "none") {
    $argsList += @("--spec-type",$SpecType,"--spec-draft-n-max","$SpecDraftNMax")
    if ($SpecDraftModel) {
        if (-not (Test-Path $SpecDraftModel -PathType Leaf)) { throw "Speculative draft model not found: $SpecDraftModel" }
        $argsList += @("--spec-draft-model",(Resolve-Path $SpecDraftModel).Path)
    }
    Write-Host ("Speculative decoding: {0} (max draft tokens: {1})" -f $SpecType,$SpecDraftNMax) -ForegroundColor Cyan
} elseif ($SpecDraftModel) {
    throw "-SpecDraftModel requires an explicit -SpecType."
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
