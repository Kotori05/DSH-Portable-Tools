[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'test-release-zip.ps1')
exit $LASTEXITCODE
