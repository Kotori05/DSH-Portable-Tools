[CmdletBinding()]
param(
    [string]$Root = (Join-Path (Split-Path -Parent $PSScriptRoot) 'root'),
    [string]$OutputPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist\DSH-Portable-Tools.zip')
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'build-release-zip.ps1') -Root $Root -OutputPath $OutputPath
exit $LASTEXITCODE
