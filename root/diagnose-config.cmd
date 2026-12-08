@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0diagnose-config.ps1" %*
exit /b %ERRORLEVEL%
