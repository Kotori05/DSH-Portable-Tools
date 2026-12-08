
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
# Archive paths are relative to the Portable root and use forward slashes.
$PortableCredentialFiles = @('.env', 'data/.env', 'data/.credentials.yaml', 'config/npmrc')
# Accept the legacy credential entry only when reading old archives.
$AcceptedCredentialFiles = $PortableCredentialFiles + 'config/openalex.key'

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
        [pscustomobject]@{ Relative = $Relative; Path = $File }
    }
}

function New-PortableCredentialZip([string]$ZipPath, [object[]]$Sources) {
    $Stream = [IO.File]::Open($ZipPath, 'CreateNew', 'ReadWrite', 'None')
    try {
        $Archive = [IO.Compression.ZipArchive]::new($Stream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($File in $Sources) {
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
            if ($Credentials -and $Name -notin 'data', 'config') { throw (Get-PortableText 'portable-archives.8' 'Unexpected directory in credential ZIP: {0}' @(($Name))) }
            continue
        }
        if ($Credentials -and $Name -notin $AcceptedCredentialFiles) { throw (Get-PortableText 'portable-archives.9' 'Unexpected file in credential ZIP: {0}' @(($Name))) }
        if (!$Credentials -and $Name -in $AcceptedCredentialFiles) { throw (Get-PortableText 'portable-archives.10' 'Credential file found in the main ZIP: {0}' @(($Name))) }
        [pscustomobject]@{ Name = $Name; Entry = $Entry }
    }
}
