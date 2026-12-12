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
        if ($Entries | Where-Object { $_.FullName.EndsWith('.lnk') }) { throw 'The ZIP must create the shortcut after extraction.' }
        foreach ($Name in @('DeepSeekHarness/desktop.ini', 'DeepSeekHarness/portable.cmd',
            'DeepSeekHarness/portable-tools/portable.cmd', 'DeepSeekHarness/portable-tools/portable-menu.ps1',
            'DeepSeekHarness/portable-tools/assets/project.png', 'DeepSeekHarness/portable-tools/assets/project.ico',
            'DeepSeekHarness/portable-tools/assets/setup.ico', 'DeepSeekHarness/portable-tools/locales/zh-CN.json',
            'DeepSeekHarness/portable-tools/Test-DshWorkspace.ps1', 'DeepSeekHarness/portable-tools/portable-extensions.cjs',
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
    } finally { $Archive.Dispose() }

    $Extracted = Join-Path $Run 'repacked'
    [void][IO.Directory]::CreateDirectory($Extracted)
    [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Extracted)
    $OriginalRoot = Join-Path $Extracted 'DeepSeekHarness'
    $MovedRoot = Join-Path $Run 'moved installation\DeepSeekHarness'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $MovedRoot))
    Push-Location -LiteralPath $Run
    $PreviousSplash = $env:DSH_PORTABLE_NO_SPLASH
    $Shell = New-Object -ComObject WScript.Shell
    try {
        $env:DSH_PORTABLE_NO_SPLASH = '1'
        $PausePrompt = ('x' | & $env:ComSpec /d /c pause | Out-String).Trim()
        foreach ($InstallRoot in $OriginalRoot, $MovedRoot) {
            if ($InstallRoot -eq $MovedRoot) { [IO.Directory]::Move($OriginalRoot, $MovedRoot) }
            $Output = @('0', 'x') | & (Join-Path $InstallRoot 'portable.cmd') 2>&1 | Out-String
            if ($LASTEXITCODE -or $Output -notmatch 'Deploy a Portable ZIP' -or !$Output.Contains($PausePrompt)) {
                throw "The root CMD did not enter its deployment menu and pause before exit: $Output"
            }
            $Shortcut = Join-Path $InstallRoot 'DSH Portable Setup.lnk'
            if (!(Test-Path -LiteralPath $Shortcut -PathType Leaf)) { throw "The setup shortcut was not created: $Output" }
            $Link = $Shell.CreateShortcut($Shortcut)
            try {
                if ($Link.TargetPath -ine (Join-Path $InstallRoot 'portable-tools\portable.cmd') -or $Link.WorkingDirectory -ine $InstallRoot) {
                    throw "The setup shortcut still points elsewhere: $($Link.TargetPath)`n$Output"
                }
                $ExpectedIcon = (Join-Path $InstallRoot 'portable-tools\assets\setup.ico') + ',0'
                if ($Link.IconLocation -ine $ExpectedIcon) { throw "The setup shortcut icon is incorrect: $($Link.IconLocation)" }
            } finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Link) }
        }
        $Failure = @('9', 'x') | & (Join-Path $MovedRoot 'portable.cmd') 2>&1 | Out-String
        if ($LASTEXITCODE -ne 1 -or !$Failure.Contains($PausePrompt)) { throw "The CMD failed to pause and preserve its error code: $Failure" }
    } finally {
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Shell)
        $env:DSH_PORTABLE_NO_SPLASH = $PreviousSplash
        Pop-Location
    }
    Write-Host "Portable ZIP test passed: $Zip"
} finally {
    if (Test-Path -LiteralPath $Run) { Remove-Item -LiteralPath $Run -Force -Recurse }
}
# The invalid-menu test intentionally leaves a native command exit code of 1.
exit 0
