
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
# Windows PowerShell 5.1. Run each operation in its own process.
$ErrorActionPreference = 'Stop'
$PowerShell = Join-Path $PSHOME 'powershell.exe'
Push-Location -LiteralPath $PSScriptRoot
try {
    while ($true) {
        Write-Host (Get-PortableText 'portable-menu.1' '
DeepSeek Harness Portable')
        Write-Host (Get-PortableText 'portable-menu.2' '  1. Start DSH Web')
        Write-Host (Get-PortableText 'portable-menu.3' '  2. Update DSH or Profile plugins')
        Write-Host (Get-PortableText 'portable-menu.4' '  3. Package DSH Portable')
        Write-Host (Get-PortableText 'portable-menu.5' '  4. Deploy from ZIP, a DSH version, or a manifest')
        Write-Host (Get-PortableText 'portable-menu.6' '  5. Check startup requirements')
        Write-Host (Get-PortableText 'portable-menu.7' '  0. Exit')
        $Default = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'runtime\node\node.exe') -PathType Leaf) { '1' } else { '4' }
        $Choice = Read-Host (Get-PortableText 'portable-menu.default' 'Choose an option [{0}]' @($Default))
        if ($null -eq $Choice -or $Choice.Trim() -eq '0') { return }
        $Selected = if ($Choice.Trim()) { $Choice.Trim() } else { $Default }
        $Arguments = switch ($Selected) {
            '1' { @('start-portable.ps1', '-NoPause') }
            '2' { 'upgrade-dsh.ps1' }
            '3' { 'package-portable.ps1' }
            '4' { 'deploy-portable.ps1' }
            '5' { @('start-portable.ps1', '-CheckOnly') }
        }
        if (!$Arguments) { Write-Warning (Get-PortableText 'portable-menu.9' 'Choose an option from the menu.'); continue }
        $Command = @($Arguments)
        $Command[0] = Join-Path $PSScriptRoot $Command[0]
        & $PowerShell -NoLogo -NoProfile -ExecutionPolicy Bypass -File @Command
        if ($LASTEXITCODE -ne 0) { Write-Warning (Get-PortableText 'portable-menu.10' 'Operation exited with code {0}.' @(($LASTEXITCODE))) }
    }
} finally { Pop-Location }
