# Keep legacy flat script distributions usable alongside installed tooling.
function Get-PortableMenuCommand {
    "@echo off`r`ncall `"%~dp0portable-tools\portable.cmd`"`r`nexit /b %ERRORLEVEL%`r`n"
}

function Write-PortableMenuCommand([string]$Root) {
    [IO.File]::WriteAllText((Join-Path $Root 'portable.cmd'), (Get-PortableMenuCommand), [Text.Encoding]::ASCII)
}
function Get-PortableInstallRoot([string]$ToolRoot) {
    if ([IO.Path]::GetFileName($ToolRoot) -ieq 'portable-tools') {
        return [IO.Path]::GetDirectoryName($ToolRoot)
    }
    return $ToolRoot
}

function Get-PortableToolFiles {
    @(
        'dsh.cmd', 'start.cmd', 'start-portable.ps1', 'repair-pnpm-store.ps1',
        'portable-layout.ps1', 'portable-environment.ps1', 'portable-shortcut.ps1', 'portable-presentation.ps1', 'portable-locks.cjs', 'portable-pnpm-repair.cjs',
        'upgrade-dsh.cmd', 'upgrade-dsh.ps1', 'portable-node-upgrade.ps1', 'portable-node-plan.cjs',
        'portable-upgrade-network.ps1', 'portable-proxy.ps1', 'portable-git-install.ps1', 'portable-git-download.cjs',
        'package-portable.cmd', 'package-portable.ps1', 'README-packaging.md', 'README-packaging.en.md',
        'portable.cmd', 'portable-menu.ps1', 'deploy-portable.ps1', 'portable-archives.ps1', 'portable-settings-archive.cjs', 'portable-deployment.ps1', 'portable-deploy-prompt.ps1',
        'portable-i18n.ps1', 'portable-i18n.cjs', 'locales\zh-CN.json', 'locales\zh-CN-node.json',
        'deploy-online.ps1', 'portable-manifest.ps1', 'export-portable-manifest.cjs', 'portable-extensions.cjs', 'locales\zh-CN-online.json',
        'diagnose-config.cmd', 'diagnose-config.ps1', 'Test-DshWorkspace.ps1', 'portable-integrity.ps1', 'portable-profile-integrity.cjs',
        'portable-utf8.cjs', 'portable-utf8.ps1', 'assets\project.png', 'assets\setup.png'
    )
}

function Install-PortableToolFiles([string]$Source, [string]$Stage, [switch]$BackupFlatTools) {
    # This function is only used on an exclusively owned deployment staging tree.
    # An archive's previous tool folder may contain extra files. Preserve them
    # under backup before copying the current tools.
    $Target = Join-Path $Stage 'portable-tools'
    $Previous = Join-Path $Stage ('backup\tools-previous-' + [Guid]::NewGuid().ToString('N'))
    if ([IO.Directory]::Exists($Target)) {
        [void][IO.Directory]::CreateDirectory($Previous)
        [IO.Directory]::Move($Target, (Join-Path $Previous 'portable-tools'))
    }
    if ($BackupFlatTools) {
        foreach ($Relative in (@(Get-PortableToolFiles) + 'DSH Portable.exe' + 'portable-openalex.cjs')) {
            $OldFile = Join-Path $Stage $Relative
            if (![IO.File]::Exists($OldFile)) { continue }
            $BackupFile = Join-Path $Previous ('flat\' + $Relative)
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($BackupFile))
            [IO.File]::Move($OldFile, $BackupFile)
        }
    }
    foreach ($Folder in @($Source, (Join-Path $Source 'locales'), (Join-Path $Source 'assets'))) {
        $Directory = Get-Item -LiteralPath $Folder -Force
        if (!$Directory.PSIsContainer -or ($Directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw (Get-PortableText 'layout.unsafe-tool' 'Unsupported tool file path: {0}' @($Directory.FullName))
        }
    }
    foreach ($Relative in Get-PortableToolFiles) {
        $File = Get-Item -LiteralPath (Join-Path $Source $Relative) -Force
        if ($File.PSIsContainer -or ($File.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw (Get-PortableText 'layout.unsafe-tool' 'Unsupported tool file path: {0}' @($File.FullName))
        }
        $Output = Join-Path $Target $Relative
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Output))
        [IO.File]::Copy($File.FullName, $Output, $false)
    }
    [void][IO.Directory]::CreateDirectory((Join-Path $Target 'tools'))
    [IO.File]::WriteAllText((Join-Path $Target '.dsh-portable-managed'), "DSH portable tooling layout 1`n", [Text.UTF8Encoding]::new($false))
}
