[CmdletBinding()]
param(
    [Parameter(Position=0)][string]$Model,
    [string]$ServerPath,
    [ValidateSet("unsloth","upstream")][string]$RuntimeChannel = "unsloth",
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
# Inkling files in the standard Unsloth/LM Studio model folders use Unsloth's
# looped-layer GGUF layout and padded-vocabulary DSpark drafter format. The
# pinned upstream release is stock mainline: it cannot load that target layout,
# and it does not contain the open DSpark PR (#32218). Fail before Vulkan starts
# instead of letting the server report misleading tensor-shape/GPU faults.
$isInklingTarget = [IO.Path]::GetFileName($Model) -match '(?i)inkling-?2?-?mini|inkling2'
if ($RuntimeChannel -eq "upstream" -and $isInklingTarget) {
    throw @"
Inkling-2-Mini is incompatible with the selected stock upstream runtime.
Your selected GGUF is in the Unsloth layout; upstream requires a separate
Mainline_Support target GGUF. Stock upstream also does not include the DSpark
support branch, so its mainline drafter cannot be used with this runtime.

Use the matching Unsloth runtime and the existing Unsloth model/drafter files:
  .\run-ai.ps1 -RuntimeChannel unsloth

This exits before starting llama-server or initializing Vulkan. Your model
files are not modified. The default runtime is already 'unsloth'.
"@
}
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
    # Prefer this project's own runtime and build outputs. Never borrow a
    # globally installed server that may belong to LM Studio or another app.
    $runtimeRoot = Join-Path $env:LOCALAPPDATA ("AMDLocalAI\llama.cpp\" + $RuntimeChannel)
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
        & $installer -Backend $(if ($RuntimeChannel -eq "upstream") { "upstream-vulkan" } else { "auto" })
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
Write-Host ("AMD Local Engine - protected launch ({0} runtime)" -f $RuntimeChannel) -ForegroundColor Cyan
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

# Inkling-2-Mini: prefer its matching DFlash2 sidecar, quantized to Q4_K_M.
# The BF16 sidecar is often too large for this 8 GB eGPU alongside the target
# model. Quantize once into the private AMDLocalAI cache; never modify LM Studio
# or Hugging Face source files. DSpark is deliberately not auto-selected here.
if ($SpecType -eq "none" -and -not $NoAutoDraft -and -not $CpuOnly -and [IO.Path]::GetFileName($Model) -match '(?i)inkling-2-mini|inkling2') {
    $draftRoots = New-Object 'System.Collections.Generic.List[string]'
    foreach ($root in @(
        (Join-Path $env:USERPROFILE ".lmstudio\models"),
        (Join-Path $env:USERPROFILE ".cache\lm-studio\models"),
        (Join-Path $env:LOCALAPPDATA "Unsloth"),
        (Join-Path $env:LOCALAPPDATA "AMDLocalAI\drafters"),
        $env:HF_HUB_CACHE,
        $(if ($env:HF_HOME) { Join-Path $env:HF_HOME "hub" } else { Join-Path $env:USERPROFILE ".cache\huggingface\hub" }),
        $(if ($env:XDG_CACHE_HOME -and -not $env:HF_HOME -and -not $env:HF_HUB_CACHE) { Join-Path $env:XDG_CACHE_HOME "huggingface\hub" } else { $null })
    )) {
        if ($root -and (Test-Path -LiteralPath $root -PathType Container) -and -not $draftRoots.Contains([IO.Path]::GetFullPath($root))) {
            [void]$draftRoots.Add([IO.Path]::GetFullPath($root))
        }
    }
    $dflashMatches = @()
    foreach ($draftRoot in $draftRoots) {
        try {
            $dflashMatches += @(Get-ChildItem -LiteralPath $draftRoot -Filter "*.gguf" -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '(?i)^Inkling-2-Mini-DFlash2.*\.gguf$' })
        } catch {}
    }
    $q4Draft = $dflashMatches | Where-Object { $_.Name -match '(?i)Q4_(K_M|0)' } | Select-Object -First 1
    if (-not $q4Draft) {
        $bf16Draft = $dflashMatches | Where-Object { $_.Name -match '(?i)BF16|F16' } | Select-Object -First 1
        if ($bf16Draft) {
            $quantizer = Get-ChildItem -Path (Split-Path $ServerPath -Parent) -Filter "llama-quantize.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $quantizer) {
                $quantizer = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA "AMDLocalAI\llama.cpp") -Filter "llama-quantize.exe" -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
            }
            if (-not $quantizer) {
                throw "Found the Inkling DFlash2 BF16 draft, but llama-quantize.exe is missing. Install a runtime package that includes llama-quantize.exe, then rerun. The source draft was not modified."
            }
            $draftCache = Join-Path $stateRoot "drafters"
            New-Item -ItemType Directory -Force -Path $draftCache | Out-Null
            $q4Path = Join-Path $draftCache "Inkling-2-Mini-DFlash2-Q4_K_M-align32.gguf"
            $needsQuantize = $true
            if (Test-Path -LiteralPath $q4Path -PathType Leaf) {
                $sourceInfo = Get-Item -LiteralPath $bf16Draft.FullName
                $targetInfo = Get-Item -LiteralPath $q4Path
                if ($targetInfo.LastWriteTimeUtc -ge $sourceInfo.LastWriteTimeUtc -and $targetInfo.Length -gt 0) { $needsQuantize = $false }
            }
            if ($needsQuantize) {
                Write-Host ("Quantizing Inkling DFlash2 to Q4_K_M: {0}" -f $bf16Draft.FullName) -ForegroundColor Cyan
                $previousErrorActionPreference = $ErrorActionPreference
                try {
                    $ErrorActionPreference = "Continue"
                    & $quantizer.FullName "--override-kv" "general.alignment=int:32" $bf16Draft.FullName $q4Path "Q4_K_M"
                    $quantizeExit = $LASTEXITCODE
                } finally {
                    $ErrorActionPreference = $previousErrorActionPreference
                }
                if ($quantizeExit -ne 0 -or -not (Test-Path -LiteralPath $q4Path -PathType Leaf) -or (Get-Item -LiteralPath $q4Path).Length -le 0) {
                    Remove-Item -LiteralPath $q4Path -Force -ErrorAction SilentlyContinue
                    throw "DFlash2 Q4_K_M quantization failed (exit $quantizeExit). The original BF16 draft was left untouched."
                }
                Write-Host ("Created cached Q4_K_M draft ({0:N2} GiB)." -f ((Get-Item -LiteralPath $q4Path).Length / 1GB)) -ForegroundColor Green
            } else {
                Write-Host "Using cached Q4_K_M DFlash2 draft." -ForegroundColor Green
            }
            $q4Draft = Get-Item -LiteralPath $q4Path
        }
    }
    if ($q4Draft) {
        $SpecType = "draft-dflash2"
        $SpecDraftNMax = 7
        $SpecDraftModel = $q4Draft.FullName
        Write-Host ("Auto-enabled Inkling DFlash2 Q4 draft: {0}" -f $SpecDraftModel) -ForegroundColor Cyan
    } else {
        Write-Host "No Inkling DFlash2 Q4/BF16 sidecar found; using normal decoding. DSpark is not auto-selected." -ForegroundColor Yellow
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
$messages = New-Object 'System.Collections.Generic.List[object]'
$messages.Add(@{ role="system"; content="You are a helpful assistant." })
Write-Host ""
Write-Host ("  " + ([char]0x2554) + ("═" * 58) + ([char]0x2557)) -ForegroundColor DarkCyan
Write-Host ("  " + ([char]0x2551) + "  AMD LOCAL  " + ([char]0x2500) + "  INFERENCE SESSION".PadRight(46) + ([char]0x2551)) -ForegroundColor Cyan
Write-Host ("  " + ([char]0x2551) + (" " * 58) + ([char]0x2551)) -ForegroundColor DarkCyan
Write-Host ("  " + ([char]0x2551) + ("  {0}  |  Context: {1}  |  API: {2}" -f $(if ($GpuLayers -eq "0") { "CPU" } else { "VULKAN" }),$contextDisplay,$Port).PadRight(58) + ([char]0x2551)) -ForegroundColor Gray
Write-Host ("  " + ([char]0x255A) + ("═" * 58) + ([char]0x255D)) -ForegroundColor DarkCyan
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
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -RuntimeChannel $RuntimeChannel -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $SpecType -SpecDraftNMax $SpecDraftNMax -SpecDraftModel $SpecDraftModel -KvCacheType $KvCacheType -BatchSizeOverride $BatchSizeOverride -UbatchSizeOverride $UbatchSizeOverride -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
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
        & $PSCommandPath -Model (Resolve-Path $Model).Path -ServerPath (Resolve-Path $ServerPath).Path -RuntimeChannel $RuntimeChannel -Context $Context -Parallel $Parallel -Port $Port -ApiKey $ApiKey -FitTargetMiB $FitTargetMiB -MaxGpuUsageMiB $MaxGpuUsageMiB -GpuLayers $GpuLayers -SpecType $selected.type -SpecDraftNMax $selected.n_max -SpecDraftModel $selected.draft_model -KvCacheType $KvCacheType -BatchSizeOverride $selected.batch -UbatchSizeOverride $selected.ubatch -NoMoeCacheFit:$NoMoeCacheFit -NoFlashAttention:$NoFlashAttention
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
    $frames = @([char]0x280B,[char]0x2819,[char]0x2839,[char]0x2838,[char]0x283C,[char]0x2834,[char]0x2826,[char]0x2827,[char]0x2807,[char]0x280F)
    $wave = @([char]0x2581,[char]0x2583,[char]0x2585,[char]0x2587,[char]0x2588,[char]0x2586,[char]0x2584,[char]0x2582)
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
        Write-Host ("  {0} " -f ([char]0x2736)) -NoNewline -ForegroundColor Cyan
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
        Write-Host "  ── Performance ────────────────────────────────────────" -ForegroundColor DarkGray
        Write-Host "  Prefill " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $promptTps) { Write-Host ("{0:N1} tok/s" -f $promptTps) -NoNewline -ForegroundColor Cyan }
        else { Write-Host "n/a" -NoNewline -ForegroundColor DarkGray }
        Write-Host "    Decode " -NoNewline -ForegroundColor DarkGray
        if ($null -ne $generationTps) { Write-Host ("{0:N1} tok/s" -f $generationTps) -ForegroundColor Green }
        else { Write-Host "n/a" -ForegroundColor DarkGray }
        Write-Host ("  {0} prompt · {1} generated · {2:N1}s" -f $promptTokens,$generatedTokens,$watch.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $messages.Add(@{ role="assistant"; content=$answer })
    } catch {
        Write-Warning "Chat request failed: $_"
        if (Test-Path $stderrLog) { Write-Host "Recent server errors:"; Get-Content $stderrLog -Tail 12 }
        if ($messages.Count -gt 1) { $messages.RemoveAt($messages.Count - 1) }
    }
}
