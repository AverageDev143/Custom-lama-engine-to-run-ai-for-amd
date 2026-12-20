[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"

# Restart only the discrete WX 8200 display device. Never request a Windows reboot.
$gpuDevices = @(Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" |
    Where-Object { $_.Name -match '(?i)PRO WX 8200' -and $_.PNPDeviceID })
if ($gpuDevices.Count -ne 1) {
    throw "Expected exactly one Radeon PRO WX 8200 display device; found $($gpuDevices.Count). No device was changed."
}
$instanceId = [string]$gpuDevices[0].PNPDeviceID
$pnputil = Join-Path $env:WINDIR "System32\pnputil.exe"
if (-not (Test-Path -LiteralPath $pnputil -PathType Leaf)) {
    throw "PnPUtil was not found at $pnputil."
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "Requesting administrator permission to restart only the WX 8200 device..." -ForegroundColor Yellow
    $ps = Join-Path $PSHOME "powershell.exe"
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
    $elevated = Start-Process -FilePath $ps -ArgumentList $argLine -Verb RunAs -Wait -PassThru
    $global:LASTEXITCODE = [int]$elevated.ExitCode
    return
}

Write-Host ("Restarting display device: {0}" -f $gpuDevices[0].Name) -ForegroundColor Cyan
Write-Host ("Device instance: {0}" -f $instanceId) -ForegroundColor DarkGray
$output = & $pnputil /restart-device $instanceId 2>&1
$output | ForEach-Object { Write-Host $_ }
if ($LASTEXITCODE -ne 0) {
    throw "PnPUtil could not restart the WX 8200 (exit code $LASTEXITCODE). Windows was not rebooted."
}
Start-Sleep -Seconds 5
$check = Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" |
    Where-Object { $_.PNPDeviceID -eq $instanceId }
if (-not $check -or $check.ConfigManagerErrorCode -ne 0) {
    throw "The WX 8200 did not return to a healthy PnP state. Windows was not rebooted; inspect Device Manager."
}
Write-Host "WX 8200 device restart completed." -ForegroundColor Green
$global:LASTEXITCODE = 0
