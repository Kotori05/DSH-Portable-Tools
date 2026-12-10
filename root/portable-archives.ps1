
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
. (Join-Path $PSScriptRoot 'portable-manifest.ps1')
$PortableSettingsArchiveHelper = Join-Path $PSScriptRoot 'portable-settings-archive.cjs'
# Archive paths are relative to the Portable root and use forward slashes.
$PortableCredentialFiles = @('.env', 'data/.env', 'data/.credentials.yaml', 'config/npmrc')
# Accept the legacy credential entry only when reading old archives.
$AcceptedCredentialFiles = $PortableCredentialFiles + 'config/openalex.key'

function Test-PortableSettingsEntry([string]$Name) {
    if ($Name -in 'data/cordis.patch.yml', 'data/.cordis.patch.yml') { return $true }
    return ($Name -match '^data/profiles/([^/]+)/cordis\.patch\.yml\z' -and (Test-PortableProfileName $Matches[1]))
}

function Get-PortableSettingsPaths([string]$Root) {
    $Paths = @('data/cordis.patch.yml', 'data/.cordis.patch.yml')
    foreach ($Directory in 'data', 'data/profiles') {
        $Item = Get-Item -LiteralPath (Join-Path $Root $Directory) -Force -ErrorAction SilentlyContinue
        if ($Item -and ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw (Get-PortableText 'archive.settings-linked' 'Settings path is linked: {0}' @($Directory))
        }
    }
    $Profiles = Join-Path $Root 'data\profiles'
    if (Test-Path -LiteralPath $Profiles -PathType Container) {
        foreach ($Profile in (Get-ChildItem -LiteralPath $Profiles -Directory -Force)) {
            if (!(Test-PortableProfileName $Profile.Name)) { continue }
            if ($Profile.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw (Get-PortableText 'archive.settings-linked' 'Settings path is linked: {0}' @($Profile.FullName))
            }
            $Paths += "data/profiles/$($Profile.Name)/cordis.patch.yml"
        }
    }
    foreach ($Relative in $Paths) {
        $Item = Get-Item -LiteralPath (Join-Path $Root $Relative) -Force -ErrorAction SilentlyContinue
        if (!$Item) { continue }
        if ($Item.PSIsContainer -or ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw (Get-PortableText 'archive.settings-linked' 'Settings path is linked or is not a file: {0}' @($Relative))
        }
        $Relative
    }
}

function Invoke-PortableSettingsArchive([string]$Root, [string]$Mode, [string[]]$Paths) {
    $Node = Join-Path $Root 'runtime\node\node.exe'
    $Options = $env:NODE_OPTIONS
    $ModulePath = $env:NODE_PATH
    try {
        $env:NODE_OPTIONS = $null
        $env:NODE_PATH = $null
        $Result = & $Node $PortableSettingsArchiveHelper $Mode $Root @Paths 2>$null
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
    $Paths = @(foreach ($Entry in $Entries) { if (Test-PortableSettingsEntry $Entry.Name) { $Entry.Name } })
    if ($Paths.Count) {
        $Result = Invoke-PortableSettingsArchive $Root 'prepare-restore' $Paths
        if ($Result -eq 'legacy-openalex-disabled') {
            Write-Warning (Get-PortableText 'archive.openalex-disabled' 'Restored the legacy OpenAlex MCP configuration as disabled because its local server or guide is missing. Install the server and guide before enabling it.')
        }
    }
}

function Get-PortableCredentialSources([string]$Root) {
    foreach ($Relative in $PortableCredentialFiles) {
        $File = Join-Path $Root $Relative.Replace('/', '\')
        $Parent = [IO.Path]::GetDirectoryName($File)
        if ((Test-Path -LiteralPath $Parent) -and ((Get-Item -LiteralPath $Parent -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw (Get-PortableText 'portable-archives.1' 'Credential directory is linked: {0}' @(($Parent)))
        }
        if (!(Test-Path -LiteralPath $File -PathType Leaf)) { continue }
        $Item = Get-Item -LiteralPath $File -Force
        if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw (Get-PortableText 'portable-archives.2' 'Credential file is linked: {0}' @(($Relative))) }
        [pscustomobject]@{ Relative = $Relative; Path = $File; Encoded = $null }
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
                $Item = Get-Item -LiteralPath $File.Path -Force
                $Parent = Get-Item -LiteralPath $Item.DirectoryName -Force
                if (($Item.Attributes -bor $Parent.Attributes) -band [IO.FileAttributes]::ReparsePoint) {
                    throw (Get-PortableText 'portable-archives.3' 'Credential source became linked: {0}' @(($($File.Relative))))
                }
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Archive, $File.Path, $File.Relative, 'Optimal')
            }
        } finally { $Archive.Dispose() }
    } finally { $Stream.Dispose() }
}

function Get-PortableZipEntries($Archive, [switch]$Credentials) {
    $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Entry in $Archive.Entries) {
        $Name = $Entry.FullName.Replace('\', '/')
        $Directory = $Name.EndsWith('/')
        $Name = if ($Directory) { $Name.Substring(0, $Name.Length - 1) } else { $Name }
        if (!$Name -or !$Seen.Add($Name)) { throw (Get-PortableText 'portable-archives.4' 'Empty or duplicate ZIP entry: {0}' @(($Name))) }
        $Mode = ($Entry.ExternalAttributes -shr 16) -band 0xF000
        if (($Entry.ExternalAttributes -band 0x400) -or $Mode -notin 0, 0x4000, 0x8000) { throw (Get-PortableText 'portable-archives.5' 'Linked or special ZIP entry: {0}' @(($Name))) }
        foreach ($Segment in $Name.Split('/')) {
            if (!$Segment -or $Segment -match '[\x00-\x1f<>:"|?*]|[. ]$' -or
                $Segment -match '^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3])\s*(?:\.|$)') {
                throw (Get-PortableText 'portable-archives.6' 'Invalid Windows ZIP path: {0}' @(($Name)))
            }
        }
        if ($Directory) {
            if ($Entry.Length) { throw (Get-PortableText 'portable-archives.7' 'Directory ZIP entry contains file data: {0}' @(($Name))) }
            if ($Credentials -and $Name -notin 'data', 'config', 'data/profiles' -and
                !(Test-PortableSettingsEntry "$Name/cordis.patch.yml")) { throw (Get-PortableText 'portable-archives.8' 'Unexpected directory in credential ZIP: {0}' @(($Name))) }
            continue
        }
        $SettingsEntry = Test-PortableSettingsEntry $Name
        if ($Credentials -and $Name -notin $AcceptedCredentialFiles -and !$SettingsEntry) { throw (Get-PortableText 'portable-archives.9' 'Unexpected file in credential ZIP: {0}' @(($Name))) }
        if (!$Credentials -and ($Name -in $AcceptedCredentialFiles -or $SettingsEntry)) { throw (Get-PortableText 'portable-archives.10' 'Credential file found in the main ZIP: {0}' @(($Name))) }
        [pscustomobject]@{ Name = $Name; Entry = $Entry }
    }
}
