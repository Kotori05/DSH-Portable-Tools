
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
# Windows PowerShell 5.1. Run each operation in its own process.
$ErrorActionPreference = 'Stop'
$PowerShell = Join-Path $PSHOME 'powershell.exe'
$Root = Get-PortableInstallRoot $PSScriptRoot
function Show-PortableWelcome {
    if ($env:DSH_PORTABLE_NO_SPLASH -eq '1' -or ![Environment]::UserInteractive -or [Console]::IsInputRedirected) { return }
    $ImagePath = Join-Path $PSScriptRoot 'assets\project.png'
    if (!(Test-Path -LiteralPath $ImagePath -PathType Leaf)) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $Image = [Drawing.Image]::FromFile($ImagePath)
        $Form = [Windows.Forms.Form]::new()
        $Picture = [Windows.Forms.PictureBox]::new()
        $Timer = [Windows.Forms.Timer]::new()
        try {
            $Form.Text = Get-PortableText 'portable-menu.welcome' 'DeepSeek Harness Portable Tools'
            $Form.FormBorderStyle = [Windows.Forms.FormBorderStyle]::FixedToolWindow
            $Form.StartPosition = [Windows.Forms.FormStartPosition]::CenterScreen
            $Form.ClientSize = [Drawing.Size]::new(330, 370)
            $Form.TopMost = $true
            $Picture.Dock = [Windows.Forms.DockStyle]::Fill
            $Picture.SizeMode = [Windows.Forms.PictureBoxSizeMode]::Zoom
            $Picture.Image = $Image
            [void]$Form.Controls.Add($Picture)
            $Timer.Interval = 1200
            $Timer.add_Tick({ $Timer.Stop(); $Form.Close() })
            $Timer.Start()
            [void]$Form.ShowDialog()
        } finally {
            $Timer.Dispose(); $Picture.Dispose(); $Form.Dispose(); $Image.Dispose()
        }
    } catch { Write-Verbose "Welcome image unavailable: $($_.Exception.Message)" }
}
# Some ZIP extractors discard Windows attributes. Restore them for our folder icon.
$DesktopIni = Join-Path $Root 'desktop.ini'
$FolderIcon = Join-Path $PSScriptRoot 'assets\project.ico'
if (Test-Path -LiteralPath $FolderIcon -PathType Leaf) {
    try {
        $Ini = Get-Item -LiteralPath $DesktopIni -Force
        $Folder = Get-Item -LiteralPath $Root -Force
        $IconSetting = 'IconResource=portable-tools\assets\project.ico,0'
        if (!$Ini.PSIsContainer -and !(($Ini.Attributes -bor $Folder.Attributes) -band [IO.FileAttributes]::ReparsePoint) -and
            [IO.File]::ReadAllLines($Ini.FullName) -contains $IconSetting) {
            $Ini.Attributes = $Ini.Attributes -bor [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System
            $Folder.Attributes = $Folder.Attributes -bor [IO.FileAttributes]::ReadOnly
        }
    } catch { Write-Verbose "Folder icon attributes could not be applied: $($_.Exception.Message)" }
}
Show-PortableWelcome
Push-Location -LiteralPath $Root
try {
    $PackagePath = Join-Path $Root 'node_modules\@deepseek-ai\dsh\package.json'
    $NodePath = Join-Path $Root 'runtime\node\node.exe'
    if (!(Test-Path -LiteralPath $PackagePath -PathType Leaf) -or !(Test-Path -LiteralPath $NodePath -PathType Leaf)) {
        Write-Host (Get-PortableText 'portable-menu.welcome' 'DeepSeek Harness Portable Tools') -ForegroundColor Cyan
        & $PowerShell -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'deploy-portable.ps1')
        exit $LASTEXITCODE
    }
    while ($true) {
        Write-Host (Get-PortableText 'portable-menu.1' '
DeepSeek Harness Portable')
        Write-Host (Get-PortableText 'portable-menu.2' '  1. Start DSH Web')
        Write-Host (Get-PortableText 'portable-menu.3' '  2. Update DSH or Profile plugins')
        Write-Host (Get-PortableText 'portable-menu.4' '  3. Package DSH Portable')
        Write-Host (Get-PortableText 'portable-menu.5' '  4. Deploy from ZIP, a DSH version, or a manifest')
        Write-Host (Get-PortableText 'portable-menu.6' '  5. Check startup requirements')
        Write-Host (Get-PortableText 'integrity.menu.entry' '  6. Diagnose and restore configuration')
        Write-Host (Get-PortableText 'layout.repair-menu' '  7. Repair Web Profile dependencies')
        Write-Host (Get-PortableText 'portable-menu.7' '  0. Exit')
        $Default = if (Test-Path -LiteralPath (Join-Path $Root 'runtime\node\node.exe') -PathType Leaf) { '1' } else { '4' }
        $Choice = Read-Host (Get-PortableText 'portable-menu.default' 'Choose an option [{0}]' @($Default))
        if ($null -eq $Choice -or $Choice.Trim() -eq '0') { return }
        $Selected = if ($Choice.Trim()) { $Choice.Trim() } else { $Default }
        $Arguments = switch ($Selected) {
            '1' { @('start-portable.ps1', '-NoPause') }
            '2' { 'upgrade-dsh.ps1' }
            '3' { 'package-portable.ps1' }
            '4' { 'deploy-portable.ps1' }
            '5' { @('start-portable.ps1', '-CheckOnly') }
            '6' { 'diagnose-config.ps1' }
            '7' { @('repair-pnpm-store.ps1', '-Mode', 'Update') }
        }
        if (!$Arguments) { Write-Warning (Get-PortableText 'portable-menu.9' 'Choose an option from the menu.'); continue }
        $Command = @($Arguments)
        $Command[0] = Join-Path $PSScriptRoot $Command[0]
        & $PowerShell -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File @Command
        if ($LASTEXITCODE -ne 0) { Write-Warning (Get-PortableText 'portable-menu.10' 'Operation exited with code {0}.' @(($LASTEXITCODE))) }
    }
} finally { Pop-Location }
