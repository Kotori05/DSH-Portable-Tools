@echo off
setlocal
if exist "%~dp0portable-shortcut.ps1" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0portable-shortcut.ps1"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0portable-menu.ps1"
set "DSH_MENU_EXIT_CODE=%ERRORLEVEL%"
pause
exit /b %DSH_MENU_EXIT_CODE%
