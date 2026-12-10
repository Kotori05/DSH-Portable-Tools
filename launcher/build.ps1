[CmdletBinding()]
param(
    [string]$Root,
    [string]$OutputPath,
    [ValidateSet('Windows')][string]$Platform
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'build-release-zip.ps1') @PSBoundParameters
exit $LASTEXITCODE
