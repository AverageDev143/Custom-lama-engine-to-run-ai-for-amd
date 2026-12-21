[CmdletBinding()]
param(
    [Parameter(Position=0)][string]$Model,
    [string]$ServerPath,
    [ValidateRange(1024,262144)][int]$Context = 40960,
    [int]$Parallel = 1,
    [int]$Port = 9931,
    [string]$ApiKey = "local-engine",
    [switch]$NoTerminalChat,
    [int]$FitTargetMiB = 1024,
    [ValidateRange(1024,65536)][int]$MaxGpuUsageMiB = 7168,
    [ValidatePattern('^(auto|[0-9]+)$')][string]$GpuLayers = "auto",
    [ValidateSet("none","auto","draft-mtp","draft-simple","draft-eagle3","draft-dflash","draft-dflash2","draft-dspark","draft-lilicorr","ngram-cache","ngram-simple","ngram-map-k","ngram-map-k4v","ngram-mod")][string]$SpecType = "none",
    [ValidateRange(1,64)][int]$SpecDraftNMax = 7,
    [ValidateRange(0,2048)][int]$BatchSizeOverride = 0,
    [ValidateRange(0,2048)][int]$UbatchSizeOverride = 0,
    [ValidateSet("f16","bf16","q8_0","q4_0","q4_1","iq4_nl","q5_0","q5_1")][string]$KvCacheType = "f16",
    [string]$SpecDraftModel,
    [switch]$AllowLowMemory,
    [switch]$NoMoeCacheFit,
    [switch]$NoAutoDraft,
    [switch]$NoFlashAttention,
    [switch]$NoLazyLoading,
    [switch]$NoMetrics,
    [switch]$CpuOnly,
    [Parameter(ValueFromRemainingArguments=$true)][string[]]$ExtraArgs
)
$ErrorActionPreference = "Stop"

# PowerShell 5.1 often inherits a legacy console code page. Use UTF-8 for
# terminal input/output so Unicode status text does not appear as mojibake.
try {
    $utf8Console = New-Object System.Text.UTF8Encoding($false)
    [Console]::InputEncoding = $utf8Console
    [Console]::OutputEncoding = $utf8Console
    $OutputEncoding = $utf8Console
} catch {
    Write-Verbose "Could not switch console encoding to UTF-8: $($_.Exception.Message)"
}

# Stop stale servers from this project before discovering or loading a model.
# Deliberately leave LM Studio and unrelated llama.cpp processes untouched.
$stateRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI"
New-Item -ItemType Directory -Force -Path $stateRoot | Out-Null
$pidFile = Join-Path $stateRoot "server.pid"
$ownedRuntimeRoot = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp"))
$ownedBuildRoots = @(
    [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\build")),
    [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\build-x64-windows-vulkan-release"))
)
$staleIds = New-Object 'System.Collections.Generic.HashSet[int]'
if (Test-Path -LiteralPath $pidFile) {
    $oldId = 0
    if ([int]::TryParse((Get-Content -LiteralPath $pidFile -Raw).Trim(),[ref]$oldId) -and $oldId -gt 0) {
        try {
            $oldProcess = Get-CimInstance Win32_Process -Filter "ProcessId = $oldId" -ErrorAction Stop
            if ($oldProcess -and $oldProcess.Name -ieq "llama-server.exe" -and
                $oldProcess.CommandLine -match '(?i)--host\s+127\.0\.0\.1' -and
                $oldProcess.CommandLine -match '(?i)--model\s+') {
                [void]$staleIds.Add($oldId)
            }
        } catch {}
    }
}
try {
    Get-CimInstance Win32_Process -Filter "Name = 'llama-server.exe'" -ErrorAction Stop | ForEach-Object {
        $exe = [string]$_.ExecutablePath
        if ([string]::IsNullOrWhiteSpace($exe)) { return }
        $fullExe = [IO.Path]::GetFullPath($exe)
        $isProjectRuntime = $fullExe.StartsWith($ownedRuntimeRoot,[StringComparison]::OrdinalIgnoreCase)
        $isProjectBuild = $false
        foreach ($root in $ownedBuildRoots) {
            if ($fullExe.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)) { $isProjectBuild = $true; break }
        }
        if ($isProjectRuntime -or $isProjectBuild) { [void]$staleIds.Add([int]$_.ProcessId) }
    }
} catch {
    Write-Warning "Could not enumerate old llama-server processes: $($_.Exception.Message)"
}
foreach ($oldId in $staleIds) {
    try {
        Stop-Process -Id $oldId -Force -ErrorAction Stop
        # Do not start another Vulkan instance while the previous process is
        # still tearing down its device/context handles.
        Wait-Process -Id $oldId -Timeout 15 -ErrorAction SilentlyContinue
        Write-Host "Stopped previous AMD Local AI server (PID $oldId) and waited for exit." -ForegroundColor DarkYellow
    } catch {}
}
if (Test-Path -LiteralPath $pidFile) { Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue }

# Keep the server in a Windows Job Object configured with KILL_ON_JOB_CLOSE.
# Windows closes this PowerShell process's job handle when its terminal tab is
# closed or the launcher exits, which makes the OS terminate the server too.
if (-not ("AmdLocalAi.JobLifetime" -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace AmdLocalAi {
    public static class JobLifetime {
        [StructLayout(LayoutKind.Sequential)]
        private struct IO_COUNTERS {
            public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
            public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
            public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
            public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
            public IO_COUNTERS IoInfo;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed, PeakJobMemoryUsed;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool SetInformationJobObject(IntPtr job, int infoClass,
            ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, uint length);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        public static IntPtr CreateKillOnCloseJob() {
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            info.BasicLimitInformation.LimitFlags = 0x00002000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(job, 9, ref info,
                (uint)Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)))) {
                int error = Marshal.GetLastWin32Error();
                CloseHandle(job);
                throw new System.ComponentModel.Win32Exception(error);
            }
            return job;
        }
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool CloseHandle(IntPtr handle);
        public static void Assign(IntPtr job, IntPtr process) {
            if (!AssignProcessToJobObject(job, process))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        public static void Close(IntPtr job) { if (job != IntPtr.Zero) CloseHandle(job); }
    }
}
'@
}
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

# Per-model tuning profiles. The full normalized path is hashed so two GGUFs
# with the same filename in different repositories never share settings.
$Model = (Resolve-Path -LiteralPath $Model).Path
$profileRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\profiles"
New-Item -ItemType Directory -Force -Path $profileRoot | Out-Null
$profileLeaf = [IO.Path]::GetFileNameWithoutExtension($Model) -replace '[^a-zA-Z0-9._-]','_'
$profileHashBytes = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($Model.ToLowerInvariant()))
$profileHash = ([BitConverter]::ToString($profileHashBytes)).Replace('-','').Substring(0,16).ToLowerInvariant()
$profilePath = Join-Path $profileRoot ("{0}-{1}.json" -f $profileLeaf,$profileHash)
$legacyProfilePath = Join-Path $profileRoot "auto-tune.json"
$loadedProfile = $null
if (Test-Path -LiteralPath $profilePath -PathType Leaf) {
    try { $loadedProfile = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json } catch { Write-Warning "Ignoring unreadable model profile: $($_.Exception.Message)" }
}
if (-not $loadedProfile -and (Test-Path -LiteralPath $legacyProfilePath -PathType Leaf)) {
    try {
        $legacy = Get-Content -LiteralPath $legacyProfilePath -Raw | ConvertFrom-Json
        if ($legacy.model -and ([IO.Path]::GetFullPath([string]$legacy.model) -ieq $Model) -and
            [int64]$legacy.model_bytes -eq [int64](Get-Item -LiteralPath $Model).Length) {
            $loadedProfile = $legacy
            Write-Host "Migrating matching legacy tuning profile to this model's dedicated profile." -ForegroundColor Cyan
        }
    } catch { Write-Warning "Could not read legacy tuning profile: $($_.Exception.Message)" }
}
if ($loadedProfile) {
    if (-not $loadedProfile.model -or [IO.Path]::GetFullPath([string]$loadedProfile.model) -ine $Model -or
        ($loadedProfile.model_bytes -and [int64]$loadedProfile.model_bytes -ne [int64](Get-Item -LiteralPath $Model).Length)) {
        Write-Warning "Saved profile does not match this exact model file; ignoring it."
        $loadedProfile = $null
    } else {
        Write-Host ("Loaded model profile: {0}" -f $profilePath) -ForegroundColor Cyan
        if (-not $PSBoundParameters.ContainsKey("Context") -and $loadedProfile.context) { $Context = [int]$loadedProfile.context }
        if (-not $PSBoundParameters.ContainsKey("GpuLayers") -and $null -ne $loadedProfile.gpu_layers) { $GpuLayers = [string]$loadedProfile.gpu_layers }
        if ($BatchSizeOverride -eq 0 -and $UbatchSizeOverride -eq 0 -and $loadedProfile.batch -and $loadedProfile.ubatch) {
            $BatchSizeOverride = [int]$loadedProfile.batch
            $UbatchSizeOverride = [int]$loadedProfile.ubatch
        }
        if (-not $PSBoundParameters.ContainsKey("KvCacheType") -and $loadedProfile.kv_cache) { $KvCacheType = [string]$loadedProfile.kv_cache }
        if (-not $PSBoundParameters.ContainsKey("NoFlashAttention") -and $loadedProfile.flash_attention -eq $false) { $NoFlashAttention = $true }
        if (-not $PSBoundParameters.ContainsKey("SpecType") -and ($loadedProfile.spec_type -or $loadedProfile.type)) {
            $SpecType = [string]$(if ($loadedProfile.spec_type) { $loadedProfile.spec_type } else { $loadedProfile.type })
            if ($loadedProfile.draft_model) { $SpecDraftModel = [string]$loadedProfile.draft_model }
            if ($loadedProfile.n_max) { $SpecDraftNMax = [int]$loadedProfile.n_max }
        }
        if ($loadedProfile.gpu_fault_seen) {
            Write-Warning "This profile recorded a previous Vulkan device fault during a higher setting trial. The saved passing settings are being applied, but monitor stability."
        }
        Write-Host ("Profile settings: context={0:N0}, GPU layers={1}, batch={2}, ubatch={3}, KV={4}, speculation={5}" -f $Context,$GpuLayers,$(if($BatchSizeOverride){$BatchSizeOverride}else{'default'}),$(if($UbatchSizeOverride){$UbatchSizeOverride}else{'default'}),$KvCacheType,$(if($SpecType -eq 'none'){'off'}else{$SpecType})) -ForegroundColor Green
    }
}
# Model support is decided by the GGUF/runtime, not by filename alone.
# Inkling-2-Mini has both legacy and mainline looped GGUF layouts; current
# upstream supports the mainline inkling2_loop layout. Do not reject all files
# named Inkling: let the pinned runtime validate the actual architecture.
$modelFileName = [IO.Path]::GetFileName($Model)
$isInklingTarget = $modelFileName -match '(?i)inkling-?2?-?mini|inkling2'
$isGptOssTarget = $modelFileName -match '(?i)gpt-oss'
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
# When Vulkan is available, keep the requested context and let llama.cpp's
# memory fitter allocate GPU layers against the device budget. The RAM-based
# context cap is applied later only if the launcher must use CPU inference.
Write-Host ("Preflight: {0} GiB model; {1} GiB RAM available; risk={2}" -f $preflightResult.model_size_gib,$preflightResult.available_ram_gib,$preflightResult.risk) -ForegroundColor Cyan
if (-not $ServerPath) {
    # The project now has one runtime only: the pinned official upstream
    # llama.cpp v1.2.0 Vulkan build. Never select stale local builds or forks.
    $runtimeRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp\upstream\v1.2.0\vulkan"
    $ServerPath = Join-Path $runtimeRoot "llama-server.exe"
    if (-not (Test-Path -LiteralPath $ServerPath -PathType Leaf)) {
        $installer = Join-Path $PSScriptRoot "install-llama-cpp.ps1"
        if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) {
            throw "Official llama.cpp v1.2.0 Vulkan installer not found: $installer"
        }
        $installerOutput = @(& $installer)
        if ($LASTEXITCODE -ne 0) {
            throw "The isolated official llama.cpp installer failed (exit $LASTEXITCODE)."
        }
        # The installer writes the verified executable path to the success
        # pipeline. Capture it explicitly; otherwise ServerPath remains unset.
        $installedServerPath = [string]($installerOutput | Where-Object {
            $_ -is [string] -and $_.Trim().EndsWith("llama-server.exe",[StringComparison]::OrdinalIgnoreCase)
        } | Select-Object -Last 1)
        if ([string]::IsNullOrWhiteSpace($installedServerPath) -or
            -not (Test-Path -LiteralPath $installedServerPath -PathType Leaf)) {
            throw "The installer completed without returning a valid isolated llama-server.exe path."
        }
        $ServerPath = [IO.Path]::GetFullPath($installedServerPath)
    }
}
$expectedRuntimeRoot = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA "AMDLocalAI\\llama.cpp\\upstream\\v1.2.0\\vulkan"))
$actualServerPath = [IO.Path]::GetFullPath($ServerPath)
if (-not $actualServerPath.StartsWith($expectedRuntimeRoot + [IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)) {
    throw "Runtime isolation check failed. The official v1.2.0 launcher may only use its private runtime under $expectedRuntimeRoot. Remove -ServerPath overrides."
}
if (-not (Test-Path -LiteralPath $actualServerPath -PathType Leaf)) {
    throw "The isolated official llama.cpp v1.2.0 server is unavailable: $actualServerPath"
}
$ServerPath = $actualServerPath
$os = Get-CimInstance Win32_OperatingSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$computer = Get-CimInstance Win32_ComputerSystem
$ramGiB = [math]::Round($computer.TotalPhysicalMemory / 1GB, 1)
Write-Host ""
Write-Host "AMD Local Engine - protected launch (official llama.cpp v1.2.0 Vulkan)" -ForegroundColor Cyan
Write-Host ("CPU: {0}" -f $cpu.Name)
Write-Host ("RAM: {0} GiB total; {1} GiB currently free" -f $ramGiB, [math]::Round($os.FreePhysicalMemory / 1MB, 1))
Write-Host "GPU inventory:"
Get-CimInstance Win32_VideoController | ForEach-Object {
    # Win32_VideoController.AdapterRAM is a 32-bit field on many Windows
    # versions and can truncate/overflow for modern GPUs. Never present it
    # as dedicated VRAM capacity.
    $memoryDescription = "VRAM capacity unknown (Windows WMI value is unreliable)"
    if ($_.Name -match '(?i)Radeon\s*\(TM\)\s*PRO\s*WX\s*8200|Radeon PRO WX 8200') {
        $memoryDescription = "8 GB dedicated HBM2 (AMD published specification)"
    } elseif ($_.Name -match '(?i)AMD Radeon Graphics|Radeon\(TM\) Graphics') {
        $memoryDescription = "integrated GPU; dynamically shared system memory"
    }
    Write-Host (" - {0} ({1})" -f $_.Name,$memoryDescription)
}
$stateRoot = Join-Path $env:LOCALAPPDATA "AMDLocalAI"
New-Item -ItemType Directory -Force -Path $stateRoot | Out-Null
$deviceLog = Join-Path $stateRoot "device-enumeration.log"
Write-Host ""
Write-Host "llama.cpp devices:"
# Windows PowerShell 5.1 can turn native stderr lines into NativeCommandError
# records. With ErrorActionPreference=Stop this aborts even when the executable
# successfully prints its version. Temporarily use Continue while capturing
# both streams, then restore the launcher's strict error handling.
$previousErrorActionPreference = $ErrorActionPreference
try {
    $ErrorActionPreference = "Continue"
    $versionOutput = (& $ServerPath --version 2>&1 | ForEach-Object { "$_" }) -join [Environment]::NewLine
    $versionExit = $LASTEXITCODE
    $deviceOutput = @(& $ServerPath --list-devices 2>&1 | ForEach-Object { "$_" })
    $deviceExit = $LASTEXITCODE
    $deviceText = $deviceOutput -join [Environment]::NewLine
}
finally {
    $ErrorActionPreference = $previousErrorActionPreference
}
@(
    "Server executable: $ServerPath"
    "Version command exit: $versionExit"
    "Version output:"
    $versionOutput
    "Device enumeration exit: $deviceExit"
    "Device enumeration output:"
    $deviceText
) | Set-Content -LiteralPath $deviceLog -Encoding UTF8
Write-Host $deviceText
Write-Host "Device diagnostic log: $deviceLog" -ForegroundColor DarkGray
if ($deviceExit -ne 0) {
    Write-Warning "llama.cpp device enumeration failed (exit $deviceExit). Continuing safely without automatic GPU offload."
    if ($GpuLayers -eq "auto") { $GpuLayers = "0" }
}
if ($GpuLayers -eq "auto") {
    if ($deviceText -match '(?im)^\s*Vulkan[0-9]*:') {
        $GpuLayers = "auto"
        Write-Host "Vulkan backend detected; leaving GPU layer placement automatic for memory fitting." -ForegroundColor Green
    } else {
        $GpuLayers = "0"
        Write-Warning "No Vulkan device reported by this llama-server build. Keeping CPU inference."
    }
}
if ($GpuLayers -ne "0") {
    # Vulkan heap sizes may include driver-managed shared memory. Keep a strict
    # allocation ceiling by reserving the difference between reported heap size
    # and the configured budget from llama.cpp's memory fitter.
    $vulkanHeapMatch = [regex]::Match($deviceText,'(?im)^\s*Vulkan[0-9]*:.*?\((\d+)\s+MiB,\s*(\d+)\s+MiB free\)')
    if (-not $vulkanHeapMatch.Success) {
        Write-Warning "Vulkan memory telemetry unavailable; disabling GPU offload because the GPU cap cannot be enforced."
        $GpuLayers = "0"
    } else {
        $reportedTotalMiB = [int]$vulkanHeapMatch.Groups[1].Value
        $reportedFreeMiB = [int]$vulkanHeapMatch.Groups[2].Value
        $requiredReserveMiB = [math]::Max(1024,($reportedTotalMiB - $MaxGpuUsageMiB))
        $FitTargetMiB = [math]::Max($FitTargetMiB,$requiredReserveMiB)
        $estimatedUsedMiB = [math]::Max(0,($reportedTotalMiB - $reportedFreeMiB))
        $estimatedAdditionalMiB = [math]::Max(0,($reportedFreeMiB - $FitTargetMiB))
        Write-Host ("Vulkan memory: {0:N0} MiB total; {1:N0} MiB free; {2:N0} MiB estimated in use." -f $reportedTotalMiB,$reportedFreeMiB,$estimatedUsedMiB) -ForegroundColor DarkGray
        Write-Host ("GPU budget: {0:N0} MiB maximum; fit reserve: {1:N0} MiB." -f $MaxGpuUsageMiB,$FitTargetMiB) -ForegroundColor Green
        if ($estimatedAdditionalMiB -le 0) {
            Write-Warning "No safe GPU allocation headroom remains under the configured budget; switching to CPU."
            $GpuLayers = "0"
        }
    }
}
if ($CpuOnly) {
    $GpuLayers = "0"
    Write-Host "CPU-only mode explicitly requested; Vulkan GPU offload is disabled." -ForegroundColor Yellow
}
if ($GpuLayers -eq "0" -and $Context -gt $preflightResult.recommended_context) {
    Write-Warning "CPU mode: reducing context from $Context to $($preflightResult.recommended_context) to protect system RAM."
    $Context = [int]$preflightResult.recommended_context
}
# Inkling-2-Mini's oversized looped-graph compute-buffer issue was fixed
# upstream by scheduler change #33256 (first release b13145). This project
# pins newer runtimes, so the old ubatch=28 workaround is no longer needed and
# severely throttles prompt prefill. Use a full-size micro-batch instead.
$batchSize = 512
$ubatchSize = 256
if ([IO.Path]::GetFileName($Model) -match '(?i)inkling-2-mini|inkling2') {
    # Revert to the last known lower-load profile after Vulkan device-loss
    # failures with 256/128. Prioritize stable inference before tuning prefill.
    $batchSize = 128
    $ubatchSize = 64
    Write-Host "Inkling-2-Mini profile: batch=128, ubatch=64 (stability profile)." -ForegroundColor Yellow
}
if ($BatchSizeOverride -gt 0 -or $UbatchSizeOverride -gt 0) {
    if ($BatchSizeOverride -lt 64 -or $UbatchSizeOverride -lt 32 -or $UbatchSizeOverride -gt $BatchSizeOverride) { throw "Invalid benchmark batch profile." }
    $batchSize = $BatchSizeOverride
    $ubatchSize = $UbatchSizeOverride
    Write-Host ("Using benchmark-selected batch={0}, ubatch={1}." -f $batchSize,$ubatchSize) -ForegroundColor Cyan
}
$argsList = @(
    "--model",(Resolve-Path $Model).Path,
    "--parallel","$Parallel",
    "--batch-size","$batchSize",
    "--ubatch-size","$ubatchSize",
    "--fit","on",
    "--fit-target","$FitTargetMiB",
    "--host","127.0.0.1",
    "--port","$Port",
    "--slots"
)
# These Inkling GGUFs declare 4096-byte alignment, while their tensor
# payload offsets are 32-byte aligned. Override the metadata to match the
# actual layout or llama.cpp rejects fc.weight before model initialization.
if ([IO.Path]::GetFileName($Model) -match '(?i)inkling-2-mini|inkling2') {
    $argsList += @("--override-kv","general.alignment=int:32")
    Write-Host "Inkling GGUF alignment: using verified 32-byte tensor alignment override." -ForegroundColor Cyan
}
if ($GpuLayers -eq "0") {
    # CPU mode uses the explicit, RAM-preflight-limited context.
    $argsList += @("--n-gpu-layers","0","--ctx-size","$Context","--fit-ctx","$Context")
} else {
    # Auto mode lets llama.cpp choose placement. A numeric layer count is an
    # intentional diagnostic override: it pins only the number of GPU layers
    # while retaining the requested minimum context through --fit-ctx.
    if ($GpuLayers -ne "auto") {
        $argsList += @("--n-gpu-layers",$GpuLayers)
        Write-Host ("Vulkan diagnostic: explicitly offloading {0} model layer(s)." -f $GpuLayers) -ForegroundColor Yellow
    }
    # Set an explicit context ceiling as well as the fit minimum. Without
    # --ctx-size, some Unsloth builds retain the model's very large metadata
    # context and attempt an oversized KV allocation before fitting.
    $argsList += @("--ctx-size","$Context","--fit-ctx","$Context")
    Write-Host ("Vulkan context diagnostic: explicit ctx-size and fit minimum = {0:N0} tokens." -f $Context) -ForegroundColor Yellow
}
if (-not $NoMetrics) { $argsList += "--metrics" }

# llama.cpp command-line options vary between upstream and Unsloth release
# builds. Probe this exact executable instead of assuming optional fork flags
# exist; one unknown option makes the entire server exit before startup.
$previousErrorActionPreference = $ErrorActionPreference
try {
    $ErrorActionPreference = "Continue"
    $helpOutput = (& $ServerPath --help 2>&1 | ForEach-Object { "$_" }) -join [Environment]::NewLine
}
finally {
    $ErrorActionPreference = $previousErrorActionPreference
}
$supportsMoeCacheFit = $helpOutput -match '(?m)--moe-cache-fit'
$supportsCpuMoe = $helpOutput -match '(?m)--cpu-moe'
$supportsNCpuMoe = $helpOutput -match '(?m)--n-cpu-moe'
# GPT-OSS MXFP4 can exceed the practical VRAM budget when all expert tensors
# are assigned to Vulkan. Keep MoE experts in host memory while still allowing
# dense/shared layers and attention to use the WX 8200. This is conditional on
# the exact pinned server advertising the option.
if ($isGptOssTarget) {
    if ($supportsCpuMoe) {
        $argsList += "--cpu-moe"
        Write-Host "GPT-OSS profile: MoE expert weights stay in system memory; Vulkan handles eligible non-expert layers." -ForegroundColor Cyan
    } else {
        Write-Warning "This llama.cpp build does not expose --cpu-moe; GPT-OSS may exceed the configured Vulkan memory budget."
    }
}
$supportsMoeCacheCpuShare = $helpOutput -match '(?m)--moe-cache-cpu-share'
$supportsLazyMode = $helpOutput -match '(?m)--lazy-mode'
$supportsCacheTypeK = $helpOutput -match '(?m)--cache-type-k'
$supportsCacheTypeV = $helpOutput -match '(?m)--cache-type-v'
$supportsDraftCacheTypeK = $helpOutput -match '(?m)--spec-draft-type-k'
$supportsDraftCacheTypeV = $helpOutput -match '(?m)--spec-draft-type-v'
$supportsDraftGpuLayers = $helpOutput -match '(?m)--n-gpu-layers-draft|--gpu-layers-draft|-ngld'
$supportsFlashAttention = $helpOutput -match '(?m)--flash-attn'
$supportsJinja = $helpOutput -match '(?m)--jinja'

# Keep Flash Attention independent of KV-cache precision. It can be disabled
# for a controlled Vulkan compatibility test without changing the 40K context.
if ($supportsFlashAttention) {
    if ($NoFlashAttention) {
        $argsList += @("--flash-attn","off")
        Write-Host "Flash Attention: disabled (diagnostic mode)." -ForegroundColor Yellow
    } else {
        $argsList += @("--flash-attn","on")
        Write-Host "Flash Attention: enabled." -ForegroundColor Green
    }
} else {
    Write-Warning "This llama.cpp build does not advertise Flash Attention."
}
if ($supportsCacheTypeK -and $supportsCacheTypeV) {
    $argsList += @("--cache-type-k",$KvCacheType,"--cache-type-v",$KvCacheType)
    Write-Host ("KV cache precision: K={0}, V={0}." -f $KvCacheType) -ForegroundColor Green
} else {
    Write-Warning "This llama.cpp build does not advertise both KV cache type flags; keeping its default cache precision."
}

# Official upstream Inkling uses DSpark, not the Unsloth DFlash2 sidecar.
# Ignore legacy *_Old.gguf and DFlash2 files; only select a current matching
# DSpark artifact whose name indicates the supported upstream format.
if ($isInklingTarget -and $SpecType -eq "none" -and -not $NoAutoDraft -and -not $CpuOnly) {
    $draftRoots = @(
        (Join-Path $env:USERPROFILE ".lmstudio\models"),
        (Join-Path $env:USERPROFILE ".cache\lm-studio\models"),
        (Join-Path $env:LOCALAPPDATA "AMDLocalAI\drafters"),
        $env:HF_HUB_CACHE,
        $(if ($env:HF_HOME) { Join-Path $env:HF_HOME "hub" } else { Join-Path $env:USERPROFILE ".cache\huggingface\hub" })
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique
    $dsparkMatches = @()
    foreach ($draftRoot in $draftRoots) {
        try {
            $dsparkMatches += @(Get-ChildItem -LiteralPath $draftRoot -Filter "*.gguf" -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.Name -match '(?i)^dspark-Inkling-2-Mini-(Q8_0|BF16)\.gguf$'
                })
        } catch {}
    }
    $dspark = $dsparkMatches | Where-Object { $_.Name -match '(?i)Q8_0' } | Select-Object -First 1
    if (-not $dspark) { $dspark = $dsparkMatches | Where-Object { $_.Name -match '(?i)BF16' } | Select-Object -First 1 }
    if ($dspark -and $helpOutput -match '(?m)--spec-type') {
        $SpecType = "draft-dspark"
        $SpecDraftModel = $dspark.FullName
        $SpecDraftNMax = 7
        Write-Host ("Auto-enabled official Inkling DSpark draft: {0}" -f $SpecDraftModel) -ForegroundColor Cyan
    } else {
        Write-Host "No current upstream Inkling DSpark sidecar found; using normal decoding. Legacy DSpark *_Old and DFlash2 files are skipped." -ForegroundColor Yellow
    }
}
if (-not $NoMoeCacheFit) {
    if ($supportsMoeCacheFit) {
        $argsList += "--moe-cache-fit"
    } else {
        Write-Host "MoE cache auto-fit is not supported by this llama.cpp build; skipping that optional optimization." -ForegroundColor DarkGray
    }
}
if (-not $NoLazyLoading) {
    if ($supportsLazyMode) {
        $argsList += @("--lazy-mode","auto")
    } else {
        Write-Host "Lazy loading is not supported by this llama.cpp build; using its default model loading behavior." -ForegroundColor DarkGray
    }
}
if ($env:LLAMA_MOE_CACHE_CPU_SHARE) {
    $share = 0.0
    if (-not [double]::TryParse($env:LLAMA_MOE_CACHE_CPU_SHARE,[ref]$share) -or $share -lt 0 -or $share -gt 1) { throw "LLAMA_MOE_CACHE_CPU_SHARE must be between 0 and 1." }
    if ($supportsMoeCacheCpuShare) {
        $argsList += @("--moe-cache-cpu-share","$share")
    } else {
        Write-Warning "LLAMA_MOE_CACHE_CPU_SHARE was set, but this llama.cpp build does not support --moe-cache-cpu-share; ignoring it."
    }
}
if ($SpecType -eq "auto") {
    $selector = Join-Path $PSScriptRoot "auto-spec.ps1"
    if (-not (Test-Path $selector -PathType Leaf)) { throw "Automatic selector not found: $selector" }
    & $selector -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -FitTargetMiB $FitTargetMiB -GpuLayers $GpuLayers
    exit $LASTEXITCODE
}
if ($SpecType -ne "none") {
    $argsList += @("--spec-type",$SpecType,"--spec-draft-n-max","$SpecDraftNMax")
    if (($SpecType -eq "draft-dspark" -or $SpecType -eq "draft-dflash2" -or $SpecType -eq "draft-dflash") -and $supportsDraftGpuLayers) {
        # The Unsloth Inkling run guide explicitly uses -ngld 99. Its draft
        # borrows the target embeddings/output head and must follow the target
        # device placement; do not use --spec-draft-device to pin it elsewhere.
        $argsList += @("--n-gpu-layers-draft","99")
        Write-Host "Speculative draft GPU placement: all draft layers eligible for Vulkan offload (-ngld 99)." -ForegroundColor Cyan
    }
    if ($SpecType -eq "draft-dspark" -and $helpOutput -match '(?m)--spec-draft-sampling') {
        $argsList += @("--spec-draft-sampling","probabilistic")
        Write-Host "Inkling DSpark draft sampling: probabilistic." -ForegroundColor Cyan
    }
    if ($SpecDraftModel) {
        if (-not (Test-Path $SpecDraftModel -PathType Leaf)) { throw "Speculative draft model not found: $SpecDraftModel" }
        $argsList += @("--spec-draft-model",(Resolve-Path $SpecDraftModel).Path)
        if ($supportsDraftCacheTypeK -and $supportsDraftCacheTypeV) {
            $argsList += @("--spec-draft-type-k",$KvCacheType,"--spec-draft-type-v",$KvCacheType)
        }
    }
    if ($SpecType -eq "draft-dflash2" -or $SpecType -eq "draft-dflash" -or $SpecType -eq "draft-dspark") {
        if ($supportsFlashAttention -and -not ($argsList -contains "--flash-attn")) { $argsList += @("--flash-attn","on") }
        if ($supportsJinja) { $argsList += "--jinja" }
    }
    Write-Host ("Speculative decoding: {0} (max draft tokens: {1})" -f $SpecType,$SpecDraftNMax) -ForegroundColor Cyan
} elseif ($SpecDraftModel) {
    throw "-SpecDraftModel requires an explicit -SpecType."
}
if ($ExtraArgs) { $argsList += $ExtraArgs }
Write-Host ""
# Bind only to loopback. The API key protects local clients from accidental
# requests by other local processes; it is not intended as remote-network auth.
if ([string]::IsNullOrWhiteSpace($ApiKey)) { throw "ApiKey cannot be empty." }
$argsList += @("--api-key",$ApiKey)
$stdoutLog = Join-Path $stateRoot "server.stdout.log"
$stderrLog = Join-Path $stateRoot "server.stderr.log"
$pidFile = Join-Path $stateRoot "server.pid"
$baseUrl = "http://127.0.0.1:$Port"
$healthUrl = "$baseUrl/health"

$portOccupied = $false
try {
    Invoke-RestMethod -Uri $healthUrl -TimeoutSec 2 -ErrorAction Stop | Out-Null
    $portOccupied = $true
} catch {}
if ($portOccupied) {
    throw "Port $Port is still serving an API after old AMD Local AI processes were cleaned up. Another application owns it; choose another -Port. No external process was stopped."
} else {
    $quotedArgs = @($argsList | ForEach-Object { '"' + ([string]$_).Replace('"','\"') + '"' })
    Write-Host "Starting local API at $baseUrl" -ForegroundColor Green
    if (-not $NoMetrics) { Write-Host "Metrics: $baseUrl/metrics" }
    Write-Host "OpenAI API: $baseUrl/v1/chat/completions"
    Write-Host "Models:     $baseUrl/v1/models"
    Write-Host ("Safety: context={0}, batch={1}, ubatch={2}, GPU cap={3} MiB, fit reserve={4} MiB, parallel={5}" -f $(if ($GpuLayers -eq "0") { "$Context" } else { "auto-fit" }),$batchSize,$ubatchSize,$MaxGpuUsageMiB,$FitTargetMiB,$Parallel)
    $quotedArgs = @($argsList | ForEach-Object { '"' + ([string]$_).Replace('"','\"') + '"' })
    if ($GpuLayers -eq "0") {
        Write-Host ("Starting CPU server with context {0:N0}." -f $Context) -ForegroundColor Cyan
    } else {
        Write-Host "Starting Vulkan server with automatic fitting; minimum context target: $Context tokens." -ForegroundColor Cyan
    }
    $serverProcess = Start-Process -FilePath $ServerPath -ArgumentList ($quotedArgs -join " ") -WorkingDirectory (Split-Path $ServerPath -Parent) -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog
    # Fail closed: do not leave a detached server running if Windows cannot
    # attach it to the terminal-lifetime job.
    $terminalJob = [AmdLocalAi.JobLifetime]::CreateKillOnCloseJob()
    try {
        [AmdLocalAi.JobLifetime]::Assign($terminalJob, $serverProcess.Handle)
    } catch {
        Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
        [AmdLocalAi.JobLifetime]::Close($terminalJob)
        throw "Could not attach llama-server to terminal lifetime protection; server was stopped. $($_.Exception.Message)"
    }
    Set-Content -LiteralPath $pidFile -Value $serverProcess.Id -Encoding ASCII
    $ready = $false
    for ($attempt=0; $attempt -lt 90; $attempt++) {
        Start-Sleep -Seconds 1
        if ($serverProcess.HasExited) { break }
        try {
            Invoke-RestMethod -Uri $healthUrl -TimeoutSec 2 -ErrorAction Stop | Out-Null
            $ready = $true
            break
        } catch {}
    }
    if (-not $ready) {
        if (-not $serverProcess.HasExited) { Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue }
        Write-Host "llama-server did not become healthy. Recent server output:" -ForegroundColor Red
        if (Test-Path $stderrLog) { Get-Content $stderrLog -Tail 60 }
        if (Test-Path $stdoutLog) { Get-Content $stdoutLog -Tail 30 }
        throw "Local API startup failed. Logs: $stderrLog"
    }
    if ($GpuLayers -eq "0") {
        Write-Host ("Server is healthy. PID: {0}; context: {1:N0}" -f $serverProcess.Id,$Context) -ForegroundColor Green
    } else {
        Write-Host ("Server is healthy. PID: {0}; context selected by Vulkan memory fitting." -f $serverProcess.Id) -ForegroundColor Green
    }
}
if ($NoTerminalChat) {
    Write-Host "API is running while this terminal remains open. Closing this terminal or pressing Ctrl+C stops the server."
    while (-not $serverProcess.HasExited) { Start-Sleep -Seconds 1 }
    Write-Warning "llama-server exited."
    $global:LASTEXITCODE = 0
    return
}

# Resolve the actual model ID and the context llama.cpp selected after --fit.
$modelFileName = [IO.Path]::GetFileNameWithoutExtension((Resolve-Path $Model).Path)
$modelId = $modelFileName
try {
    $modelList = Invoke-RestMethod -Uri "$baseUrl/v1/models" -Headers @{ Authorization = "Bearer $ApiKey" } -TimeoutSec 10
    if ($modelList.data -and $modelList.data.Count -gt 0 -and
        -not [string]::IsNullOrWhiteSpace([string]$modelList.data[0].id)) {
        $modelId = [string]$modelList.data[0].id
    }
} catch {
    Write-Warning "Could not query /v1/models; using the selected GGUF filename as the model ID. $($_.Exception.Message)"
}
# Ask llama-server for the live slot configuration first. This reports the
# context actually allocated after Vulkan memory fitting, rather than relying
# on a startup log line whose wording/order can vary between builds.
$actualContext = $null
for ($contextAttempt = 0; $contextAttempt -lt 15 -and -not $actualContext; $contextAttempt++) {
    try {
        $slotInfo = Invoke-RestMethod -Uri "$baseUrl/slots" -Headers @{ Authorization = "Bearer $ApiKey" } -TimeoutSec 3 -ErrorAction Stop
        $slotItems = @($slotInfo)
        foreach ($slot in $slotItems) {
            $slotContext = 0
            if ($null -ne $slot.n_ctx -and [int]::TryParse([string]$slot.n_ctx,[ref]$slotContext) -and $slotContext -gt 0) {
                $actualContext = $slotContext
                break
            }
        }
    } catch {
        # Keep trying briefly while the server finishes initializing its slots.
    }
    if (-not $actualContext) { Start-Sleep -Milliseconds 400 }
}
# Fallback for builds that do not expose n_ctx through GET /slots.
if (-not $actualContext) {
    foreach ($logPath in @($stdoutLog,$stderrLog)) {
        if (Test-Path -LiteralPath $logPath) {
            # PowerShell 5.1 can return $null when a redirected log is empty
            # or not yet readable. Regex.Match rejects a null input string.
            $logText = ""
            try {
                $rawLogText = Get-Content -LiteralPath $logPath -Raw -ErrorAction Stop
                if ($null -ne $rawLogText) { $logText = [string]$rawLogText }
            } catch {
                $logText = ""
            }
            $contextMatch = [regex]::Match([string]$logText,'(?im)\bn_ctx\s*=\s*(\d+)')
            if ($contextMatch.Success) {
                $actualContext = [int]$contextMatch.Groups[1].Value
                break
            }
        }
    }
}
if ($actualContext -and $actualContext -lt $Context) {
    Write-Host ("Fitted context {0:N0} is below the required minimum {1:N0}; stopping instead of launching an undersized engine." -f $actualContext,$Context) -ForegroundColor Red
    if ($serverProcess -and -not $serverProcess.HasExited) { Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    if (Test-Path $stderrLog) { Get-Content $stderrLog -Tail 50 }
    throw "Context fit failed: this model/runtime/GPU combination could not provide at least $Context tokens."
}
if (-not $actualContext -and $GpuLayers -ne "0") {
    if ($serverProcess -and -not $serverProcess.HasExited) { Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue }
    if ($serverProcess) { Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    throw "Could not verify the Vulkan context size. Refusing to start chat without confirming the required minimum of $Context tokens."
}
if ($actualContext) { $contextDisplay = "{0:N0}" -f $actualContext }
elseif ($GpuLayers -eq "0") { $contextDisplay = "{0:N0} (requested)" -f $Context }
else { $contextDisplay = "unverified" }

# /health only proves that HTTP is listening. Send a one-token completion so
# Vulkan device-loss during model initialization is caught before chat is offered.
$smokeBody = @{
    model = $modelId
    messages = @(@{ role="user"; content="hi" })
    max_tokens = 1
    temperature = 0
    stream = $false
} | ConvertTo-Json -Depth 10
try {
    $null = Invoke-RestMethod -Uri "$baseUrl/v1/chat/completions" -Method Post -Headers @{ Authorization="Bearer $ApiKey" } -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($smokeBody)) -TimeoutSec 120 -ErrorAction Stop
} catch {
    if ($serverProcess -and -not $serverProcess.HasExited) { Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    Write-Host "Inference smoke test failed; server stopped. Recent diagnostics:" -ForegroundColor Red
    if (Test-Path $stderrLog) { Get-Content $stderrLog -Tail 70 }
    if (Test-Path $stdoutLog) { Get-Content $stdoutLog -Tail 30 }
    throw "GPU/server started its HTTP endpoint but failed an actual inference request. $($_.Exception.Message)"
}
# Save the exact configuration that this launcher successfully started and
# smoke-tested. Preserve speculative benchmark results already in the profile.
$profileToSave = [ordered]@{}
if ($loadedProfile) { foreach ($property in $loadedProfile.PSObject.Properties) { $profileToSave[$property.Name] = $property.Value } }
$profileToSave.version = 1
$profileToSave.model = $Model
$profileToSave.model_bytes = [int64](Get-Item -LiteralPath $Model).Length
$profileToSave.context = if ($actualContext) { [int]$actualContext } else { [int]$Context }
$profileToSave.gpu_layers = if ($GpuLayers -match '^[0-9]+$') { [int]$GpuLayers } else { $GpuLayers }
$profileToSave.batch = [int]$batchSize
$profileToSave.ubatch = [int]$ubatchSize
$profileToSave.flash_attention = [bool](-not $NoFlashAttention -and $supportsFlashAttention)
$profileToSave.kv_cache = $KvCacheType
$profileToSave.spec_type = $SpecType
$profileToSave.draft_model = $SpecDraftModel
$profileToSave.n_max = $SpecDraftNMax
$profileToSave.runtime_version = $versionOutput
$profileToSave.last_launched = (Get-Date).ToString('o')
$profileToSave.last_launch_smoke_test = 'passed'
$profileToSave.profile_path = $profilePath
[pscustomobject]$profileToSave | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $profilePath -Encoding UTF8
Write-Host ("Model profile saved: {0}" -f $profilePath) -ForegroundColor Green
$messages = New-Object 'System.Collections.Generic.List[object]'
$messages.Add(@{ role="system"; content="You are a helpful assistant." })
Write-Host ""
Write-Host ("  +" + ("-" * 58) + "+") -ForegroundColor DarkCyan
Write-Host ("  |  AMD LOCAL  -  INFERENCE SESSION".PadRight(62) + "|") -ForegroundColor Cyan
Write-Host ("  |" + (" " * 58) + "|") -ForegroundColor DarkCyan
Write-Host ("  |  {0}  |  Context: {1}  |  API: {2}" -f $(if ($GpuLayers -eq "0") { "CPU" } else { "VULKAN" }),$contextDisplay,$Port).PadRight(62) + "|" -ForegroundColor Gray
Write-Host ("  +" + ("-" * 58) + "+") -ForegroundColor DarkCyan
Write-Host ("  MODEL  ") -NoNewline -ForegroundColor DarkGray
Write-Host $modelFileName -ForegroundColor White
Write-Host ("  API ID ") -NoNewline -ForegroundColor DarkGray
Write-Host $modelId -ForegroundColor DarkGray
Write-Host "  /clear  /status  /benchmark  /recover  /exit" -ForegroundColor DarkGray
while ($true) {
    Write-Host ""
    Write-Host "YOU" -ForegroundColor Cyan
    $prompt = Read-Host "  >"
    if ([string]::IsNullOrWhiteSpace($prompt)) { continue }
    $command = $prompt.Trim().ToLowerInvariant()
    if ($command -eq "/exit" -or $command -eq "/quit") {
        Write-Host "Chat closed. Stopping the API server." -ForegroundColor DarkGray
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        }
        $global:LASTEXITCODE = 0
        return
    } elseif ($command -eq "/clear") {
        $messages.Clear()
        $messages.Add(@{ role="system"; content="You are a helpful assistant." })
        Write-Host "Conversation cleared." -ForegroundColor DarkGray
        continue
    } elseif ($command -eq "/status") {
        try { Invoke-RestMethod -Uri $healthUrl -TimeoutSec 3 | Out-Null; Write-Host "API healthy at $baseUrl" -ForegroundColor Green }
        catch { Write-Warning "API health check failed: $_" }
        continue
    } elseif ($command -eq "/recover") {
        Write-Host "Restarting the inference server only. The Windows display device will not be reset." -ForegroundColor Yellow
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        Write-Host "Reloading the current model and settings..." -ForegroundColor Cyan
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $SpecType -SpecDraftNMax $SpecDraftNMax -SpecDraftModel $SpecDraftModel -KvCacheType $KvCacheType -BatchSizeOverride $BatchSizeOverride -UbatchSizeOverride $UbatchSizeOverride -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
        return
    } elseif ($command -eq "/benchmark") {
        Write-Host "Benchmarking this model. The current server will be stopped while isolated trials run." -ForegroundColor Cyan
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        $benchmarkScript = Join-Path $PSScriptRoot "auto-spec.ps1"
        $profilePath = Join-Path $stateRoot "benchmark-selected.json"
        if (Test-Path -LiteralPath $profilePath) { Remove-Item -LiteralPath $profilePath -Force }
        & $benchmarkScript -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port ($Port + 1) -FitTargetMiB $FitTargetMiB -GpuLayers $GpuLayers -ApiKey $ApiKey -KvCacheType $KvCacheType -MaxGpuUsageMiB $MaxGpuUsageMiB -OutputProfile $profilePath -BenchmarkOnly
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $profilePath)) {
            throw "Benchmark did not produce a safe selected profile. Review the benchmark logs under $stateRoot."
        }
        $selected = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json
        Write-Host ("Selected {0}: batch={1}, ubatch={2}, prefill={3:N2} tok/s, generation={4:N2} tok/s" -f $selected.name,$selected.batch,$selected.ubatch,$selected.prefill_tps,$selected.decode_tps) -ForegroundColor Green
        $benchmarkProfile = [ordered]@{}
        if (Test-Path -LiteralPath $profilePath) { $existingProfile = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json; foreach ($property in $existingProfile.PSObject.Properties) { $benchmarkProfile[$property.Name] = $property.Value } }
        $benchmarkProfile.version = 1
        $benchmarkProfile.model = (Resolve-Path $Model).Path
        $benchmarkProfile.model_bytes = [int64](Get-Item -LiteralPath $Model).Length
        $benchmarkProfile.context = [int]$Context
        $benchmarkProfile.gpu_layers = if ($GpuLayers -match '^[0-9]+$') { [int]$GpuLayers } else { $GpuLayers }
        $benchmarkProfile.batch = [int]$selected.batch
        $benchmarkProfile.ubatch = [int]$selected.ubatch
        $benchmarkProfile.spec_type = [string]$selected.type
        $benchmarkProfile.draft_model = [string]$selected.draft_model
        $benchmarkProfile.n_max = [int]$selected.n_max
        $benchmarkProfile.prefill_tps = [double]$selected.prefill_tps
        $benchmarkProfile.generation_tps = [double]$selected.decode_tps
        $benchmarkProfile.benchmark_results = @($selected.results)
        $benchmarkProfile.benchmark_log_directory = [string]$selected.log_directory
        $benchmarkProfile.benchmark_created = (Get-Date).ToString('o')
        [pscustomobject]$benchmarkProfile | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $profilePath -Encoding UTF8
        Write-Host ("Updated model profile: {0}" -f $profilePath) -ForegroundColor Green
        Write-Host "Restarting chat with the selected profile..." -ForegroundColor Cyan
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $selected.type -SpecDraftNMax $selected.n_max -SpecDraftModel $selected.draft_model -KvCacheType $KvCacheType -BatchSizeOverride $selected.batch -UbatchSizeOverride $selected.ubatch -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
        return
    }
    $messages.Add(@{ role="user"; content=$prompt })
    $request = @{ model=$modelId; messages=@($messages.ToArray()); temperature=0.7; stream=$false } | ConvertTo-Json -Depth 20
    $job = Start-Job -ArgumentList $baseUrl,$ApiKey,$request -ScriptBlock {
        param($url,$key,$body)
        try {
            $result = Invoke-RestMethod -Uri "$url/v1/chat/completions" -Method Post -Headers @{ Authorization="Bearer $key" } -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 600
            ConvertTo-Json -InputObject $result -Depth 30 -Compress
        } catch {
            ConvertTo-Json -InputObject @{ __error=$_.Exception.Message } -Compress
        }
    }
    # Animated inference HUD: compact terminal-native motion, no extra
    # dependencies, and no changes to request timing or model execution.
    $frames = @("|","/","-","\")
    $wave = @(".","o","O","o")
    $frame = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-Host ""
    while ($job.State -eq "Running") {
        $elapsed = [math]::Floor($watch.Elapsed.TotalSeconds)
        $spinner = [string]$frames[$frame % $frames.Count]
        $bars = ""
        for ($bar = 0; $bar -lt 14; $bar++) {
            $waveIndex = ([math]::Abs(($bar * 3 + $frame) % $wave.Count))
            $bars += [string]$wave[$waveIndex]
        }
        $line = ([char]13).ToString() + "  " + $spinner + "  GENERATING  " + $bars + "  " + ("{0:00}:{1:00}" -f [math]::Floor($elapsed / 60),($elapsed % 60)) + "  "
        Write-Host $line -NoNewline -ForegroundColor Cyan
        $frame++
        Wait-Job -Job $job -Timeout 0.12 | Out-Null
    }
    $watch.Stop()
    Write-Host (([char]13).ToString() + (" " * 76) + ([char]13).ToString()) -NoNewline
    $jobText = Receive-Job -Job $job -ErrorAction SilentlyContinue | Out-String
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    try {
        $response = ConvertFrom-Json -InputObject $jobText
        if ($response.__error) { throw $response.__error }
        $answer = [string]$response.choices[0].message.content
        Write-Host ""
        Write-Host ""
        Write-Host "  * " -NoNewline -ForegroundColor Cyan
        Write-Host "Assistant" -ForegroundColor White
        Write-Host ""
        # Plain response text keeps code and Markdown-like output readable.
        Write-Host $answer -ForegroundColor Gray

        $timings = $response.timings
        $promptTps = $null
        $generationTps = $null
        if ($timings) {
            if ($timings.prompt_per_second) { $promptTps = [double]$timings.prompt_per_second }
            if ($timings.predicted_per_second) { $generationTps = [double]$timings.predicted_per_second }
            if ($null -eq $promptTps -and $timings.prompt_ms -gt 0 -and $timings.prompt_n -gt 0) {
                $promptTps = [double]$timings.prompt_n / ([double]$timings.prompt_ms / 1000.0)
            }
            if ($null -eq $generationTps -and $timings.predicted_ms -gt 0 -and $timings.predicted_n -gt 0) {
                $generationTps = [double]$timings.predicted_n / ([double]$timings.predicted_ms / 1000.0)
            }
        }
        $promptTokens = 0
        $generatedTokens = 0
        if ($response.usage) {
            $promptTokens = [int]$response.usage.prompt_tokens
            $generatedTokens = [int]$response.usage.completion_tokens
        }
        if ($promptTokens -eq 0 -and $timings.prompt_n) { $promptTokens = [int]$timings.prompt_n }
        if ($generatedTokens -eq 0 -and $timings.predicted_n) { $generatedTokens = [int]$timings.predicted_n }
        $stats = @()
        if ($null -ne $promptTps) { $stats += ("Prompt processing (prefill): {0:N1} tok/s" -f $promptTps) }
        else { $stats += "Prompt processing: n/a" }
        if ($null -ne $generationTps) { $stats += ("Generation (decode): {0:N1} tok/s" -f $generationTps) }
        else { $stats += "Generation: n/a" }
        $stats += ("Tokens: {0} prompt / {1} generated" -f $promptTokens,$generatedTokens)
        $stats += ("Elapsed: {0:N1}s" -f $watch.Elapsed.TotalSeconds)
        Write-Host ""
        Write-Host ""
        Write-Host "  -- Performance ----------------------------------------" -ForegroundColor DarkGray
        Write-Host "  Prefill " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $promptTps) { Write-Host ("{0:N1} tok/s" -f $promptTps) -NoNewline -ForegroundColor Cyan }
        else { Write-Host "n/a" -NoNewline -ForegroundColor DarkGray }
        Write-Host "    Decode " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $generationTps) { Write-Host ("{0:N1} tok/s" -f $generationTps) -ForegroundColor Green }
        else { Write-Host "n/a" -ForegroundColor DarkGray }
        Write-Host ("  {0} prompt | {1} generated | {2:N1}s" -f $promptTokens,$generatedTokens,$watch.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $messages.Add(@{ role="assistant"; content=$answer })
    } catch {
        Write-Warning "Chat request failed: $_"
        if (Test-Path $stderrLog) { Write-Host "Recent server errors:"; Get-Content $stderrLog -Tail 12 }
        if ($messages.Count -gt 1) { $messages.RemoveAt($messages.Count - 1) }
    }
}
) { [int]$GpuLayers } else { $GpuLayers }
$profileToSave.batch = [int]$batchSize
$profileToSave.ubatch = [int]$ubatchSize
$profileToSave.flash_attention = [bool](-not $NoFlashAttention -and $supportsFlashAttention)
$profileToSave.kv_cache = $KvCacheType
$profileToSave.spec_type = $SpecType
$profileToSave.draft_model = $SpecDraftModel
$profileToSave.n_max = $SpecDraftNMax
$profileToSave.runtime_version = $versionOutput
$profileToSave.last_launched = (Get-Date).ToString("o")
$profileToSave.last_launch_smoke_test = "passed"
$profileToSave.profile_path = $profilePath
[pscustomobject]$profileToSave | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $profilePath -Encoding UTF8
Write-Host ("Model profile saved: {0}" -f $profilePath) -ForegroundColor Green
$messages = New-Object 'System.Collections.Generic.List[object]'
$messages.Add(@{ role="system"; content="You are a helpful assistant." })
Write-Host ""
Write-Host ("  +" + ("-" * 58) + "+") -ForegroundColor DarkCyan
Write-Host ("  |  AMD LOCAL  -  INFERENCE SESSION".PadRight(62) + "|") -ForegroundColor Cyan
Write-Host ("  |" + (" " * 58) + "|") -ForegroundColor DarkCyan
Write-Host ("  |  {0}  |  Context: {1}  |  API: {2}" -f $(if ($GpuLayers -eq "0") { "CPU" } else { "VULKAN" }),$contextDisplay,$Port).PadRight(62) + "|" -ForegroundColor Gray
Write-Host ("  +" + ("-" * 58) + "+") -ForegroundColor DarkCyan
Write-Host ("  MODEL  ") -NoNewline -ForegroundColor DarkGray
Write-Host $modelFileName -ForegroundColor White
Write-Host ("  API ID ") -NoNewline -ForegroundColor DarkGray
Write-Host $modelId -ForegroundColor DarkGray
Write-Host "  /clear  /status  /benchmark  /recover  /exit" -ForegroundColor DarkGray
while ($true) {
    Write-Host ""
    Write-Host "YOU" -ForegroundColor Cyan
    $prompt = Read-Host "  >"
    if ([string]::IsNullOrWhiteSpace($prompt)) { continue }
    $command = $prompt.Trim().ToLowerInvariant()
    if ($command -eq "/exit" -or $command -eq "/quit") {
        Write-Host "Chat closed. Stopping the API server." -ForegroundColor DarkGray
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        }
        $global:LASTEXITCODE = 0
        return
    } elseif ($command -eq "/clear") {
        $messages.Clear()
        $messages.Add(@{ role="system"; content="You are a helpful assistant." })
        Write-Host "Conversation cleared." -ForegroundColor DarkGray
        continue
    } elseif ($command -eq "/status") {
        try { Invoke-RestMethod -Uri $healthUrl -TimeoutSec 3 | Out-Null; Write-Host "API healthy at $baseUrl" -ForegroundColor Green }
        catch { Write-Warning "API health check failed: $_" }
        continue
    } elseif ($command -eq "/recover") {
        Write-Host "Restarting the inference server only. The Windows display device will not be reset." -ForegroundColor Yellow
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        Write-Host "Reloading the current model and settings..." -ForegroundColor Cyan
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $SpecType -SpecDraftNMax $SpecDraftNMax -SpecDraftModel $SpecDraftModel -KvCacheType $KvCacheType -BatchSizeOverride $BatchSizeOverride -UbatchSizeOverride $UbatchSizeOverride -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
        return
    } elseif ($command -eq "/benchmark") {
        Write-Host "Benchmarking this model. The current server will be stopped while isolated trials run." -ForegroundColor Cyan
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        $benchmarkScript = Join-Path $PSScriptRoot "auto-spec.ps1"
        $profilePath = Join-Path $stateRoot "benchmark-selected.json"
        if (Test-Path -LiteralPath $profilePath) { Remove-Item -LiteralPath $profilePath -Force }
        & $benchmarkScript -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port ($Port + 1) -FitTargetMiB $FitTargetMiB -GpuLayers $GpuLayers -ApiKey $ApiKey -KvCacheType $KvCacheType -MaxGpuUsageMiB $MaxGpuUsageMiB -OutputProfile $profilePath -BenchmarkOnly
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $profilePath)) {
            throw "Benchmark did not produce a safe selected profile. Review the benchmark logs under $stateRoot."
        }
        $selected = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json
        Write-Host ("Selected {0}: batch={1}, ubatch={2}, decode={3:N2} tok/s, prefill={4:N2} tok/s" -f $selected.name,$selected.batch,$selected.ubatch,$selected.decode_tps,$selected.prefill_tps) -ForegroundColor Green
        Write-Host "Restarting chat with the selected profile..." -ForegroundColor Cyan
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $selected.type -SpecDraftNMax $selected.n_max -SpecDraftModel $selected.draft_model -KvCacheType $KvCacheType -BatchSizeOverride $selected.batch -UbatchSizeOverride $selected.ubatch -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
        return
    }
    $messages.Add(@{ role="user"; content=$prompt })
    $request = @{ model=$modelId; messages=@($messages.ToArray()); temperature=0.7; stream=$false } | ConvertTo-Json -Depth 20
    $job = Start-Job -ArgumentList $baseUrl,$ApiKey,$request -ScriptBlock {
        param($url,$key,$body)
        try {
            $result = Invoke-RestMethod -Uri "$url/v1/chat/completions" -Method Post -Headers @{ Authorization="Bearer $key" } -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 600
            ConvertTo-Json -InputObject $result -Depth 30 -Compress
        } catch {
            ConvertTo-Json -InputObject @{ __error=$_.Exception.Message } -Compress
        }
    }
    # Animated inference HUD: compact terminal-native motion, no extra
    # dependencies, and no changes to request timing or model execution.
    $frames = @("|","/","-","\")
    $wave = @(".","o","O","o")
    $frame = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-Host ""
    while ($job.State -eq "Running") {
        $elapsed = [math]::Floor($watch.Elapsed.TotalSeconds)
        $spinner = [string]$frames[$frame % $frames.Count]
        $bars = ""
        for ($bar = 0; $bar -lt 14; $bar++) {
            $waveIndex = ([math]::Abs(($bar * 3 + $frame) % $wave.Count))
            $bars += [string]$wave[$waveIndex]
        }
        $line = ([char]13).ToString() + "  " + $spinner + "  GENERATING  " + $bars + "  " + ("{0:00}:{1:00}" -f [math]::Floor($elapsed / 60),($elapsed % 60)) + "  "
        Write-Host $line -NoNewline -ForegroundColor Cyan
        $frame++
        Wait-Job -Job $job -Timeout 0.12 | Out-Null
    }
    $watch.Stop()
    Write-Host (([char]13).ToString() + (" " * 76) + ([char]13).ToString()) -NoNewline
    $jobText = Receive-Job -Job $job -ErrorAction SilentlyContinue | Out-String
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    try {
        $response = ConvertFrom-Json -InputObject $jobText
        if ($response.__error) { throw $response.__error }
        $answer = [string]$response.choices[0].message.content
        Write-Host ""
        Write-Host ""
        Write-Host "  * " -NoNewline -ForegroundColor Cyan
        Write-Host "Assistant" -ForegroundColor White
        Write-Host ""
        # Plain response text keeps code and Markdown-like output readable.
        Write-Host $answer -ForegroundColor Gray

        $timings = $response.timings
        $promptTps = $null
        $generationTps = $null
        if ($timings) {
            if ($timings.prompt_per_second) { $promptTps = [double]$timings.prompt_per_second }
            if ($timings.predicted_per_second) { $generationTps = [double]$timings.predicted_per_second }
            if ($null -eq $promptTps -and $timings.prompt_ms -gt 0 -and $timings.prompt_n -gt 0) {
                $promptTps = [double]$timings.prompt_n / ([double]$timings.prompt_ms / 1000.0)
            }
            if ($null -eq $generationTps -and $timings.predicted_ms -gt 0 -and $timings.predicted_n -gt 0) {
                $generationTps = [double]$timings.predicted_n / ([double]$timings.predicted_ms / 1000.0)
            }
        }
        $promptTokens = 0
        $generatedTokens = 0
        if ($response.usage) {
            $promptTokens = [int]$response.usage.prompt_tokens
            $generatedTokens = [int]$response.usage.completion_tokens
        }
        if ($promptTokens -eq 0 -and $timings.prompt_n) { $promptTokens = [int]$timings.prompt_n }
        if ($generatedTokens -eq 0 -and $timings.predicted_n) { $generatedTokens = [int]$timings.predicted_n }
        $stats = @()
        if ($null -ne $promptTps) { $stats += ("Prompt processing (prefill): {0:N1} tok/s" -f $promptTps) }
        else { $stats += "Prompt processing: n/a" }
        if ($null -ne $generationTps) { $stats += ("Generation (decode): {0:N1} tok/s" -f $generationTps) }
        else { $stats += "Generation: n/a" }
        $stats += ("Tokens: {0} prompt / {1} generated" -f $promptTokens,$generatedTokens)
        $stats += ("Elapsed: {0:N1}s" -f $watch.Elapsed.TotalSeconds)
        Write-Host ""
        Write-Host ""
        Write-Host "  -- Performance ----------------------------------------" -ForegroundColor DarkGray
        Write-Host "  Prefill " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $promptTps) { Write-Host ("{0:N1} tok/s" -f $promptTps) -NoNewline -ForegroundColor Cyan }
        else { Write-Host "n/a" -NoNewline -ForegroundColor DarkGray }
        Write-Host "    Decode " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $generationTps) { Write-Host ("{0:N1} tok/s" -f $generationTps) -ForegroundColor Green }
        else { Write-Host "n/a" -ForegroundColor DarkGray }
        Write-Host ("  {0} prompt | {1} generated | {2:N1}s" -f $promptTokens,$generatedTokens,$watch.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $messages.Add(@{ role="assistant"; content=$answer })
    } catch {
        Write-Warning "Chat request failed: $_"
        if (Test-Path $stderrLog) { Write-Host "Recent server errors:"; Get-Content $stderrLog -Tail 12 }
        if ($messages.Count -gt 1) { $messages.RemoveAt($messages.Count - 1) }
    }
}
) { [int]$GpuLayers } else { $GpuLayers }
        $benchmarkProfile.batch = [int]$selected.batch
        $benchmarkProfile.ubatch = [int]$selected.ubatch
        $benchmarkProfile.spec_type = [string]$selected.type
        $benchmarkProfile.draft_model = [string]$selected.draft_model
        $benchmarkProfile.n_max = [int]$selected.n_max
        $benchmarkProfile.prefill_tps = [double]$selected.prefill_tps
        $benchmarkProfile.generation_tps = [double]$selected.decode_tps
        $benchmarkProfile.benchmark_results = @($selected.results)
        $benchmarkProfile.benchmark_log_directory = [string]$selected.log_directory
        $benchmarkProfile.benchmark_created = (Get-Date).ToString("o")
        [pscustomobject]$benchmarkProfile | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $profilePath -Encoding UTF8
        Write-Host ("Updated model profile: {0}" -f $profilePath) -ForegroundColor Green
        Write-Host "Restarting chat with the selected profile..." -ForegroundColor Cyan
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $selected.type -SpecDraftNMax $selected.n_max -SpecDraftModel $selected.draft_model -KvCacheType $KvCacheType -BatchSizeOverride $selected.batch -UbatchSizeOverride $selected.ubatch -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
        return
    }
    $messages.Add(@{ role="user"; content=$prompt })
    $request = @{ model=$modelId; messages=@($messages.ToArray()); temperature=0.7; stream=$false } | ConvertTo-Json -Depth 20
    $job = Start-Job -ArgumentList $baseUrl,$ApiKey,$request -ScriptBlock {
        param($url,$key,$body)
        try {
            $result = Invoke-RestMethod -Uri "$url/v1/chat/completions" -Method Post -Headers @{ Authorization="Bearer $key" } -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 600
            ConvertTo-Json -InputObject $result -Depth 30 -Compress
        } catch {
            ConvertTo-Json -InputObject @{ __error=$_.Exception.Message } -Compress
        }
    }
    # Animated inference HUD: compact terminal-native motion, no extra
    # dependencies, and no changes to request timing or model execution.
    $frames = @("|","/","-","\")
    $wave = @(".","o","O","o")
    $frame = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-Host ""
    while ($job.State -eq "Running") {
        $elapsed = [math]::Floor($watch.Elapsed.TotalSeconds)
        $spinner = [string]$frames[$frame % $frames.Count]
        $bars = ""
        for ($bar = 0; $bar -lt 14; $bar++) {
            $waveIndex = ([math]::Abs(($bar * 3 + $frame) % $wave.Count))
            $bars += [string]$wave[$waveIndex]
        }
        $line = ([char]13).ToString() + "  " + $spinner + "  GENERATING  " + $bars + "  " + ("{0:00}:{1:00}" -f [math]::Floor($elapsed / 60),($elapsed % 60)) + "  "
        Write-Host $line -NoNewline -ForegroundColor Cyan
        $frame++
        Wait-Job -Job $job -Timeout 0.12 | Out-Null
    }
    $watch.Stop()
    Write-Host (([char]13).ToString() + (" " * 76) + ([char]13).ToString()) -NoNewline
    $jobText = Receive-Job -Job $job -ErrorAction SilentlyContinue | Out-String
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    try {
        $response = ConvertFrom-Json -InputObject $jobText
        if ($response.__error) { throw $response.__error }
        $answer = [string]$response.choices[0].message.content
        Write-Host ""
        Write-Host ""
        Write-Host "  * " -NoNewline -ForegroundColor Cyan
        Write-Host "Assistant" -ForegroundColor White
        Write-Host ""
        # Plain response text keeps code and Markdown-like output readable.
        Write-Host $answer -ForegroundColor Gray

        $timings = $response.timings
        $promptTps = $null
        $generationTps = $null
        if ($timings) {
            if ($timings.prompt_per_second) { $promptTps = [double]$timings.prompt_per_second }
            if ($timings.predicted_per_second) { $generationTps = [double]$timings.predicted_per_second }
            if ($null -eq $promptTps -and $timings.prompt_ms -gt 0 -and $timings.prompt_n -gt 0) {
                $promptTps = [double]$timings.prompt_n / ([double]$timings.prompt_ms / 1000.0)
            }
            if ($null -eq $generationTps -and $timings.predicted_ms -gt 0 -and $timings.predicted_n -gt 0) {
                $generationTps = [double]$timings.predicted_n / ([double]$timings.predicted_ms / 1000.0)
            }
        }
        $promptTokens = 0
        $generatedTokens = 0
        if ($response.usage) {
            $promptTokens = [int]$response.usage.prompt_tokens
            $generatedTokens = [int]$response.usage.completion_tokens
        }
        if ($promptTokens -eq 0 -and $timings.prompt_n) { $promptTokens = [int]$timings.prompt_n }
        if ($generatedTokens -eq 0 -and $timings.predicted_n) { $generatedTokens = [int]$timings.predicted_n }
        $stats = @()
        if ($null -ne $promptTps) { $stats += ("Prompt processing (prefill): {0:N1} tok/s" -f $promptTps) }
        else { $stats += "Prompt processing: n/a" }
        if ($null -ne $generationTps) { $stats += ("Generation (decode): {0:N1} tok/s" -f $generationTps) }
        else { $stats += "Generation: n/a" }
        $stats += ("Tokens: {0} prompt / {1} generated" -f $promptTokens,$generatedTokens)
        $stats += ("Elapsed: {0:N1}s" -f $watch.Elapsed.TotalSeconds)
        Write-Host ""
        Write-Host ""
        Write-Host "  -- Performance ----------------------------------------" -ForegroundColor DarkGray
        Write-Host "  Prefill " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $promptTps) { Write-Host ("{0:N1} tok/s" -f $promptTps) -NoNewline -ForegroundColor Cyan }
        else { Write-Host "n/a" -NoNewline -ForegroundColor DarkGray }
        Write-Host "    Decode " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $generationTps) { Write-Host ("{0:N1} tok/s" -f $generationTps) -ForegroundColor Green }
        else { Write-Host "n/a" -ForegroundColor DarkGray }
        Write-Host ("  {0} prompt | {1} generated | {2:N1}s" -f $promptTokens,$generatedTokens,$watch.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $messages.Add(@{ role="assistant"; content=$answer })
    } catch {
        Write-Warning "Chat request failed: $_"
        if (Test-Path $stderrLog) { Write-Host "Recent server errors:"; Get-Content $stderrLog -Tail 12 }
        if ($messages.Count -gt 1) { $messages.RemoveAt($messages.Count - 1) }
    }
}
) { [int]$GpuLayers } else { $GpuLayers }
$profileToSave.batch = [int]$batchSize
$profileToSave.ubatch = [int]$ubatchSize
$profileToSave.flash_attention = [bool](-not $NoFlashAttention -and $supportsFlashAttention)
$profileToSave.kv_cache = $KvCacheType
$profileToSave.spec_type = $SpecType
$profileToSave.draft_model = $SpecDraftModel
$profileToSave.n_max = $SpecDraftNMax
$profileToSave.runtime_version = $versionOutput
$profileToSave.last_launched = (Get-Date).ToString("o")
$profileToSave.last_launch_smoke_test = "passed"
$profileToSave.profile_path = $profilePath
[pscustomobject]$profileToSave | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $profilePath -Encoding UTF8
Write-Host ("Model profile saved: {0}" -f $profilePath) -ForegroundColor Green
$messages = New-Object 'System.Collections.Generic.List[object]'
$messages.Add(@{ role="system"; content="You are a helpful assistant." })
Write-Host ""
Write-Host ("  +" + ("-" * 58) + "+") -ForegroundColor DarkCyan
Write-Host ("  |  AMD LOCAL  -  INFERENCE SESSION".PadRight(62) + "|") -ForegroundColor Cyan
Write-Host ("  |" + (" " * 58) + "|") -ForegroundColor DarkCyan
Write-Host ("  |  {0}  |  Context: {1}  |  API: {2}" -f $(if ($GpuLayers -eq "0") { "CPU" } else { "VULKAN" }),$contextDisplay,$Port).PadRight(62) + "|" -ForegroundColor Gray
Write-Host ("  +" + ("-" * 58) + "+") -ForegroundColor DarkCyan
Write-Host ("  MODEL  ") -NoNewline -ForegroundColor DarkGray
Write-Host $modelFileName -ForegroundColor White
Write-Host ("  API ID ") -NoNewline -ForegroundColor DarkGray
Write-Host $modelId -ForegroundColor DarkGray
Write-Host "  /clear  /status  /benchmark  /recover  /exit" -ForegroundColor DarkGray
while ($true) {
    Write-Host ""
    Write-Host "YOU" -ForegroundColor Cyan
    $prompt = Read-Host "  >"
    if ([string]::IsNullOrWhiteSpace($prompt)) { continue }
    $command = $prompt.Trim().ToLowerInvariant()
    if ($command -eq "/exit" -or $command -eq "/quit") {
        Write-Host "Chat closed. Stopping the API server." -ForegroundColor DarkGray
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        }
        $global:LASTEXITCODE = 0
        return
    } elseif ($command -eq "/clear") {
        $messages.Clear()
        $messages.Add(@{ role="system"; content="You are a helpful assistant." })
        Write-Host "Conversation cleared." -ForegroundColor DarkGray
        continue
    } elseif ($command -eq "/status") {
        try { Invoke-RestMethod -Uri $healthUrl -TimeoutSec 3 | Out-Null; Write-Host "API healthy at $baseUrl" -ForegroundColor Green }
        catch { Write-Warning "API health check failed: $_" }
        continue
    } elseif ($command -eq "/recover") {
        Write-Host "Restarting the inference server only. The Windows display device will not be reset." -ForegroundColor Yellow
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        Write-Host "Reloading the current model and settings..." -ForegroundColor Cyan
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $SpecType -SpecDraftNMax $SpecDraftNMax -SpecDraftModel $SpecDraftModel -KvCacheType $KvCacheType -BatchSizeOverride $BatchSizeOverride -UbatchSizeOverride $UbatchSizeOverride -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
        return
    } elseif ($command -eq "/benchmark") {
        Write-Host "Benchmarking this model. The current server will be stopped while isolated trials run." -ForegroundColor Cyan
        if ($serverProcess -and -not $serverProcess.HasExited) {
            Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $serverProcess.Id -Timeout 15 -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        $benchmarkScript = Join-Path $PSScriptRoot "auto-spec.ps1"
        $profilePath = Join-Path $stateRoot "benchmark-selected.json"
        if (Test-Path -LiteralPath $profilePath) { Remove-Item -LiteralPath $profilePath -Force }
        & $benchmarkScript -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port ($Port + 1) -FitTargetMiB $FitTargetMiB -GpuLayers $GpuLayers -ApiKey $ApiKey -KvCacheType $KvCacheType -MaxGpuUsageMiB $MaxGpuUsageMiB -OutputProfile $profilePath -BenchmarkOnly
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $profilePath)) {
            throw "Benchmark did not produce a safe selected profile. Review the benchmark logs under $stateRoot."
        }
        $selected = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json
        Write-Host ("Selected {0}: batch={1}, ubatch={2}, decode={3:N2} tok/s, prefill={4:N2} tok/s" -f $selected.name,$selected.batch,$selected.ubatch,$selected.decode_tps,$selected.prefill_tps) -ForegroundColor Green
        Write-Host "Restarting chat with the selected profile..." -ForegroundColor Cyan
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $selected.type -SpecDraftNMax $selected.n_max -SpecDraftModel $selected.draft_model -KvCacheType $KvCacheType -BatchSizeOverride $selected.batch -UbatchSizeOverride $selected.ubatch -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
        return
    }
    $messages.Add(@{ role="user"; content=$prompt })
    $request = @{ model=$modelId; messages=@($messages.ToArray()); temperature=0.7; stream=$false } | ConvertTo-Json -Depth 20
    $job = Start-Job -ArgumentList $baseUrl,$ApiKey,$request -ScriptBlock {
        param($url,$key,$body)
        try {
            $result = Invoke-RestMethod -Uri "$url/v1/chat/completions" -Method Post -Headers @{ Authorization="Bearer $key" } -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 600
            ConvertTo-Json -InputObject $result -Depth 30 -Compress
        } catch {
            ConvertTo-Json -InputObject @{ __error=$_.Exception.Message } -Compress
        }
    }
    # Animated inference HUD: compact terminal-native motion, no extra
    # dependencies, and no changes to request timing or model execution.
    $frames = @("|","/","-","\")
    $wave = @(".","o","O","o")
    $frame = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-Host ""
    while ($job.State -eq "Running") {
        $elapsed = [math]::Floor($watch.Elapsed.TotalSeconds)
        $spinner = [string]$frames[$frame % $frames.Count]
        $bars = ""
        for ($bar = 0; $bar -lt 14; $bar++) {
            $waveIndex = ([math]::Abs(($bar * 3 + $frame) % $wave.Count))
            $bars += [string]$wave[$waveIndex]
        }
        $line = ([char]13).ToString() + "  " + $spinner + "  GENERATING  " + $bars + "  " + ("{0:00}:{1:00}" -f [math]::Floor($elapsed / 60),($elapsed % 60)) + "  "
        Write-Host $line -NoNewline -ForegroundColor Cyan
        $frame++
        Wait-Job -Job $job -Timeout 0.12 | Out-Null
    }
    $watch.Stop()
    Write-Host (([char]13).ToString() + (" " * 76) + ([char]13).ToString()) -NoNewline
    $jobText = Receive-Job -Job $job -ErrorAction SilentlyContinue | Out-String
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    try {
        $response = ConvertFrom-Json -InputObject $jobText
        if ($response.__error) { throw $response.__error }
        $answer = [string]$response.choices[0].message.content
        Write-Host ""
        Write-Host ""
        Write-Host "  * " -NoNewline -ForegroundColor Cyan
        Write-Host "Assistant" -ForegroundColor White
        Write-Host ""
        # Plain response text keeps code and Markdown-like output readable.
        Write-Host $answer -ForegroundColor Gray

        $timings = $response.timings
        $promptTps = $null
        $generationTps = $null
        if ($timings) {
            if ($timings.prompt_per_second) { $promptTps = [double]$timings.prompt_per_second }
            if ($timings.predicted_per_second) { $generationTps = [double]$timings.predicted_per_second }
            if ($null -eq $promptTps -and $timings.prompt_ms -gt 0 -and $timings.prompt_n -gt 0) {
                $promptTps = [double]$timings.prompt_n / ([double]$timings.prompt_ms / 1000.0)
            }
            if ($null -eq $generationTps -and $timings.predicted_ms -gt 0 -and $timings.predicted_n -gt 0) {
                $generationTps = [double]$timings.predicted_n / ([double]$timings.predicted_ms / 1000.0)
            }
        }
        $promptTokens = 0
        $generatedTokens = 0
        if ($response.usage) {
            $promptTokens = [int]$response.usage.prompt_tokens
            $generatedTokens = [int]$response.usage.completion_tokens
        }
        if ($promptTokens -eq 0 -and $timings.prompt_n) { $promptTokens = [int]$timings.prompt_n }
        if ($generatedTokens -eq 0 -and $timings.predicted_n) { $generatedTokens = [int]$timings.predicted_n }
        $stats = @()
        if ($null -ne $promptTps) { $stats += ("Prompt processing (prefill): {0:N1} tok/s" -f $promptTps) }
        else { $stats += "Prompt processing: n/a" }
        if ($null -ne $generationTps) { $stats += ("Generation (decode): {0:N1} tok/s" -f $generationTps) }
        else { $stats += "Generation: n/a" }
        $stats += ("Tokens: {0} prompt / {1} generated" -f $promptTokens,$generatedTokens)
        $stats += ("Elapsed: {0:N1}s" -f $watch.Elapsed.TotalSeconds)
        Write-Host ""
        Write-Host ""
        Write-Host "  -- Performance ----------------------------------------" -ForegroundColor DarkGray
        Write-Host "  Prefill " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $promptTps) { Write-Host ("{0:N1} tok/s" -f $promptTps) -NoNewline -ForegroundColor Cyan }
        else { Write-Host "n/a" -NoNewline -ForegroundColor DarkGray }
        Write-Host "    Decode " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $generationTps) { Write-Host ("{0:N1} tok/s" -f $generationTps) -ForegroundColor Green }
        else { Write-Host "n/a" -ForegroundColor DarkGray }
        Write-Host ("  {0} prompt | {1} generated | {2:N1}s" -f $promptTokens,$generatedTokens,$watch.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $messages.Add(@{ role="assistant"; content=$answer })
    } catch {
        Write-Warning "Chat request failed: $_"
        if (Test-Path $stderrLog) { Write-Host "Recent server errors:"; Get-Content $stderrLog -Tail 12 }
        if ($messages.Count -gt 1) { $messages.RemoveAt($messages.Count - 1) }
    }
}
