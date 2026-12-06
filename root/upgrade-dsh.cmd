@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0upgrade-dsh.ps1" %*
exit /b %ERRORLEVEL%
