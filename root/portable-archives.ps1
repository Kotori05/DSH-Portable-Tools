
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
. (Join-Path $PSScriptRoot 'portable-manifest.ps1')
$PortableSettingsArchiveHelper = Join-Path $PSScriptRoot 'portable-settings-archive.cjs'
# Archive paths are relative to the Portable root and use forward slashes.
$PortableCredentialFiles = @('.env', 'data/.env', 'data/.credentials.yaml')
# Linux launchers recreate these process-coordination locks on demand.
$PortableConfigLocks = @('config/.portable.lock', 'config/.portable-web.lock')

function Test-PortableConfigPath([string]$Name) {
    return ($Name.Equals('config', [StringComparison]::OrdinalIgnoreCase) -or
        $Name.StartsWith('config/', [StringComparison]::OrdinalIgnoreCase))
}

function Test-PortableConfigLockPath([string]$Name) {
    foreach ($LockPath in $PortableConfigLocks) {
        if ($Name.Equals($LockPath, [StringComparison]::OrdinalIgnoreCase) -or
            $Name.StartsWith("$LockPath/", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Assert-PortableWindowsArchivePath([string]$Name) {
    foreach ($Segment in $Name.Split('/')) {
        # Windows PowerShell's .NET path APIs also trim trailing NEL and NBSP.
        if (!$Segment -or $Segment -match '[\x00-\x1f<>:"|?*\\]|[. \u0085\u00a0]$' -or
            $Segment -match '^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3])\s*(?:\.|$)') {
            throw (Get-PortableText 'portable-archives.6' 'Invalid Windows ZIP path: {0}' @($Name))
        }
    }
}

function Get-PortableUnlinkedItem([string]$Path, [string]$RestoreRoot) {
    # GetFullPath can expand short names. Inspect one component at a time before resolving the full path.
    $Path = $Path.Replace('/', '\')
    $Current = [IO.Path]::GetPathRoot($Path)
    if (!$Current -or $Current.Length -le 2) {
        throw (Get-PortableText 'archive.path-absolute' 'Expected an absolute archive path: {0}' @($Path))
    }
    $Parts = $Path.Substring($Current.Length).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries)
    $Attributes = [IO.FileAttributes]::Directory
    foreach ($Part in $Parts) {
        if ($Part -in '.', '..') {
            throw (Get-PortableText 'archive.path-absolute' 'Expected an absolute archive path: {0}' @($Path))
        }
        if (!($Attributes -band [IO.FileAttributes]::Directory)) {
            throw (Get-PortableText 'archive.path-not-directory' 'Expected a directory at archive path: {0}' @($Current))
        }
        $Parent = $Current
        $Current = [IO.Path]::Combine($Parent, $Part)
        try { $Attributes = [IO.File]::GetAttributes($Current) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return }
        if ($Attributes -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Device)) {
            throw (Get-PortableText 'archive.path-linked' 'Linked or special archive path: {0}' @($Current))
        }
        if ($RestoreRoot -and $Current.Length -gt $RestoreRoot.Length) {
            # Win32 can look up an 8.3 alias. Read the actual name without retaining a directory handle.
            $NamedItem = [IO.DirectoryInfo]::new($Parent).GetFileSystemInfos($Part) | Where-Object {
                $_.Name.Equals($Part, [StringComparison]::OrdinalIgnoreCase)
            } | Select-Object -First 1
            if (!$NamedItem) {
                throw (Get-PortableText 'archive.path-collision' 'Archive paths collide: {0}' @($Current))
            }
        }
    }
    if ($Attributes -band [IO.FileAttributes]::Directory) { return [IO.DirectoryInfo]::new($Current) }
    return [IO.FileInfo]::new($Current)
}

function Test-PortableSettingsEntry([string]$Name) {
    if ($Name -in 'data/cordis.patch.yml', 'data/.cordis.patch.yml') { return $true }
    return ($Name -match '^data/profiles/([^/]+)/cordis\.patch\.yml\z' -and (Test-PortableProfileName $Matches[1]))
}

function Get-PortableSettingsPaths([string]$Root) {
    $Paths = @('data/cordis.patch.yml', 'data/.cordis.patch.yml')
    $Profiles = Get-PortableUnlinkedItem (Join-Path $Root 'data\profiles')
    if ($Profiles -is [IO.DirectoryInfo]) {
        foreach ($Profile in $Profiles.EnumerateDirectories()) {
            if (!(Test-PortableProfileName $Profile.Name)) { continue }
            $Paths += "data/profiles/$($Profile.Name)/cordis.patch.yml"
        }
    }
    foreach ($Relative in $Paths) {
        $Item = Get-PortableUnlinkedItem (Join-Path $Root $Relative.Replace('/', '\'))
        if (!$Item) { continue }
        if ($Item -isnot [IO.FileInfo]) {
            throw (Get-PortableText 'archive.settings-linked' 'Settings path is linked or is not a file: {0}' @($Relative))
        }
        $Relative
    }
}

function Invoke-PortableSettingsArchive([string]$Root, [string]$Mode, [string[]]$Paths) {
    $Node = Get-PortableUnlinkedItem (Join-Path $Root 'runtime\node\node.exe')
    if ($Node -isnot [IO.FileInfo]) {
        throw (Get-PortableText 'archive.settings-parser' 'Could not start the Portable settings parser with the installed DSH and Node.js.')
    }
    $Options = $env:NODE_OPTIONS
    $ModulePath = $env:NODE_PATH
    try {
        $env:NODE_OPTIONS = $null
        $env:NODE_PATH = $null
        $Result = & $Node.FullName $PortableSettingsArchiveHelper $Mode $Root @Paths 2>$null
        if ($LASTEXITCODE -ne 0) {
            if ($Result -in $Paths) { throw (Get-PortableText 'archive.settings-invalid' 'Could not process model or MCP settings in {0}.' @($Result)) }
            throw (Get-PortableText 'archive.settings-parser' 'Could not start the Portable settings parser with the installed DSH and Node.js.')
        }
        $Result
    } finally {
        $env:NODE_OPTIONS = $Options
        $env:NODE_PATH = $ModulePath
    }
}

function Assert-PortableCredentialSettings([string]$Root, [object[]]$Entries) {
    $Paths = @(foreach ($Entry in $Entries) {
        if (!(Test-PortableSettingsEntry $Entry.Name)) { continue }
        $Item = Get-PortableUnlinkedItem (Join-Path $Root $Entry.Name.Replace('/', '\'))
        if ($Item -isnot [IO.FileInfo]) {
            throw (Get-PortableText 'archive.settings-linked' 'Settings path is linked or is not a file: {0}' @($Entry.Name))
        }
        $Entry.Name
    })
    if ($Paths.Count) {
        $Result = Invoke-PortableSettingsArchive $Root 'prepare-restore' $Paths
        if ('legacy-openalex-disabled' -in $Result) {
            Write-Warning (Get-PortableText 'archive.openalex-disabled' 'Restored the legacy OpenAlex MCP configuration as disabled because its local server or guide is missing. Install the server and guide before enabling it.')
        }
        if ('portable-extensions-disabled' -in $Result) {
            Write-Warning (Get-PortableText 'archive.extensions-disabled' 'Restored Portable MCP extensions as disabled because their local tools or skills are missing. Install those files before enabling the extensions.')
        }
    }
}

function Get-PortableCredentialSources([string]$Root) {
    foreach ($Relative in $PortableCredentialFiles) {
        $Item = Get-PortableUnlinkedItem (Join-Path $Root $Relative.Replace('/', '\'))
        if ($Item -is [IO.FileInfo]) {
            [pscustomobject]@{ Relative = $Relative; Path = $Item.FullName; Encoded = $null }
        }
    }

    $Config = Get-PortableUnlinkedItem (Join-Path $Root 'config')
    if ($Config) {
        $PrefixLength = $Config.FullName.Length + 1
        $Directories = [Collections.Generic.Stack[string]]::new()
        $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $Directories.Push($Config.FullName)
        while ($Directories.Count) {
            $DirectoryPath = $Directories.Pop()
            $Directory = Get-PortableUnlinkedItem $DirectoryPath
            if ($Directory -isnot [IO.DirectoryInfo]) {
                throw (Get-PortableText 'archive.path-not-directory' 'Expected a directory at archive path: {0}' @($DirectoryPath))
            }
            foreach ($Item in $Directory.GetFileSystemInfos()) {
                $Relative = 'config/' + $Item.FullName.Substring($PrefixLength).Replace('\', '/')
                Assert-PortableWindowsArchivePath $Relative
                if (!$Seen.Add($Relative)) {
                    throw (Get-PortableText 'archive.path-collision' 'Archive paths collide: {0}' @($Relative))
                }
                if ($Item.Attributes -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Device)) {
                    throw (Get-PortableText 'archive.path-linked' 'Linked or special archive path: {0}' @($Item.FullName))
                }
                if ($Item -is [IO.DirectoryInfo]) {
                    if (Test-PortableConfigLockPath $Relative) {
                        throw (Get-PortableText 'archive.lock-is-directory' 'Expected a lock file at archive path: {0}' @($Relative))
                    }
                    $Directories.Push($Item.FullName)
                } elseif (!(Test-PortableConfigLockPath $Relative)) {
                    [pscustomobject]@{ Relative = $Relative; Path = $Item.FullName; Encoded = $null }
                }
            }
        }
    }
    $SettingsPaths = @(Get-PortableSettingsPaths $Root)
    if ($SettingsPaths.Count) {
        $Json = Invoke-PortableSettingsArchive $Root 'export' $SettingsPaths
        foreach ($Entry in (ConvertFrom-Json -InputObject ($Json -join "`n"))) {
            [pscustomobject]@{ Relative = $Entry.relative; Path = $null; Encoded = $Entry.encoded }
        }
    }
}

function New-PortableCredentialZip([string]$ZipPath, [object[]]$Sources) {
    if (Get-PortableUnlinkedItem $ZipPath) {
        throw (Get-PortableText 'package-portable.42' 'Refusing to overwrite existing output: {0}' @($ZipPath))
    }
    $Stream = [IO.File]::Open($ZipPath, 'CreateNew', 'ReadWrite', 'None')
    try {
        $Archive = [IO.Compression.ZipArchive]::new($Stream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($File in $Sources) {
                if ($File.Encoded) {
                    $Bytes = [Convert]::FromBase64String($File.Encoded)
                    $Entry = $Archive.CreateEntry($File.Relative, 'Optimal').Open()
                    try { $Entry.Write($Bytes, 0, $Bytes.Length) }
                    finally { $Entry.Dispose() }
                    continue
                }
                $Item = Get-PortableUnlinkedItem $File.Path
                if ($Item -isnot [IO.FileInfo]) {
                    throw (Get-PortableText 'archive.source-missing' 'Credential source is missing or is not a file: {0}' @($File.Relative))
                }
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Archive, $Item.FullName, $File.Relative, 'Optimal')
            }
        } finally { $Archive.Dispose() }
    } finally { $Stream.Dispose() }
}

function Get-PortableZipEntries($Archive, [switch]$Credentials) {
    $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $FileNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $Files = [Collections.Generic.List[object]]::new()
    foreach ($Entry in $Archive.Entries) {
        $Name = $Entry.FullName.Replace('\', '/')
        $Directory = $Name.EndsWith('/')
        if ($Directory) { $Name = $Name.Substring(0, $Name.Length - 1) }
        if (!$Name -or !$Seen.Add($Name)) { throw (Get-PortableText 'portable-archives.4' 'Empty or duplicate ZIP entry: {0}' @($Name)) }
        Assert-PortableWindowsArchivePath $Name
        $Mode = ($Entry.ExternalAttributes -shr 16) -band 0xF000
        if (($Entry.ExternalAttributes -band 0x400) -or $Mode -notin 0, 0x4000, 0x8000 -or
            ($Directory -and $Mode -eq 0x8000) -or (!$Directory -and ($Mode -eq 0x4000 -or ($Entry.ExternalAttributes -band 0x10)))) {
            throw (Get-PortableText 'portable-archives.5' 'Linked or special ZIP entry: {0}' @($Name))
        }
        $ConfigPath = Test-PortableConfigPath $Name
        $SettingsEntry = Test-PortableSettingsEntry $Name
        if (!$Credentials -and ($ConfigPath -or $Name -in $PortableCredentialFiles -or $SettingsEntry)) {
            throw (Get-PortableText 'portable-archives.10' 'Credential file found in the main ZIP: {0}' @($Name))
        }
        if ($Directory) {
            if ($Entry.Length) { throw (Get-PortableText 'portable-archives.7' 'Directory ZIP entry contains file data: {0}' @($Name)) }
            if ($Credentials -and !(($ConfigPath -and !(Test-PortableConfigLockPath $Name)) -or $Name -in 'data', 'data/profiles' -or
                (Test-PortableSettingsEntry "$Name/cordis.patch.yml"))) {
                throw (Get-PortableText 'portable-archives.8' 'Unexpected directory in credential ZIP: {0}' @($Name))
            }
            continue
        }
        if ($Credentials -and !(($ConfigPath -and $Name -ine 'config' -and !(Test-PortableConfigLockPath $Name)) -or
            $Name -in $PortableCredentialFiles -or $SettingsEntry)) {
            throw (Get-PortableText 'portable-archives.9' 'Unexpected file in credential ZIP: {0}' @($Name))
        }
        [void]$FileNames.Add($Name)
        $Files.Add([pscustomobject]@{ Name = $Name; Entry = $Entry })
    }
    $DirectoryNames = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Name in $Seen) {
        $Parent = $Name
        if ($FileNames.Contains($Name)) { $Parent = $Name.Substring(0, [Math]::Max(0, $Name.LastIndexOf('/'))) }
        while ($Parent) {
            if ($FileNames.Contains($Parent)) {
                throw (Get-PortableText 'deploy-portable.9' 'ZIP contains a file where a directory is needed: {0}' @($Parent))
            }
            if ($DirectoryNames.ContainsKey($Parent)) {
                if (!$DirectoryNames[$Parent].Equals($Parent, [StringComparison]::Ordinal)) {
                    throw (Get-PortableText 'archive.path-collision' 'Archive paths collide: {0}' @($Parent))
                }
                break
            }
            $DirectoryNames.Add($Parent, $Parent)
            $Parent = $Parent.Substring(0, [Math]::Max(0, $Parent.LastIndexOf('/')))
        }
    }
    $Files
}

function Expand-PortableCredentialEntry([string]$Root, $File) {
    Assert-PortableWindowsArchivePath $File.Name
    $RootItem = Get-PortableUnlinkedItem $Root
    if ($RootItem -isnot [IO.DirectoryInfo]) {
        throw (Get-PortableText 'archive.path-not-directory' 'Expected a directory at archive path: {0}' @($Root))
    }
    $Target = Join-Path $RootItem.FullName $File.Name.Replace('/', '\')
    if (Get-PortableUnlinkedItem $Target -RestoreRoot $RootItem.FullName) {
        throw (Get-PortableText 'archive.path-collision' 'Archive paths collide: {0}' @($File.Name))
    }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target))
    if (Get-PortableUnlinkedItem $Target -RestoreRoot $RootItem.FullName) {
        throw (Get-PortableText 'archive.path-collision' 'Archive paths collide: {0}' @($File.Name))
    }
    [IO.Compression.ZipFileExtensions]::ExtractToFile($File.Entry, $Target, $false)
}
