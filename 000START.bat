@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Show-EzVmWorkstation.ps1" %*
set "EZVM_RESULT=%ERRORLEVEL%"
if "%~1"=="" pause
exit /b %EZVM_RESULT%
