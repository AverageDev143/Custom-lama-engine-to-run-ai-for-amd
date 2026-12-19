[CmdletBinding()]
param(
 [Parameter(Mandatory=$true)][string]$Model,
 [Parameter(Mandatory=$true)][string]$ServerPath,
 [int]$Context=4096,[int]$Parallel=1,[int]$Port=9931,[int]$FitTargetMiB=1024,
 [string]$GpuLayers="auto",[int]$DraftNMax=3,[string]$CandidateFile="",[int]$Trials=3,[int]$Tokens=48
)
$ErrorActionPreference="Stop"
function Stop-Child($p) { if($p -and -not $p.HasExited){try{$p.Kill();$p.WaitForExit(5000)|Out-Null}catch{}} }
function Get-FreeRam { [int64](Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB }
function Wait-Ready($p) {
 $end=(Get-Date).AddSeconds(90)
 while((Get-Date)-lt $end){$p.Refresh();if($p.HasExited){return $false}
  try{$h=Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2;if($h){return $true}}catch{}
  Start-Sleep -Milliseconds 500
 };return $false
}
function Measure-Rate($p) {
 $rates=@();$body=@{prompt="Explain how a computer executes a sequence of instructions.";n_predict=$Tokens;temperature=0;seed=1234;cache_prompt=$false}|ConvertTo-Json -Compress
 for($i=0;$i -lt $Trials;$i++){
  try{$r=Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$Port/completion" -ContentType "application/json" -Body $body -TimeoutSec 240
   $p.Refresh();if($p.HasExited){return $null};$v=0.0
   if($r.timings.predicted_per_second){$v=[double]$r.timings.predicted_per_second}
   elseif($r.timings.predicted_ms -gt 0 -and $r.timings.predicted_n -gt 0){$v=1000.0*[double]$r.timings.predicted_n/[double]$r.timings.predicted_ms}
   if($v -gt 0 -and -not [double]::IsNaN($v) -and -not [double]::IsInfinity($v)){$rates+= $v}
  }catch{return $null}
 }
 if($rates.Count -lt 2){return $null};$sorted=@($rates|Sort-Object);return [math]::Round([double]$sorted[[math]::Floor($sorted.Count/2)],3)
}
function Start-Trial($argsList,$log) {
 $quoted=@($argsList|ForEach-Object { $s=[string]$_;if($s -match '[\s"]'){' "'+$s.Replace('"','\"')+'"'}else{$s} })
 Start-Process -FilePath $ServerPath -ArgumentList ($quoted -join " ") -PassThru -WindowStyle Hidden -RedirectStandardOutput $log -RedirectStandardError "$log.err"
}
if(!(Test-Path $Model -PathType Leaf)){throw "Target model not found: $Model"}
if(!(Test-Path $ServerPath -PathType Leaf)){throw "llama-server not found: $ServerPath"}
if($Trials -lt 2 -or $Trials -gt 7){throw "Trials must be 2 through 7."}
if($Tokens -lt 24 -or $Tokens -gt 128){throw "Tokens must be 24 through 128."}
$Model=(Resolve-Path $Model).Path;$ServerPath=(Resolve-Path $ServerPath).Path;$targetBytes=(Get-Item $Model).Length
$base=@("--model",$Model,"--n-gpu-layers",$GpuLayers,"--ctx-size","$Context","--parallel","$Parallel","--batch-size","256","--ubatch-size","128","--fit","on","--fit-ctx","1024","--fit-target","$FitTargetMiB","--host","127.0.0.1","--port","$Port","--slots","--metrics","--moe-cache-fit","--lazy-mode","auto")
$candidates=@(
 [pscustomobject]@{Name="none baseline";Type="none";Draft="";N=$DraftNMax;Bytes=0},
 [pscustomobject]@{Name="MTP";Type="draft-mtp";Draft="";N=$DraftNMax;Bytes=0},
 [pscustomobject]@{Name="ngram-mod";Type="ngram-mod";Draft="";N=32;Bytes=16MB},
 [pscustomobject]@{Name="ngram-simple";Type="ngram-simple";Draft="";N=32;Bytes=16MB}
)
if(-not $CandidateFile){$defaultManifest=Join-Path $PSScriptRoot "speculative-candidates.json";if(Test-Path $defaultManifest -PathType Leaf){$CandidateFile=$defaultManifest}}
if($CandidateFile){
 if(!(Test-Path $CandidateFile -PathType Leaf)){throw "Candidate manifest not found: $CandidateFile"}
 $cfg=Get-Content -Raw $CandidateFile|ConvertFrom-Json
 foreach($c in @($cfg.candidates)){
  if($c.type -notin @("draft-simple","draft-eagle3","draft-dflash","draft-dflash2","draft-dspark","draft-lilicorr")){Write-Warning "Skipping unsupported candidate type: $($c.type)";continue}
  if(!$c.draft_model -or !(Test-Path $c.draft_model -PathType Leaf)){Write-Warning "Skipping $($c.type): compatible draft_model file missing.";continue}
  $draft=(Resolve-Path $c.draft_model).Path;$bytes=(Get-Item $draft).Length;$n=if($c.n_max){[int]$c.n_max}else{$DraftNMax}
  $candidates+= [pscustomobject]@{Name="$($c.type): $([IO.Path]::GetFileName($draft))";Type=[string]$c.type;Draft=$draft;N=$n;Bytes=$bytes}
 }
}
Write-Host "Automatic speculative selection: testing baseline, MTP, n-gram and configured draft candidates." -ForegroundColor Cyan
Write-Host "VRAM telemetry is not consistent across Windows Vulkan drivers; llama.cpp fit remains enabled."
$results=@();$best=$null;$logs=Join-Path $env:TEMP ("amd-spec-"+[guid]::NewGuid().ToString("N"));New-Item -ItemType Directory $logs|Out-Null
try{
 foreach($c in $candidates){
  $free=Get-FreeRam
  if($c.Bytes -gt 0 -and $free -lt ($targetBytes+$c.Bytes+3GB)){Write-Warning "Skipping $($c.Name): target and draft file sizes plus a 3 GiB system reserve exceed current free RAM.";continue}
  $argsList=@($base);if($c.Type -ne "none"){$argsList+=@("--spec-type",$c.Type,"--spec-draft-n-max","$($c.N)");if($c.Draft){$argsList+=@("--spec-draft-model",$c.Draft)}}
  $log=Join-Path $logs (($c.Type -replace '[^a-zA-Z0-9_-]','_')+".log");$p=$null
  Write-Host "Testing $($c.Name) ..." -ForegroundColor Yellow
  try{
   $p=Start-Trial $argsList $log
   if(!(Wait-Ready $p)){Write-Warning "Rejected: server failed readiness. Log: $log";continue}
   $rate=Measure-Rate $p
   if($null -eq $rate){Write-Warning "Rejected: benchmark did not return valid decode timings.";continue}
   $item=[pscustomobject]@{Mode=$c.Name;Type=$c.Type;Draft=$c.Draft;N=$c.N;TokSec=$rate};$results+= $item
   Write-Host ("  median decode: {0} tok/s" -f $rate) -ForegroundColor Green
   if(!$best -or $rate -gt $best.TokSec){$best=$item}
  }finally{Stop-Child $p;Start-Sleep -Seconds 2}
 }
 if(!$best){throw "No candidate completed a valid benchmark. Logs: $logs"}
 Write-Host "Results (median decode tokens/sec):" -ForegroundColor Cyan
 $results|Sort-Object TokSec -Descending|Format-Table Mode,TokSec -AutoSize
 Write-Host ("Selected {0}: {1} tok/s" -f $best.Mode,$best.TokSec) -ForegroundColor Green
 $final=@($base);if($best.Type -ne "none"){$final+=@("--spec-type",$best.Type,"--spec-draft-n-max","$($best.N)");if($best.Draft){$final+=@("--spec-draft-model",$best.Draft)}}
 Write-Host "Starting selected configuration. Press Ctrl+C to stop."
 & $ServerPath @final;exit $LASTEXITCODE
}finally{Write-Host "Trial logs retained at: $logs"}
