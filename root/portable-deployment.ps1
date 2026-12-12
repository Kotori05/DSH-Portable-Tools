# Validate the destination before staging, then check it again before publishing.
function Get-PortableDeploymentTarget([string]$Path) {
    if ($Path -notmatch '^(?:[A-Z]:[\\/]|\\\\[^\\/.?][^\\/]*\\[^\\/]+\\)' -or
        $Path.Substring(2) -match '[:*?"<>|\x00-\x1f]|[ .](?:[\\/]|$)') {
        throw (Get-PortableText 'deploy.target-path' 'Enter an absolute Windows path under an existing folder.')
    }
    $Output = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $Parent = [IO.Path]::GetDirectoryName($Output)
    $Leaf = [IO.Path]::GetFileName($Output)
    if (!$Parent -or !(Test-Path -LiteralPath $Parent -PathType Container) -or
        $Leaf -match '^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3])\s*(?:\.|$)') {
        throw (Get-PortableText 'deploy.target-path' 'Enter an absolute Windows path under an existing folder.')
    }
    for ($Ancestor = Get-Item -LiteralPath $Parent -Force; $Ancestor; $Ancestor = $Ancestor.Parent) {
        Assert-PortableDeploymentUnlinked $Ancestor
    }

    $Existing = Get-Item -LiteralPath $Output -Force -ErrorAction SilentlyContinue
    if ($Existing) {
        Assert-PortableDeploymentUnlinked $Existing
        if (!$Existing.PSIsContainer) {
            throw (Get-PortableText 'deploy.target-file' 'A file already exists at the destination: {0}' @($Output))
        }
        $Entries = @(Get-ChildItem -LiteralPath $Output -Force)
        if ($Entries.Count) {
            $Tools = $Entries | Where-Object { $_.Name -ieq 'portable-tools' -and $_.PSIsContainer }
            foreach ($Entry in $Entries) { Assert-PortableDeploymentUnlinked $Entry }
            $Marker = if ($Tools) { Get-Item -LiteralPath (Join-Path $Tools.FullName '.dsh-portable-managed') -Force -ErrorAction SilentlyContinue }
            $Unexpected = @($Entries | Where-Object {
                if ($_.PSIsContainer) { $_.Name -ine 'portable-tools' }
                else {
                    $_.Name -notin 'DSH Portable Setup.lnk', 'desktop.ini', 'portable.cmd' -and
                        ($_.Extension -notin '.zip', '.json' -or $_.Name -in 'package.json', 'package-lock.json')
                }
            })
            $RootCommand = $Entries | Where-Object { $_.Name -ieq 'portable.cmd' -and !$_.PSIsContainer }
            if (!$Marker -or $Marker.PSIsContainer -or ($Marker.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                $Unexpected.Count -or ($RootCommand -and ($RootCommand.Length -gt 1024 -or
                    [IO.File]::ReadAllText($RootCommand.FullName) -cne (Get-PortableMenuCommand)))) {
                throw (Get-PortableText 'deploy.target-occupied' 'Destination already contains an installation or other files. Choose an empty folder, the extracted tools folder, or a new folder: {0}' @($Output))
            }
        }
    }
    [pscustomobject]@{ Path = $Output; Parent = $Parent; Exists = [bool]$Existing }
}

function Install-PortableExtensions([string]$Root, [string]$ManifestPath) {
    $Node = Join-Path $Root 'runtime\node\node.exe'
    $Helper = Join-Path $PSScriptRoot 'portable-extensions.cjs'
    $ManifestFile = (Resolve-Path -LiteralPath $ManifestPath).ProviderPath
    $Options, $ModulePath = $env:NODE_OPTIONS, $env:NODE_PATH
    try {
        $env:NODE_OPTIONS = $null
        $env:NODE_PATH = $null
        $ErrorActionPreference = 'Continue'
        & $Node $Helper install $Root $ManifestFile | Out-Host
        if ($LASTEXITCODE -eq 2) { Write-Warning 'One or more extensions need attention. Run the configuration check for details.' }
        elseif ($LASTEXITCODE -ne 0) { throw 'Could not validate or restore the Portable extensions manifest.' }
    } finally {
        $env:NODE_OPTIONS = $Options
        $env:NODE_PATH = $ModulePath
    }
}

function Assert-PortableDeploymentUnlinked($Item) {
    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw (Get-PortableText 'deploy.target-linked' 'Deployment paths cannot use symbolic links or junctions: {0}' @($Item.FullName))
    }
}

function Publish-PortableDeployment([string]$Stage, $Target) {
    $Current = Get-PortableDeploymentTarget $Target.Path
    if (!$Target.Exists) {
        # Move refuses to replace a directory created during staging.
        [IO.Directory]::Move($Stage, $Target.Path)
        return
    }
    if (!$Current.Exists) {
        throw (Get-PortableText 'deploy.target-changed' 'The destination changed during deployment: {0}' @($Target.Path))
    }
    $Staged = @(Get-ChildItem -LiteralPath $Stage -Force | Sort-Object Name)
    $Pending = @(foreach ($Entry in $Staged) {
        $Path = Join-Path $Target.Path $Entry.Name
        if (Test-Path -LiteralPath $Path) {
            # Preserve the running tools and the already extracted shortcuts and icon metadata.
            if ($Entry.Name -in 'portable-tools', 'DSH Portable Setup.lnk', 'desktop.ini', 'portable.cmd' -and
                (Get-Item -LiteralPath $Path -Force).PSIsContainer -eq $Entry.PSIsContainer) { continue }
            throw (Get-PortableText 'deploy.target-conflict' 'Deployment would overwrite an existing file or folder: {0}' @($Path))
        }
        $Entry
    })
    $Moved = [Collections.Generic.List[IO.FileSystemInfo]]::new()
    try {
        foreach ($Entry in $Pending) {
            $Path = Join-Path $Target.Path $Entry.Name
            if ($Entry.PSIsContainer) { [IO.Directory]::Move($Entry.FullName, $Path) }
            else { [IO.File]::Move($Entry.FullName, $Path) }
            $Moved.Add($Entry)
        }
    } catch {
        for ($Index = $Moved.Count - 1; $Index -ge 0; $Index--) {
            $Entry = $Moved[$Index]
            $Path = Join-Path $Target.Path $Entry.Name
            try {
                if ($Entry.PSIsContainer) { [IO.Directory]::Move($Path, $Entry.FullName) }
                else { [IO.File]::Move($Path, $Entry.FullName) }
            } catch { Write-Warning (Get-PortableText 'deploy.rollback-failed' 'Could not roll back this deployed path: {0}' @($Path)) }
        }
        throw
    }
}
