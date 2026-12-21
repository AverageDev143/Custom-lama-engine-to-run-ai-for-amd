[CmdletBinding()]
param(
 [Parameter(Mandatory=$true)][string]$Model,
 [Parameter(Mandatory=$true)][string]$ServerPath,
 [ValidateRange(40960,262144)][int]$Context=40960,
 [int]$Parallel=1,[int]$Port=9932,[int]$FitTargetMiB=4486,[int]$MaxGpuUsageMiB=7168,
 [string]$GpuLayers="auto",[string]$ApiKey="local-engine",[string]$KvCacheType="f16",
 [Parameter(Mandatory=$true)][string]$OutputProfile,[switch]$BenchmarkOnly
)
$ErrorActionPreference="Stop"
if(!(Test-Path -LiteralPath $Model -PathType Leaf)){throw "Model file not found: $Model"}
if(!(Test-Path -LiteralPath $ServerPath -PathType Leaf)){throw "llama-server not found: $ServerPath"}
$Model=(Resolve-Path $Model).Path;$ServerPath=(Resolve-Path $ServerPath).Path
$stateRoot=Join-Path $env:LOCALAPPDATA "AMDLocalAI"
$logRoot=Join-Path $stateRoot ("benchmark-"+(Get-Date -Format "yyyyMMdd-HHmmss"))
New-Item -ItemType Directory -Force -Path $logRoot|Out-Null
$help=(& $ServerPath --help 2>&1|Out-String)
$supportK=$help -match '(?m)--cache-type-k';$supportV=$help -match '(?m)--cache-type-v';$supportFA=$help -match '(?m)--flash-attn'
$ram=[int64](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory*1KB
$modelBytes=(Get-Item -LiteralPath $Model).Length
if($ram -lt 2560MB){throw "Benchmark blocked: less than 2.5 GiB free system RAM. Close applications and retry."}
$roots=@(
 (Join-Path $env:USERPROFILE ".lmstudio\models"),
 (Join-Path $env:USERPROFILE ".cache\lm-studio\models"),
 (Join-Path $env:LOCALAPPDATA "Unsloth"),
 (Join-Path $env:LOCALAPPDATA "AMDLocalAI\drafters"),
 $env:HF_HUB_CACHE,
 $(if($env:HF_HOME){Join-Path $env:HF_HOME "hub"}else{Join-Path $env:USERPROFILE ".cache\huggingface\hub"}),
 $(if($env:XDG_CACHE_HOME -and -not $env:HF_HOME -and -not $env:HF_HUB_CACHE){Join-Path $env:XDG_CACHE_HOME "huggingface\hub"}else{$null})
)|Where-Object{$_ -and (Test-Path -LiteralPath $_ -PathType Container)}|Select-Object -Unique
$targetIsInkling=[IO.Path]::GetFileName($Model) -match '(?i)inkling-?2?-?mini|inkling2'
$drafts=@()
foreach($root in $roots){try{$drafts+=@(Get-ChildItem -LiteralPath $root -Filter "*.gguf" -File -Recurse -ErrorAction SilentlyContinue|Where-Object{if($targetIsInkling){$_.Name -match '(?i)inkling'}else{$_.Name -match '(?i)draft'}})}catch{}}
$drafts=@($drafts|Sort-Object FullName -Unique)
$candidates=New-Object System.Collections.ArrayList
[void]$candidates.Add([pscustomobject]@{name="No speculation";type="none";draft_model="";n_max=3})
[void]$candidates.Add([pscustomobject]@{name="n-gram mod";type="ngram-mod";draft_model="";n_max=32})
[void]$candidates.Add([pscustomobject]@{name="n-gram simple";type="ngram-simple";draft_model="";n_max=32})
[void]$candidates.Add([pscustomobject]@{name="n-gram cache";type="ngram-cache";draft_model="";n_max=32})
[void]$candidates.Add([pscustomobject]@{name="n-gram map-k";type="ngram-map-k";draft_model="";n_max=32})
[void]$candidates.Add([pscustomobject]@{name="n-gram map-k4v";type="ngram-map-k4v";draft_model="";n_max=32})
foreach($d in $drafts){
 $type=$null
 if($d.Name -match '(?i)dspark'){$type="draft-dspark"}elseif($d.Name -match '(?i)dflash2'){$type="draft-dflash2"}elseif($d.Name -match '(?i)dflash'){$type="draft-dflash"}
 if($type){
  $free=[int64](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory*1KB
  if($free -lt ($d.Length+2560MB)){Write-Warning "Skipping $($d.Name): draft plus 2.5 GiB Windows reserve exceeds free RAM.";continue}
  [void]$candidates.Add([pscustomobject]@{name="$type - $($d.Name)";type=$type;draft_model=$d.FullName;n_max=3})
  if($type -in @("draft-dspark","draft-dflash2")){[void]$candidates.Add([pscustomobject]@{name="draft-dflash autodetect - $($d.Name)";type="draft-dflash";draft_model=$d.FullName;n_max=3})}
 }
}
# Inkling-2-Mini's native drafter is DSpark, not a conventional MTP head.
# Do not trial draft-mtp merely because the server advertises that CLI mode.
$batches=@([pscustomobject]@{batch=64;ubatch=32},[pscustomobject]@{batch=128;ubatch=64}) # Start from the known-good 64/32 profile, then test 128/64; stop immediately on a Vulkan device fault.
$results=New-Object System.Collections.ArrayList;$gpuFault=$false
function Stop-Trial($p){if($p -and -not $p.HasExited){try{Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue;$p.WaitForExit()}catch{}}}
function Measure-Once($port,$key,$prompt){
 $body=@{prompt=$prompt;n_predict=48;temperature=0;seed=20261220;cache_prompt=$false}|ConvertTo-Json -Compress
 $r=Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$port/completion" -Headers @{Authorization="Bearer $key"} -ContentType "application/json" -Body $body -TimeoutSec 240
 $pt=0.0;$dt=0.0
 if($r.timings.prompt_per_second){$pt=[double]$r.timings.prompt_per_second}elseif($r.timings.prompt_ms -gt 0 -and $r.timings.prompt_n -gt 0){$pt=1000.0*[double]$r.timings.prompt_n/[double]$r.timings.prompt_ms}
 if($r.timings.predicted_per_second){$dt=[double]$r.timings.predicted_per_second}elseif($r.timings.predicted_ms -gt 0 -and $r.timings.predicted_n -gt 0){$dt=1000.0*[double]$r.timings.predicted_n/[double]$r.timings.predicted_ms}
 if($pt -le 0 -or $dt -le 0){throw "No valid prompt/decode timing returned."}
 return [pscustomobject]@{prefill=$pt;decode=$dt;prefill_ms=[double]$r.timings.prompt_ms;decode_ms=[double]$r.timings.predicted_ms}
}
$prompt=("Explain the design of a reliable local inference engine, including memory allocation, speculative decoding, scheduling, and performance measurement. " * 12)
Write-Host "Safe benchmark: context $Context, GPU budget $MaxGpuUsageMiB MiB; starting from batch 64/32, then testing 128/64 if stable." -ForegroundColor Cyan
if ($targetIsInkling) { Write-Host "Inkling compatibility: testing native DSpark and compatible DFlash candidates; conventional draft-mtp is not assumed compatible with this GGUF." } else { Write-Host "Testing available compatible speculative decoding candidates, including MTP where the runtime/model exposes it." }
try{
 foreach($c in $candidates){
  foreach($b in $batches){
   if($gpuFault){break}
   $free=[int64](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory*1KB
   if($free -lt 2560MB){Write-Warning "Stopping: free system RAM fell below the 2.5 GiB safety reserve.";break}
   $a=@("--model",$Model,"--parallel","$Parallel","--batch-size","$($b.batch)","--ubatch-size","$($b.ubatch)","--fit","on","--fit-target","$FitTargetMiB","--fit-ctx","$Context","--host","127.0.0.1","--port","$Port","--slots","--api-key",$ApiKey)
   if($GpuLayers -eq "0"){$a+=@("--n-gpu-layers","0","--ctx-size","$Context")}elseif($GpuLayers -ne "auto"){$a+=@("--n-gpu-layers",$GpuLayers)}
   if($supportFA){$a+=@("--flash-attn","on")}
   if($supportK -and $supportV){$a+=@("--cache-type-k",$KvCacheType,"--cache-type-v",$KvCacheType)}
   if($c.type -ne "none"){
    $a+=@("--spec-type",$c.type,"--spec-draft-n-max","$($c.n_max)")
    if($c.type -eq "draft-dspark" -and $help -match '(?m)--spec-draft-sampling'){$a+=@("--spec-draft-sampling","probabilistic")}
    if($c.draft_model){$a+=@("--spec-draft-model",$c.draft_model)}
    if($c.type -in @("draft-dflash","draft-dflash2","draft-dspark")){if($supportFA -and -not ($a -contains "--flash-attn")){$a+=@("--flash-attn","on")};if($help -match '(?m)--jinja'){$a+="--jinja"}}
   }
   $tag=("{0}-b{1}-u{2}" -f ($c.type -replace '[^a-zA-Z0-9_-]','_'),$b.batch,$b.ubatch)
   $log=Join-Path $logRoot "$tag.log";$err="$log.err";$p=$null
   Write-Host "Testing $($c.name), batch=$($b.batch), ubatch=$($b.ubatch)" -ForegroundColor Yellow
   try{
    $quoted=@($a|ForEach-Object{'"'+([string]$_).Replace('"','\"')+'"'})
    $p=Start-Process -FilePath $ServerPath -ArgumentList ($quoted -join " ") -PassThru -WindowStyle Hidden -WorkingDirectory (Split-Path $ServerPath -Parent) -RedirectStandardOutput $log -RedirectStandardError $err
    $ready=$false;$until=(Get-Date).AddSeconds(120)
    while((Get-Date)-lt $until){$p.Refresh();if($p.HasExited){break};try{Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -Headers @{Authorization="Bearer $ApiKey"} -TimeoutSec 2|Out-Null;$ready=$true;break}catch{};Start-Sleep -Milliseconds 500}
    if(!$ready){throw "Server failed readiness."}
    $null=Measure-Once $Port $ApiKey $prompt
    $m1=Measure-Once $Port $ApiKey $prompt;$m2=Measure-Once $Port $ApiKey $prompt
    $prefill=[math]::Round(($m1.prefill+$m2.prefill)/2,3);$decode=[math]::Round(($m1.decode+$m2.decode)/2,3)
    $prefillMs=[math]::Round(($m1.prefill_ms+$m2.prefill_ms)/2,1);$decodeMs=[math]::Round(($m1.decode_ms+$m2.decode_ms)/2,1)
    [void]$results.Add([pscustomobject]@{name=$c.name;type=$c.type;draft_model=$c.draft_model;n_max=$c.n_max;batch=$b.batch;ubatch=$b.ubatch;prefill_tps=$prefill;decode_tps=$decode;prefill_ms=$prefillMs;decode_ms=$decodeMs;score=[math]::Sqrt($prefill*$decode)})
    Write-Host ("  prefill {0:N2} tok/s ({1:N0} ms) | generation {2:N2} tok/s ({3:N0} ms)" -f $prefill,$prefillMs,$decode,$decodeMs) -ForegroundColor Green
   }catch{
    $logText="";foreach($lp in @($log,$err)){if(Test-Path $lp){$logText+=(Get-Content $lp -Raw -ErrorAction SilentlyContinue)}}
    if($logText -match '(?i)device lost|device fault|VK_ERROR_DEVICE_LOST|ErrorDeviceLost'){$gpuFault=$true;Write-Warning "GPU fault detected; stopping the remaining benchmark to avoid further stress."}
    else{Write-Warning "Rejected $tag : $($_.Exception.Message)"}
   }finally{Stop-Trial $p;Start-Sleep -Seconds 3}
  }
  if($gpuFault){break}
 }
 if($results.Count -eq 0){throw "No candidate completed a valid inference test. Logs: $logRoot"}
 $best=$results|Sort-Object -Property @{Expression="score";Descending=$true},@{Expression="decode_tps";Descending=$true}|Select-Object -First 1
 $profile=[pscustomobject]@{version=1;model=$Model;context=$Context;name=$best.name;type=$best.type;draft_model=$best.draft_model;n_max=$best.n_max;batch=$best.batch;ubatch=$best.ubatch;prefill_tps=$best.prefill_tps;decode_tps=$best.decode_tps;prefill_ms=$best.prefill_ms;decode_ms=$best.decode_ms;gpu_fault_seen=$gpuFault;log_directory=$logRoot;results=@($results)}
 $profile|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $OutputProfile -Encoding UTF8
 Write-Host "";Write-Host "Results, sorted by balanced prefill/decode score:" -ForegroundColor Cyan
 $results|Sort-Object score -Descending|Format-Table name,batch,ubatch,prefill_tps,prefill_ms,decode_tps,decode_ms,score -AutoSize
 Write-Host ("Selected {0}: batch={1}/{2}, prefill={3:N2} tok/s ({4:N0} ms), generation={5:N2} tok/s ({6:N0} ms)" -f $best.name,$best.batch,$best.ubatch,$best.prefill_tps,$best.prefill_ms,$best.decode_tps,$best.decode_ms) -ForegroundColor Green
 Write-Host "Logs: $logRoot"
 return
}catch{Write-Error $_;throw}