@echo off
setlocal
set "ROOT=%~dp0"
for %%D in ("%~dp0.") do if /I "%%~nxD"=="portable-tools" for %%R in ("%~dp0..") do set "ROOT=%%~fR\"
set "DSH_HOME=%ROOT%data"
set "NPM_CONFIG_CACHE=%ROOT%cache\npm"
set "NPM_CONFIG_USERCONFIG=%ROOT%config\npmrc"
set "PNPM_CONFIG_STORE_DIR=%ROOT%cache\pnpm-store"
set "XDG_CONFIG_HOME=%ROOT%config"
set "PNPM_HOME=%ROOT%runtime\pnpm-home"
set "PATH=%ROOT%node_modules\.bin;%ROOT%runtime\node;%PATH%"
if not exist "%DSH_HOME%" mkdir "%DSH_HOME%"
if not exist "%NPM_CONFIG_CACHE%" mkdir "%NPM_CONFIG_CACHE%"
if not exist "%PNPM_CONFIG_STORE_DIR%" mkdir "%PNPM_CONFIG_STORE_DIR%"
if not exist "%XDG_CONFIG_HOME%" mkdir "%XDG_CONFIG_HOME%"
cd /d "%ROOT%"
call "%ROOT%node_modules\.bin\dsh.cmd" %*
exit /b %ERRORLEVEL%
