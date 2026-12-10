[CmdletBinding()]
param(
    [ValidateSet('Windows')][string]$Platform = 'Windows',
    [string]$OutputPath
)
$ErrorActionPreference = 'Stop'
$Root = Join-Path (Split-Path -Parent $PSScriptRoot) 'root'
$Run = Join-Path $PSScriptRoot ('dist\test-zip-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$Zip = if ($OutputPath) {
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
} else {
    Join-Path $Run ('DSH-Portable-Tools-' + $Platform.ToLowerInvariant() + '.zip')
}
[void][IO.Directory]::CreateDirectory($Run)
try {
    & (Join-Path $PSScriptRoot 'build-release-zip.ps1') -Root $Root -OutputPath $Zip -Platform $Platform
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Archive = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $Entries = @($Archive.Entries)
        $ToolsPrefix = 'DeepSeekHarness/portable-tools/'
        if ($Entries | Where-Object { !$_.FullName.StartsWith('DeepSeekHarness/') }) { throw 'The ZIP must extract into one DeepSeekHarness directory.' }
        if ($Entries | Group-Object FullName | Where-Object { $_.Count -gt 1 }) { throw 'The ZIP contains duplicate entries.' }
        if ($Entries | Where-Object { $_.FullName -match '\.exe$' }) { throw 'The ZIP must not contain executable launchers.' }
        foreach ($Name in @('DeepSeekHarness/desktop.ini', 'DeepSeekHarness/DSH Portable Setup.lnk',
            'DeepSeekHarness/portable-tools/portable.cmd', 'DeepSeekHarness/portable-tools/portable-menu.ps1',
            'DeepSeekHarness/portable-tools/assets/project.png', 'DeepSeekHarness/portable-tools/assets/project.ico',
            'DeepSeekHarness/portable-tools/assets/setup.ico', 'DeepSeekHarness/portable-tools/locales/zh-CN.json',
            'DeepSeekHarness/portable-tools/.dsh-portable-managed')) {
            if (!$Entries.FullName.Contains($Name)) { throw "Missing archive entry $Name" }
        }
        $Marker = [IO.StreamReader]::new($Archive.GetEntry($ToolsPrefix + '.dsh-portable-managed').Open())
        try {
            if ($Marker.ReadToEnd() -cne "DSH portable tooling layout 1`n") { throw 'The Windows layout marker changed.' }
        } finally { $Marker.Dispose() }
        if ($Entries | Where-Object { $_.FullName.StartsWith($ToolsPrefix + 'linux/') }) {
            throw 'The Windows ZIP contains Linux entries.'
        }
        $RootDirectory = $Archive.GetEntry('DeepSeekHarness/')
        if (!(($RootDirectory.ExternalAttributes -band 0x14) -eq 0x14)) { throw 'The root folder is missing its Windows custom-icon attributes.' }
        $DesktopIni = $Archive.GetEntry('DeepSeekHarness/desktop.ini')
        if (!(($DesktopIni.ExternalAttributes -band 0x06) -eq 0x06)) { throw 'desktop.ini is not marked hidden and system.' }
        $Bytes = New-Object byte[] $DesktopIni.Length
        $Stream = $DesktopIni.Open()
        try { [void]$Stream.Read($Bytes, 0, $Bytes.Length) } finally { $Stream.Dispose() }
        if ([Text.Encoding]::Unicode.GetString($Bytes) -notmatch 'IconResource=portable-tools\\assets\\project\.ico,0') { throw 'Folder icon configuration is invalid.' }
        $Link = $Archive.GetEntry('DeepSeekHarness/DSH Portable Setup.lnk')
        $LinkBytes = New-Object byte[] $Link.Length
        $Stream = $Link.Open()
        try { [void]$Stream.Read($LinkBytes, 0, $LinkBytes.Length) } finally { $Stream.Dispose() }
        $Flags = [BitConverter]::ToUInt32($LinkBytes, 20)
        if (!($Flags -band 0x08)) { throw 'The shortcut has no relocatable path.' }
        $LinkAttributes = $Link.ExternalAttributes
        if ($LinkAttributes -band 0x10) { throw 'The shortcut file has a directory attribute.' }
        if ([Text.Encoding]::Unicode.GetString($LinkBytes) -match 'portable-tools\\assets\\setup\.ico') {
            throw 'The initial shortcut must not store a package-relative icon path.'
        }
    } finally { $Archive.Dispose() }

    $Extracted = Join-Path $Run 'repacked'
    [void][IO.Directory]::CreateDirectory($Extracted)
    [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Extracted)
    $OriginalRoot = Join-Path $Extracted 'DeepSeekHarness'
    $MovedRoot = Join-Path $Run 'moved\DeepSeekHarness'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $MovedRoot))
    [IO.Directory]::Move($OriginalRoot, $MovedRoot)
    $Shortcut = Join-Path $MovedRoot 'DSH Portable Setup.lnk'
    $Target = [DshPortableRelease.Shortcut]::ResolveTarget($Shortcut)
    if ($Target -ine (Join-Path $MovedRoot 'portable-tools\portable.cmd')) { throw "The relocated shortcut resolved to $Target" }
    Push-Location -LiteralPath $Run
    try {
        $env:DSH_PORTABLE_NO_SPLASH = '1'
        $PausePrompt = ('x' | & $env:ComSpec /d /c pause | Out-String).Trim()
        $Output = @('0', 'x') | & $Target 2>&1 | Out-String
        if ($LASTEXITCODE -or $Output -notmatch 'Deploy a Portable ZIP' -or !$Output.Contains($PausePrompt)) {
            throw "The CMD did not enter its deployment menu and pause before exit: $Output"
        }
        $Failure = @('9', 'x') | & $Target 2>&1 | Out-String
        if ($LASTEXITCODE -ne 1 -or !$Failure.Contains($PausePrompt)) { throw "The CMD failed to pause and preserve its error code: $Failure" }
        $TargetAfterRepair = [DshPortableRelease.Shortcut]::ResolveTarget($Shortcut)
        if ($TargetAfterRepair -ine (Join-Path $MovedRoot 'portable-tools\portable.cmd')) { throw "Icon repair made the relocated target invalid: $TargetAfterRepair" }
        $Shell = New-Object -ComObject WScript.Shell
        try {
            $ShortcutObject = $Shell.CreateShortcut($Shortcut)
            try {
                $ExpectedIcon = (Join-Path $MovedRoot 'portable-tools\assets\setup.ico') + ',0'
                if ($ShortcutObject.IconLocation -ine $ExpectedIcon) { throw "Shortcut icon was not repaired: $($ShortcutObject.IconLocation)" }
            } finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($ShortcutObject) }
        } finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Shell) }
    } finally {
        Remove-Item Env:\DSH_PORTABLE_NO_SPLASH
        Pop-Location
    }
    Write-Host "Portable ZIP test passed: $Zip"
} finally {
    if (Test-Path -LiteralPath $Run) { Remove-Item -LiteralPath $Run -Force -Recurse }
}
# The invalid-menu test intentionally leaves a native command exit code of 1.
exit 0
