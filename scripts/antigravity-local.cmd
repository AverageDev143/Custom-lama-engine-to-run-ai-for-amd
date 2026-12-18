@echo off
setlocal
cd /d "%~dp0\.."
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0antigravity-local.ps1"
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" echo Local Antigravity launcher exited with code %RC%.
pause
exit /b %RC%
