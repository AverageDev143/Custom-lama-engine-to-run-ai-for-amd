# Fast memory-estimation-first tuner for official llama.cpp.
# Runs isolated load + inference trials, then writes a reusable profile.
[CmdletBinding()]
param(
 [Parameter(Mandatory=$true)][string]$Model,
 [Parameter(Mandatory=$true)][string]$ServerPath,
 [int]$Port=9941,[string]$ApiKey="local-engine",
 [int]$MaxGpuUsageMiB=7168,[int]$RamReserveMiB=2560,
 [string]$OutputProfile=(Join-Path $env:LOCALAPPDATA "AMDLocalAI\profiles\auto-tune.json")
)
$ErrorActionPreference="Stop"
$Model=(Resolve-Path -LiteralPath $Model).Path
$ServerPath=(Resolve-Path -LiteralPath $ServerPath).Path
$state=Join-Path $env:LOCALAPPDATA "AMDLocalAI"
if ([string]::IsNullOrWhiteSpace($OutputProfile)) {
 $leaf=[IO.Path]::GetFileNameWithoutExtension($Model) -replace '[^a-zA-Z0-9._-]','_'
 $hashBytes=[Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($Model.ToLowerInvariant()))
 $hash=([BitConverter]::ToString($hashBytes)).Replace('-','').Substring(0,16).ToLowerInvariant()
 $OutputProfile=Join-Path (Join-Path $state "profiles") ("{0}-{1}.json" -f $leaf,$hash)
}
$logDir=Join-Path $state ("autotune-"+(Get-Date -Format "yyyyMMdd-HHmmss"))
New-Item -ItemType Directory -Force -Path $logDir,(Split-Path $OutputProfile -Parent)|Out-Null
function Get-FreeRamMiB { [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory/1KB) }
$help=(& $ServerPath --help 2>&1|Out-String)
$dev=(& $ServerPath --list-devices 2>&1|Out-String)
$m=[regex]::Match($dev,'(?im)^\s*Vulkan[0-9]*:.*?\((\d+)\s+MiB,\s*(\d+)\s+MiB free\)')
if(!$m.Success){throw "No Vulkan memory telemetry; refusing to guess a GPU budget."}
$heap=[int]$m.Groups[1].Value;$freeVram=[int]$m.Groups[2].Value
$gpuBudget=[math]::Min($MaxGpuUsageMiB,$freeVram)
$ram=Get-FreeRamMiB
$modelMiB=[int][math]::Ceiling((Get-Item -LiteralPath $Model).Length/1MB)
# Estimate mmap-resident weight pressure conservatively. A fraction can remain file-backed,
# but keep the OS reserve and avoid assuming the entire GGUF can be resident in RAM.
$ramForModel=[math]::Max(0,$ram-$RamReserveMiB)
$estimatedCpuWeight=[math]::Max(0,$modelMiB-$gpuBudget)
if($ramForModel -lt 1024){throw "Auto-tune blocked: only $ram MiB RAM free; reserve is $RamReserveMiB MiB."}
$ctxPerGiB=4096
$estimatedContext=[int]([math]::Floor(($ramForModel/1024)/1.5)*$ctxPerGiB)
$estimatedContext=[math]::Max(4096,[math]::Min(131072,$estimatedContext))
if($modelMiB -gt $ramForModel+$gpuBudget){
 Write-Warning "Model exceeds estimated RAM+GPU headroom; start with minimal GPU offload and context."
 $estimatedContext=[math]::Min($estimatedContext,4096)
}
Write-Host ("Memory estimate: model={0} MiB, free RAM={1} MiB, RAM reserve={2} MiB, Vulkan free={3} MiB, GPU budget={4} MiB." -f $modelMiB,$ram,$RamReserveMiB,$freeVram,$gpuBudget) -ForegroundColor Cyan
Write-Host ("Estimated starting context: {0:N0}; testing upward only after a successful load+inference." -f $estimatedContext)
$fa=$help -match '(?m)--flash-attn';$kvk=$help -match '(?m)--cache-type-k';$kvv=$help -match '(?m)--cache-type-v'
$contexts=@($estimatedContext,4096,8192,12288,16384,24576,32768,40960,49152,65536,81920,98304,131072)|ForEach-Object{[int]$_}|Where-Object{$_ -ge 4096}|Select-Object -Unique
$layers=@(1,2,4,8,12,16,24,32,48,64,99)
$best=$null;$trial=0;$gpuFault=$false
function Stop-Server($p){if($p -and !$p.HasExited){Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue;try{$p.WaitForExit()}catch{}}}
foreach($ctx in $contexts){
 foreach($layer in $layers){
  $ramNow=Get-FreeRamMiB
  if($ramNow -lt $RamReserveMiB){Write-Warning "Stopping search: RAM reserve reached.";break}
  $trial++;$tag="c$ctx-g$layer";$out=Join-Path $logDir "$tag.out.log";$err=Join-Path $logDir "$tag.err.log"
  $a=@("--model",$Model,"--host","127.0.0.1","--port","$Port","--api-key",$ApiKey,"--parallel","1","--ctx-size","$ctx","--fit-ctx","$ctx","--fit","on","--fit-target","$([math]::Max(1024,$heap-$gpuBudget))","--n-gpu-layers","$layer","--batch-size","64","--ubatch-size","32","--slots")
  if($fa){$a+=@("--flash-attn","on")};if($kvk -and $kvv){$a+=@("--cache-type-k","f16","--cache-type-v","f16")}
  $p=$null
  Write-Host ("Trial {0}: context={1:N0}, GPU layers={2}, RAM free={3} MiB" -f $trial,$ctx,$layer,$ramNow) -ForegroundColor Yellow
  try{
   $q=@($a|ForEach-Object{'"'+([string]$_).Replace('"','\"')+'"'})
   $p=Start-Process -FilePath $ServerPath -ArgumentList ($q -join " ") -WorkingDirectory (Split-Path $ServerPath -Parent) -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
   $ready=$false;$until=(Get-Date).AddSeconds(100)
   while((Get-Date)-lt $until){$p.Refresh();if($p.HasExited){break};try{Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2|Out-Null;$ready=$true;break}catch{};Start-Sleep -Milliseconds 350}
   if(!$ready){throw "Server failed to become healthy."}
   $body=@{model=$Model;messages=@(@{role="user";content="Reply with the word ready."});max_tokens=8;temperature=0;stream=$false}|ConvertTo-Json -Depth 8
   $null=Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/chat/completions" -Method Post -Headers @{Authorization="Bearer $ApiKey"} -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 120
   $runtimeVersion="unknown"
   $oldEap=$ErrorActionPreference
   try{$ErrorActionPreference="Continue";$versionLines=@(& $ServerPath --version 2>&1);if($versionLines.Count){$runtimeVersion=($versionLines -join " ").Trim()}}catch{}finally{$ErrorActionPreference=$oldEap}
   $profile=[pscustomobject]@{version=1;model=$Model;model_bytes=(Get-Item $Model).Length;runtime_version=$runtimeVersion;gpu_heap_mib=$heap;gpu_budget_mib=$gpuBudget;context=$ctx;gpu_layers=$layer;batch=64;ubatch=32;flash_attention=$true;kv_cache="f16";created=(Get-Date).ToString("o")}
   $best=$profile
   Write-Host "PASS: real inference succeeded." -ForegroundColor Green
   # First maximize context. Once this context works, test more layers at the same context.
   break
  }catch{
   $logText="";foreach($f in @($out,$err)){if(Test-Path $f){$logText+=(Get-Content $f -Raw -ErrorAction SilentlyContinue)}}
   if($logText -match '(?i)device lost|device fault|VK_ERROR_DEVICE_LOST|ErrorDeviceLost'){$gpuFault=$true;Write-Warning "Vulkan device fault; stopping trials to avoid repeated device resets."}
   else{Write-Warning ("Rejected context={0}, layers={1}: {2}" -f $ctx,$layer,$_.Exception.Message)}
  }finally{Stop-Server $p;Start-Sleep -Seconds 2}
  if($best -or $gpuFault){break}
 }
 if($best -or $gpuFault){break}
}
if(!$best){throw "No safe configuration passed real inference. Logs: $logDir"}
# Expand context from the first known-good point before spending time on GPU-layer tuning.
$contextCandidates=@(8192,12288,16384,24576,32768,40960,49152,65536,81920,98304,131072)|Where-Object{$_ -gt $best.context}
foreach($ctx in $contextCandidates){
 $ramNow=Get-FreeRamMiB;if($ramNow -lt $RamReserveMiB){break}
 $tag="maxctx-c$ctx-g$($best.gpu_layers)";$out=Join-Path $logDir "$tag.out.log";$err=Join-Path $logDir "$tag.err.log";$p=$null
 try{
  $a=@("--model",$Model,"--host","127.0.0.1","--port","$Port","--api-key",$ApiKey,"--parallel","1","--ctx-size","$ctx","--fit-ctx","$ctx","--fit","on","--fit-target","$([math]::Max(1024,$heap-$gpuBudget))","--n-gpu-layers","$($best.gpu_layers)","--batch-size","64","--ubatch-size","32","--slots")
  if($fa){$a+=@("--flash-attn","on")};if($kvk -and $kvv){$a+=@("--cache-type-k","f16","--cache-type-v","f16")}
  $q=@($a|ForEach-Object{'"'+([string]$_).Replace('"','\"')+'"'})
  $p=Start-Process -FilePath $ServerPath -ArgumentList ($q -join " ") -WorkingDirectory (Split-Path $ServerPath -Parent) -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
  $ready=$false;$until=(Get-Date).AddSeconds(100);while((Get-Date)-lt $until){$p.Refresh();if($p.HasExited){break};try{Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2|Out-Null;$ready=$true;break}catch{};Start-Sleep -Milliseconds 350}
  if(!$ready){throw "Server did not become healthy."}
  $body=@{model=$Model;messages=@(@{role="user";content="Reply ready."});max_tokens=8;temperature=0;stream=$false}|ConvertTo-Json -Depth 8
  $null=Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/chat/completions" -Method Post -Headers @{Authorization="Bearer $ApiKey"} -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 120
  $best.context=$ctx;Write-Host "Higher context passed: $ctx tokens" -ForegroundColor Green
 }catch{
  $logText="";foreach($f in @($out,$err)){if(Test-Path $f){$logText+=(Get-Content $f -Raw -ErrorAction SilentlyContinue)}}
  if($logText -match '(?i)device lost|device fault|VK_ERROR_DEVICE_LOST|ErrorDeviceLost'){$gpuFault=$true;Write-Warning "Vulkan device lost at context $ctx; retaining last known-good context."}
  else{Write-Host "Context $ctx rejected; retaining last known-good context." -ForegroundColor DarkYellow}
  break
 }finally{Stop-Server $p;Start-Sleep -Seconds 2}
}
# With a known-good maximum context, climb GPU layer count while holding context fixed.
$bestCtx=$best.context
foreach($layer in $layers){
 if($layer -le $best.gpu_layers){continue}
 $ramNow=Get-FreeRamMiB;if($ramNow -lt $RamReserveMiB){break}
 $tag="maxgpu-c$bestCtx-g$layer";$out=Join-Path $logDir "$tag.out.log";$err=Join-Path $logDir "$tag.err.log";$p=$null
 try{
  $a=@("--model",$Model,"--host","127.0.0.1","--port","$Port","--api-key",$ApiKey,"--parallel","1","--ctx-size","$bestCtx","--fit-ctx","$bestCtx","--fit","on","--fit-target","$([math]::Max(1024,$heap-$gpuBudget))","--n-gpu-layers","$layer","--batch-size","64","--ubatch-size","32","--slots")
  if($fa){$a+=@("--flash-attn","on")};if($kvk -and $kvv){$a+=@("--cache-type-k","f16","--cache-type-v","f16")}
  $q=@($a|%{'"'+([string]$_).Replace('"','\"')+'"'})
  $p=Start-Process -FilePath $ServerPath -ArgumentList ($q -join " ") -WorkingDirectory (Split-Path $ServerPath -Parent) -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
  $ready=$false;$until=(Get-Date).AddSeconds(100);while((Get-Date)-lt $until){$p.Refresh();if($p.HasExited){break};try{Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2|Out-Null;$ready=$true;break}catch{};Start-Sleep -Milliseconds 350}
  if(!$ready){throw "Not healthy"}
  $body=@{model=$Model;messages=@(@{role="user";content="Reply ready."});max_tokens=8;temperature=0;stream=$false}|ConvertTo-Json -Depth 8
  $null=Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/chat/completions" -Method Post -Headers @{Authorization="Bearer $ApiKey"} -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 120
  $best.gpu_layers=$layer;Write-Host "Higher GPU layer candidate passed: $layer" -ForegroundColor Green
 }catch{
  $logText="";foreach($f in @($out,$err)){if(Test-Path $f){$logText+=(Get-Content $f -Raw -ErrorAction SilentlyContinue)}}
  if($logText -match '(?i)device lost|device fault|VK_ERROR_DEVICE_LOST|ErrorDeviceLost'){$gpuFault=$true;Write-Warning "Vulkan device lost at $layer layers; retaining last known-good profile."}
  else{Write-Host "Layer count $layer rejected; retaining last known-good profile." -ForegroundColor DarkYellow}
  break
 }finally{Stop-Server $p;Start-Sleep -Seconds 2}
}
$best|Add-Member -NotePropertyName gpu_fault_seen -NotePropertyValue $gpuFault -Force
$best|Add-Member -NotePropertyName log_directory -NotePropertyValue $logDir -Force
$best|ConvertTo-Json -Depth 6|Set-Content -LiteralPath $OutputProfile -Encoding UTF8
Write-Host "";Write-Host ("Selected stable profile: context={0:N0}, GPU layers={1}, batch=64, ubatch=32" -f $best.context,$best.gpu_layers) -ForegroundColor Green
Write-Host "Profile saved: $OutputProfile"
