# Create a shortcut at the final extraction or installation path.
$ErrorActionPreference = 'Stop'
$InstallRoot = [IO.Directory]::GetParent($PSScriptRoot).FullName
$ShortcutPath = Join-Path $InstallRoot 'DSH Portable Setup.lnk'
$MenuCommand = Join-Path $PSScriptRoot 'portable.cmd'
$IconPath = Join-Path $PSScriptRoot 'assets\setup.ico'
if (!(Test-Path -LiteralPath $MenuCommand -PathType Leaf)) { return }

$TemporaryLink = Join-Path $InstallRoot ('.dsh-shortcut-' + [guid]::NewGuid().ToString('N') + '.lnk')
$Shell = $null
try {
    if (!(Test-Path -LiteralPath $IconPath -PathType Leaf)) {
        . (Join-Path $PSScriptRoot 'portable-presentation.ps1')
        Write-PortableIcon (Join-Path $PSScriptRoot 'assets\setup.png') $IconPath
    }
    $Shell = New-Object -ComObject WScript.Shell
    if (Test-Path -LiteralPath $ShortcutPath) {
        $Existing = Get-Item -LiteralPath $ShortcutPath -Force
        if ($Existing.PSIsContainer -or ($Existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The setup shortcut path is occupied by a directory or link.'
        }
        $Link = $Shell.CreateShortcut($ShortcutPath)
        try {
            if ($Link.TargetPath -ieq $MenuCommand -and $Link.WorkingDirectory -ieq $InstallRoot -and
                $Link.IconLocation -ieq ($IconPath + ',0') -and !$Link.Arguments) { return }
        } finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Link) }
    }

    $Link = $Shell.CreateShortcut($TemporaryLink)
    try {
        $Link.TargetPath = $MenuCommand
        $Link.WorkingDirectory = $InstallRoot
        $Link.IconLocation = $IconPath + ',0'
        $Link.Description = 'Open the DSH portable tools menu'
        $Link.Save()
    } finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Link) }
    if ([IO.File]::Exists($ShortcutPath)) {
        [IO.File]::Replace($TemporaryLink, $ShortcutPath, [NullString]::Value)
    } else {
        [IO.File]::Move($TemporaryLink, $ShortcutPath)
    }
} catch {
    Write-Warning ('Could not update the setup shortcut. Use portable.cmd to open the menu. ' + $_.Exception.Message)
} finally {
    if ($Shell) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Shell) }
    if ([IO.File]::Exists($TemporaryLink)) { [IO.File]::Delete($TemporaryLink) }
}
