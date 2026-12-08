[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$NodePath,
    [Parameter(Mandatory)][string]$SevenZipPath
)
$ErrorActionPreference = 'Stop'
$ToolSource = Join-Path (Split-Path -Parent $PSScriptRoot) 'root'
. (Join-Path $ToolSource 'portable-i18n.ps1')
. (Join-Path $ToolSource 'portable-presentation.ps1')
$RealNode = (Resolve-Path -LiteralPath $NodePath).ProviderPath
$SevenZip = (Resolve-Path -LiteralPath $SevenZipPath).ProviderPath
$Run = Join-Path $PSScriptRoot ('dist\package-tools-' + [guid]::NewGuid().ToString('N').Substring(0,8))
[void][IO.Directory]::CreateDirectory($Run)
$Fixture = Join-Path $Run 'DeepSeekHarness'
$Tools = Join-Path $Fixture 'portable-tools'
function Write-SmokeFile([string]$Base, [string]$Relative, [string]$Content) {
    $Path = Join-Path $Base $Relative
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}
function Invoke-SmokePack([string]$Variant, [string]$Output, [string]$PackageTools = $Tools) {
    $Command = @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PackageTools 'package-portable.ps1'),
        '-Variant',$Variant,'-NonInteractive','-OutputPath',$Output)
    if ($Variant -ne 'Manifest') { $Command += @('-SevenZipPath',$SevenZip) }
    $OutputText = & (Join-Path $PSHOME 'powershell.exe') @Command 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "$Variant package failed (exit $LASTEXITCODE): $OutputText" }
    return $OutputText
}
try {
    Install-PortableToolFiles $ToolSource $Fixture
    Write-SmokeFile $Tools 'tools\local-cache-test.exe' 'do not redistribute'
    Write-SmokeFile $Tools 'assets\unlisted-test.png' 'do not redistribute'
    Write-SmokeFile $Fixture 'package.json' "{`"name`":`"smoke`",`"version`":`"1.0.0`"}`n"
    [void][IO.Directory]::CreateDirectory((Join-Path $Fixture 'runtime\node'))
    [IO.File]::Copy($RealNode, (Join-Path $Fixture 'runtime\node\node.exe'))
    Write-SmokeFile $Fixture 'runtime\node\npm.cmd' "@echo off`r`n"
    Write-SmokeFile $Fixture 'runtime\node\node_modules\npm\bin\npm-cli.js' "process.exit(0);`n"
    Write-SmokeFile $Fixture 'node_modules\.bin\dsh.cmd' "@echo off`r`n"
    Write-SmokeFile $Fixture 'node_modules\.bin\pnpm.cmd' "@echo off`r`n"
    Write-SmokeFile $Fixture 'node_modules\@deepseek-ai\dsh\package.json' "{`"name`":`"@deepseek-ai/dsh`",`"version`":`"1.2.3`"}`n"
    Write-SmokeFile $Fixture 'node_modules\@deepseek-ai\dsh\lib\bin.js' "process.exit(0);`n"
    Write-SmokeFile $Fixture 'data\profiles\web\package.json' '{"name":"dsh-profile-web","dependencies":{"demo-addon":"1.0.0"},"dsh":{"profile":{"bundles":["demo-addon"]}}}'
    Write-SmokeFile $Fixture 'data\profiles\web\node_modules\demo-addon\package.json' '{"name":"demo-addon","version":"1.0.0"}'
    Write-SmokeFile $Fixture 'data\profiles\web\node_modules\demo-addon\index.js' 'module.exports = true;'

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    foreach ($Variant in 'Clean','Plugins') {
        $Output = Join-Path $Run "DSH-1.2.3-$($Variant.ToLowerInvariant()).zip"
        $Log = Invoke-SmokePack $Variant $Output
        $Archive = [IO.Compression.ZipFile]::OpenRead($Output)
        try {
            $Names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($Entry in $Archive.Entries) { [void]$Names.Add($Entry.FullName.Replace('\','/')) }
            foreach ($Required in @('portable.cmd','DSH Portable Setup.lnk','desktop.ini','portable-tools/.dsh-portable-managed',
                'portable-tools/portable.cmd','portable-tools/package-portable.ps1','portable-tools/deploy-portable.ps1',
                'portable-tools/deploy-online.ps1','portable-tools/portable-shortcut.ps1','portable-tools/portable-presentation.ps1',
                'portable-tools/locales/zh-CN.json','portable-tools/assets/project.ico','portable-tools/assets/setup.ico')) {
                if (!$Names.Contains($Required)) { throw "$Variant archive is missing required deployment tool: $Required`n$Log" }
            }
            foreach ($Relative in Get-PortableToolFiles) {
                $Name = 'portable-tools/' + $Relative.Replace('\','/')
                if (!$Names.Contains($Name)) { throw "$Variant archive omitted listed deployment tool: $Name" }
            }
            if ($Names.Contains('portable-tools/tools/local-cache-test.exe') -or $Names.Contains('portable-tools/assets/unlisted-test.png')) { throw 'Unlisted tool files were included.' }
            if ($Variant -eq 'Clean' -and $Names.Contains('data/profiles/web/node_modules/demo-addon/index.js')) { throw 'Clean package unexpectedly contains installed profile code.' }
            if ($Variant -eq 'Plugins' -and !$Names.Contains('data/profiles/web/node_modules/demo-addon/index.js')) { throw 'Plugins package omitted installed profile code.' }
        } finally { $Archive.Dispose() }
        $Extract = Join-Path $Run "extracted-$Variant"
        [void][IO.Directory]::CreateDirectory($Extract)
        [IO.Compression.ZipFile]::ExtractToDirectory($Output, $Extract)
        if (!(Test-Path -LiteralPath (Join-Path $Extract 'DSH Portable Setup.lnk') -PathType Leaf)) { throw "$Variant archive did not extract its deployment shortcut." }
    }

    $ExtractedTools = Join-Path $Run 'extracted-Clean\portable-tools'
    $Deployed = Join-Path $Run 'deployed-from-bundle'
    $DeployLog = & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ExtractedTools 'deploy-portable.ps1') -NonInteractive -PackagePath (Join-Path $Run 'DSH-1.2.3-clean.zip') -Destination $Deployed 2>&1 | Out-String
    if ($LASTEXITCODE -or !(Test-Path -LiteralPath (Join-Path $Deployed 'portable-tools\package-portable.ps1') -PathType Leaf)) {
        throw "The bundled deployment tool failed to deploy its ZIP: $DeployLog"
    }
    $Repack = Join-Path $Run 'repacked-1.2.3-clean.zip'
    $null = Invoke-SmokePack 'Clean' $Repack (Join-Path $Deployed 'portable-tools')
    $Archive = [IO.Compression.ZipFile]::OpenRead($Repack)
    try {
        if (!$Archive.GetEntry('portable-tools/deploy-portable.ps1') -or !$Archive.GetEntry('DSH Portable Setup.lnk')) {
            throw 'Repacking from the extracted ZIP did not preserve the deployment tools.'
        }
    } finally { $Archive.Dispose() }

    $ManifestDirectory = Join-Path $Run 'manifest-only'
    $ManifestPath = Join-Path $ManifestDirectory 'DSH-1.2.3-deploy.json'
    $ManifestLog = Invoke-SmokePack 'Manifest' $ManifestPath
    if (!(Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { throw "Manifest-only mode did not write JSON: $ManifestLog" }
    if (@(Get-ChildItem -LiteralPath $ManifestDirectory -Force).Count -ne 1) { throw 'Manifest-only mode unexpectedly wrote another file or directory.' }
    $Manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    if ($Manifest.dshVersion -ne '1.2.3') { throw 'Manifest-only output did not contain the expected DSH version.' }
    Write-Host 'Packaging smoke test passed: Clean and Plugins ZIPs contain the full deployment tools and launcher assets; Manifest writes JSON only.'
} finally {
    if (Test-Path -LiteralPath $Run) { Remove-Item -LiteralPath $Run -Recurse -Force }
}
