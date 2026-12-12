# Windows PowerShell 5.1+, no Python or global Node installation required.
[CmdletBinding()]
param(
    [string]$OutputPath,
    [string]$SevenZipPath,
    [ValidateSet('Clean', 'Plugins', 'Manifest', 'Credentials')]
    [string]$Variant,
    [ValidateSet('Ask', 'Allow', 'Never')]
    [string]$SevenZipDownload = 'Ask',
    [ValidateSet('Configured', 'Direct')][string]$ProxyMode,
    [switch]$NonInteractive,
    [switch]$DryRun,
    [ValidateNotNullOrEmpty()][string]$Root
)
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')


Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ListFile = $null
$TemporaryZip = $null
$TemporaryCredentials = $null
$MetadataRoot = $null
$MetadataListFile = $null

function Read-PackChoice([string]$Prompt, [string[]]$Options, [string]$Default) {
    while ($true) {
        $Answer = (Read-Host $Prompt).Trim()
        if (!$Answer) { return $Default }
        if ($Options -contains $Answer) { return $Answer }
        Write-Host ((Get-PortableText 'package-portable.1' 'Please enter: ') + ($Options -join ' / '))
    }
}

function Assert-Unlinked([string]$Path) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw (Get-PortableText 'package-portable.2' 'Linked runtime paths are unsupported: {0}' @(($Path)))
    }
}

function Remove-PackTemporaryDirectory([string]$Path, [string]$Parent, [string]$Prefix) {
    if (!$Path -or !(Test-Path -LiteralPath $Path)) { return }
    $FullPath = [IO.Path]::GetFullPath($Path)
    $FullParent = [IO.Path]::GetFullPath($Parent).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($FullPath) -ine $FullParent -or
        [IO.Path]::GetFileName($FullPath) -notmatch ('^' + [regex]::Escape($Prefix) + '[0-9a-f]{32}$')) {
        throw (Get-PortableText 'package-portable.3' 'Refusing to clean an unexpected temporary directory: {0}' @(($FullPath)))
    }
    Remove-Item -LiteralPath $FullPath -Recurse -Force
}

function Download-PortableSevenZip($ProxySettings) {
    # Official download page -> official GitHub release. Extract the standalone
    # Extra tools with 7zr; 7zr itself cannot create ZIP files.
    $CacheParent = Join-Path $PSScriptRoot 'tools\7zip-portable'
    foreach ($Directory in @($PSScriptRoot, (Join-Path $PSScriptRoot 'tools'), $CacheParent)) {
        if (Test-Path -LiteralPath $Directory) { Assert-Unlinked $Directory }
    }
    [IO.Directory]::CreateDirectory($CacheParent) | Out-Null
    $DownloadRoot = Join-Path $CacheParent ('.download-' + [Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($DownloadRoot) | Out-Null
    $PreviousProtocol = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = $PreviousProtocol -bor [Net.SecurityProtocolType]::Tls12
        Write-Host (Get-PortableText 'package-portable.4' 'Reading https://www.7-zip.org/download.html ...')
        $Page = Invoke-PortableWebRequest $ProxySettings 'https://www.7-zip.org/download.html' 90
        $Link = [regex]::Match($Page.Content, 'https://github\.com/ip7z/7zip/releases/download/(?<version>\d+\.\d+)/7z(?<build>\d+)-extra\.7z')
        if (!$Link.Success) { throw (Get-PortableText 'package-portable.5' 'Cannot find the standalone Extra download on the official 7-Zip page.') }
        $Release = 'https://github.com/ip7z/7zip/releases/download/' + $Link.Groups['version'].Value + '/'
        $Bootstrap = Join-Path $DownloadRoot '7zr.exe'
        $Extra = Join-Path $DownloadRoot 'extra.7z'
        Invoke-PortableWebRequest $ProxySettings ($Release + '7zr.exe') 180 $Bootstrap
        Invoke-PortableWebRequest $ProxySettings $Link.Value 180 $Extra
        $Unpacked = Join-Path $DownloadRoot 'unpacked'
        & $Bootstrap x -y -bsp0 -bso0 "-o$Unpacked" $Extra
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'package-portable.6' 'Cannot extract 7-Zip Extra (exit {0}).' @(($LASTEXITCODE))) }
        # The x86 standalone executable also runs on x64 Windows.
        $DownloadedExe = Join-Path $Unpacked '7za.exe'
        if (!(Test-Path -LiteralPath $DownloadedExe -PathType Leaf)) { throw (Get-PortableText 'package-portable.7' '7za.exe is missing from 7-Zip Extra.') }
        & $DownloadedExe i *> $null
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'package-portable.8' 'Downloaded 7za.exe could not run.') }
        $Destination = Join-Path $CacheParent '7za.exe'
        if (Test-Path -LiteralPath $Destination) { throw (Get-PortableText 'package-portable.9' '7-Zip cache already exists: {0}' @(($Destination))) }
        [IO.File]::Move($DownloadedExe, $Destination)
        Write-Host (Get-PortableText 'package-portable.10' 'Downloaded portable 7-Zip: {0} (no system installation).' @(($Destination)))
        return $Destination
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $PreviousProtocol
        Remove-PackTemporaryDirectory $DownloadRoot $CacheParent '.download-'
    }
}

function Find-SevenZip {
    if ($SevenZipPath) {
        $Item = Get-Item -LiteralPath $SevenZipPath -ErrorAction Stop
        if ($Item.PSIsContainer) { throw (Get-PortableText 'package-portable.11' 'SevenZipPath must point to 7z.exe or 7zz.exe.') }
        return $Item.FullName
    }
    foreach ($Name in @('7z.exe', '7zz.exe', '7za.exe')) {
        $Command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue
        if ($Command) { return $Command.Source }
    }
    $Candidates = [Collections.Generic.List[string]]::new()
    $Candidates.Add((Join-Path $PSScriptRoot 'tools\7zip-portable\7za.exe'))
    if ($PSScriptRoot -ine $Root) { $Candidates.Add((Join-Path $Root 'tools\7zip-portable\7za.exe')) }
    foreach ($Key in @('HKLM:\SOFTWARE\7-Zip', 'HKCU:\SOFTWARE\7-Zip', 'HKLM:\SOFTWARE\WOW6432Node\7-Zip')) {
        $Registry = Get-ItemProperty -LiteralPath $Key -ErrorAction SilentlyContinue
        if ($Registry) {
            foreach ($Property in @('Path64', 'Path')) {
                if ($Registry.PSObject.Properties[$Property] -and $Registry.$Property) {
                    $Candidates.Add((Join-Path $Registry.$Property '7z.exe'))
                }
            }
        }
    }
    foreach ($Directory in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432)) {
        if ($Directory) { $Candidates.Add((Join-Path $Directory '7-Zip\7z.exe')) }
    }
    foreach ($Candidate in $Candidates) {
        if (Test-Path -LiteralPath $Candidate -PathType Leaf) { return $Candidate }
    }
    return $null
}

function Get-PluginPayload {
    # Only package code and a freshly constructed manifest. Never copy user
    # patches, .env, credentials, plugin-manager state or pnpm absolute paths.
    $ProfilesRoot = Join-Path $Root 'data\profiles'
    if (!(Test-Path -LiteralPath $ProfilesRoot -PathType Container)) {
        throw (Get-PortableText 'package-portable.12' 'No installed profiles found for the Plugins variant; choose Clean instead.')
    }
    Assert-Unlinked (Join-Path $Root 'data')
    Assert-Unlinked $ProfilesRoot
    $Trees = [Collections.Generic.List[string]]::new()
    $Metadata = [ordered]@{}
    $ProfileNames = [Collections.Generic.List[string]]::new()
    foreach ($Profile in (Get-ChildItem -LiteralPath $ProfilesRoot -Directory -Force)) {
        if ($Profile.Name.StartsWith('.')) { continue }
        if ($Profile.Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw (Get-PortableText 'package-portable.13' 'Unsupported profile name: {0}' @(($($Profile.Name)))) }
        Assert-Unlinked $Profile.FullName
        $ManifestFile = Join-Path $Profile.FullName 'package.json'
        $Modules = Join-Path $Profile.FullName 'node_modules'
        if (!(Test-Path -LiteralPath $ManifestFile -PathType Leaf) -or !(Test-Path -LiteralPath $Modules -PathType Container)) { continue }
        Assert-Unlinked $ManifestFile
        Assert-Unlinked $Modules
        $Manifest = (Read-PortableUtf8 $ManifestFile).Text | ConvertFrom-Json
        if (!$Manifest.PSObject.Properties['dsh'] -or !$Manifest.dsh.PSObject.Properties['profile'] -or
            !$Manifest.dsh.profile.PSObject.Properties['bundles']) { throw (Get-PortableText 'package-portable.14' 'Profile has no bundle list: {0}' @(($($Profile.Name)))) }
        $SafeManifest = [ordered]@{ name = 'dsh-profile-' + $Profile.Name; private = $true }
        foreach ($Field in @('dependencies', 'optionalDependencies')) {
            if (!$Manifest.PSObject.Properties[$Field]) { continue }
            $Dependencies = [ordered]@{}
            foreach ($Property in $Manifest.$Field.PSObject.Properties) {
                if ($Property.Name -notmatch '^(?:@[A-Za-z0-9_.-]+/)?[A-Za-z0-9_.-]+$') { throw (Get-PortableText 'package-portable.15' 'Unsupported plugin package name.') }
                $Spec = [string]$Property.Value
                if ($Spec -notmatch '^[A-Za-z0-9.*~^<>=| +_-]+$' -and
                    $Spec -notmatch '^github:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:#[A-Za-z0-9_./-]+)?$' -and
                    $Spec -notmatch '^https://codeload\.github\.com/[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_-][A-Za-z0-9_.-]*/tar\.gz/[0-9a-f]{40}\z') {
                    throw (Get-PortableText 'package-portable.16' 'Nonportable or unsupported plugin dependency spec: {0} (profile {1})' @(($($Property.Name)), ($($Profile.Name))))
                }
                $Dependencies[$Property.Name] = $Spec
            }
            $SafeManifest[$Field] = $Dependencies
        }
        $Bundles = @($Manifest.dsh.profile.bundles)
        foreach ($Bundle in $Bundles) {
            if ($Bundle -isnot [string] -or $Bundle -notmatch '^(?:@[A-Za-z0-9_.-]+/)?[A-Za-z0-9_.-]+$') { throw (Get-PortableText 'package-portable.17' 'Unsupported profile bundle name.') }
        }
        $SafeManifest.dsh = @{ profile = @{ bundles = $Bundles } }
        $Relative = 'data\profiles\' + $Profile.Name
        $Metadata[($Relative + '\package.json')] = ($SafeManifest | ConvertTo-Json -Depth 20) + "`n"
        $Metadata[($Relative + '\pnpm-workspace.yaml')] = "packages:`n  - .`nnodeLinker: hoisted`nautoInstallPeers: false`n"
        $LockFile = Join-Path $Profile.FullName 'pnpm-lock.yaml'
        if (Test-Path -LiteralPath $LockFile -PathType Leaf) {
            Assert-Unlinked $LockFile
            $PortableLock = & $Node $LockHelper export-profile $Profile.FullName $Root
            if ($LASTEXITCODE -eq 0) {
                $Metadata[($Relative + '\pnpm-lock.yaml')] = ($PortableLock -join "`n") + "`n"
                Write-Host (Get-PortableText 'package-portable.18' '[PNPM] Including validated lockfile for {0}.' @(($($Profile.Name))))
            } else {
                Write-Warning (Get-PortableText 'package-portable.19' '[PNPM] Profile {0} is packaged without a recovery lockfile.' @(($($Profile.Name))))
            }
        } else {
            Write-Warning (Get-PortableText 'package-portable.20' '[PNPM] Profile {0} has no lockfile for locked recovery.' @(($($Profile.Name))))
        }
        $Trees.Add($Relative + '\node_modules')
        $ProfileNames.Add($Profile.Name)
    }
    if ($Trees.Count -eq 0) { throw (Get-PortableText 'package-portable.21' 'No installed profile dependencies found; choose Clean instead.') }
    return @{ Trees = $Trees; Metadata = $Metadata; Profiles = $ProfileNames }
}

function Test-ExcludedName([string]$Name) {
    # These rules apply only inside the explicitly included runtime trees.
    # Do not exclude libraries such as credentials.js, cache/ or logs/ by name.
    return ($Name -match '(?i)^(\.git|\.svn|\.hg|\.cache|\.npmrc|npmrc|\.yarnrc(?:\.yml)?|\.netrc|_netrc|\.ssh|\.aws|\.azure|\.gnupg|\.DS_Store)$' -or
        $Name -match '(?i)^(\.env(?:\..*)?|\.credentials(?:\..*)?|credentials(?:\.(?:ya?ml|json|toml|ini|conf|txt))?|id_(?:rsa|dsa|ecdsa|ed25519)(?:\..*)?)$' -or
        $Name -match '(?i)\.(pem|key|pfx|p12|ppk|log|tmp)$')
}

function Select-PackCredentialSources([string]$CredentialOutput) {
    $Answer = Read-PackChoice (Get-PortableText 'package-portable.37' 'Export credentials and model/MCP settings to a private ZIP? [y/N]') @('y', 'n', 'yes', 'no') 'n'
    if ($Answer -notin 'y', 'yes') { return }
    $PrivateDirectory = [IO.Path]::GetFullPath((Join-Path $Root 'config')) + '\'
    if ([IO.Path]::GetFullPath($CredentialOutput).StartsWith($PrivateDirectory, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Choose a credential ZIP output outside config.'
    }
    $null = Get-PortableUnlinkedItem $CredentialOutput
    $Sources = @(Get-PortableCredentialSources $Root)
    if (!$Sources.Count) {
        Write-Host (Get-PortableText 'package-portable.38' 'No supported credential or settings files were found.')
        return
    }
    Write-Warning (Get-PortableText 'package-portable.39' 'This ZIP is unencrypted and can contain secrets, API endpoints and MCP commands. Keep it private.')
    $Sources | ForEach-Object { Write-Host "  $($_.Relative)" }
    Write-Host (Get-PortableText 'package-portable.40' 'Credential ZIP: {0}' @($CredentialOutput))
    if ((Read-Host (Get-PortableText 'package-portable.41' 'Type INCLUDE to confirm')) -cne 'INCLUDE') {
        Write-Host (Get-PortableText 'package-portable.43' 'Credential ZIP skipped.')
        return
    }
    if (Test-Path -LiteralPath $CredentialOutput) { throw (Get-PortableText 'package-portable.42' 'Refusing to overwrite existing output: {0}' @($CredentialOutput)) }
    $Sources
}

function Write-VerifiedCredentialArchive([string]$Path, [object[]]$Sources) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    New-PortableCredentialZip $Path $Sources
    $Archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $Actual = @(Get-PortableZipEntries $Archive -Credentials | ForEach-Object Name)
        if (Compare-Object @($Sources | ForEach-Object Relative) $Actual) { throw (Get-PortableText 'package-portable.68' 'Credential ZIP entries do not match the confirmed file list.') }
    } finally { $Archive.Dispose() }
}

try {
    if ($PSBoundParameters.ContainsKey('Root')) {
        $InstallDirectory = Get-Item -LiteralPath $Root -Force -ErrorAction SilentlyContinue
        if ($InstallDirectory -isnot [IO.DirectoryInfo] -or
            !(Test-Path -LiteralPath (Join-Path $InstallDirectory.FullName 'runtime\node\node.exe') -PathType Leaf) -or
            !(Test-Path -LiteralPath (Join-Path $InstallDirectory.FullName 'node_modules\@deepseek-ai\dsh\package.json') -PathType Leaf)) {
            throw (Get-PortableText 'package-portable.invalid-root' 'Root is not an existing Windows Portable DSH installation: {0}' @($Root))
        }
        $Root = $InstallDirectory.FullName
    } else {
        $Root = Get-PortableInstallRoot $PSScriptRoot
    }
    $Root = [IO.Path]::GetFullPath($Root)
    $RootPrefix = $Root.TrimEnd('\') + '\'
    . (Join-Path $PSScriptRoot 'portable-archives.ps1')
    if (!$Variant) {
        if ($NonInteractive) { throw (Get-PortableText 'package-portable.26' 'Noninteractive packaging requires -Variant Clean, Plugins, or Manifest.') }
        Write-Host ''
        Write-Host (Get-PortableText 'package-portable.27' 'Select package:')
        Write-Host (Get-PortableText 'package-portable.28' '  1. Clean (no user plugins) [default]')
        Write-Host (Get-PortableText 'package-portable.29' '  2. Plugins (installed plugins, no personal settings)')
        Write-Host (Get-PortableText 'manifest.package-option' '  3. Deployment manifest only (JSON)')
        Write-Host (Get-PortableText 'archive.credentials-option' '  4. Credentials and model/MCP settings only (private ZIP)')
        $Choice = Read-PackChoice (Get-PortableText 'manifest.package-choice' 'Enter 1, 2, 3, or 4') @('1', '2', '3', '4') '1'
        $Variant = @('Clean', 'Plugins', 'Manifest', 'Credentials')[[int]$Choice - 1]
    }
    if ($Variant -eq 'Credentials') {
        if (!$OutputPath) { $OutputPath = Join-Path $Root ("dist\DSH-$(Get-Date -Format 'yyyyMMdd-HHmmss').credentials.zip") }
        $OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
        if (!$OutputPath.EndsWith('.credentials.zip', [StringComparison]::OrdinalIgnoreCase)) {
            throw (Get-PortableText 'archive.credentials-extension' 'Credential output filename must end in .credentials.zip.')
        }
        if ($DryRun) {
            Write-Host (Get-PortableText 'archive.credentials-preview' 'Credential ZIP would be written to {0} after confirmation.' @($OutputPath))
            exit 0
        }
        if ($NonInteractive) { throw (Get-PortableText 'archive.credentials-interactive' 'Credential export requires interactive confirmation.') }
        $CredentialSources = @(Select-PackCredentialSources $OutputPath)
        if (!$CredentialSources.Count) { exit 0 }
        $OutputDirectory = [IO.Path]::GetDirectoryName($OutputPath)
        [void][IO.Directory]::CreateDirectory($OutputDirectory)
        $TemporaryCredentials = Join-Path $OutputDirectory ('.credentials-' + [Guid]::NewGuid().ToString('N') + '.zip')
        Write-VerifiedCredentialArchive $TemporaryCredentials $CredentialSources
        [IO.File]::Move($TemporaryCredentials, $OutputPath)
        $TemporaryCredentials = $null
        Write-Host (Get-PortableText 'package-portable.70' 'Created separate credential ZIP: {0}' @($OutputPath))
        exit 0
    }
    if ($Variant -eq 'Manifest') {
        . (Join-Path $PSScriptRoot 'portable-manifest.ps1')
        $Node = Join-Path $Root 'runtime\node\node.exe'
        if (!(Test-Path -LiteralPath $Node -PathType Leaf)) {
            throw (Get-PortableText 'manifest.no-node' 'Export the manifest from a deployed Portable installation.')
        }
        $Encoding = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
            $Json = & $Node (Join-Path $PSScriptRoot 'export-portable-manifest.cjs') $Root
            if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'manifest.export-failed' 'Could not export the deployment manifest.') }
        } finally { [Console]::OutputEncoding = $Encoding }
        $Manifest = ($Json -join "`n") | ConvertFrom-Json
        Assert-PortableDeploymentManifest $Manifest
        if (!$OutputPath) {
            $OutputPath = Join-Path $Root ("dist\DSH-$($Manifest.dshVersion)-$(Get-Date -Format 'yyyyMMdd-HHmmss')-deploy.json")
        }
        $OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
        if ([IO.Path]::GetExtension($OutputPath) -ine '.json') {
            throw (Get-PortableText 'manifest.extension' 'Manifest output filename must end in .json.')
        }
        if ($DryRun) {
            Write-Host (Get-PortableText 'manifest.preview' 'Manifest for DSH {0} and {1} Profiles would be written to {2}.' @($Manifest.dshVersion, $Manifest.profiles.Count, $OutputPath))
            exit 0
        }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($OutputPath))
        $TemporaryManifest = Join-Path ([IO.Path]::GetDirectoryName($OutputPath)) ('.manifest-' + [Guid]::NewGuid().ToString('N') + '.json')
        $Stream = [IO.File]::Open($TemporaryManifest, 'CreateNew', 'Write', 'None')
        try {
            try {
                $Bytes = [Text.Encoding]::UTF8.GetBytes(($Json -join "`n") + "`n")
                $Stream.Write($Bytes, 0, $Bytes.Length)
            } finally { $Stream.Dispose() }
            [IO.File]::Move($TemporaryManifest, $OutputPath)
        } finally {
            if ([IO.File]::Exists($TemporaryManifest)) { [IO.File]::Delete($TemporaryManifest) }
        }
        Write-Host (Get-PortableText 'manifest.created' 'Created deployment manifest: {0}' @($OutputPath))
        exit 0
    }
    $VariantTag = $Variant.ToLowerInvariant()
    # Walk only explicitly approved runtime trees and files.
    $ToolFiles = @(Get-PortableToolFiles)
    $ToolArchiveFiles = @($ToolFiles | ForEach-Object { 'portable-tools\' + $_ })
    $RequiredFiles = @('package.json')
    foreach ($Relative in $ToolFiles) {
        Assert-Unlinked (Join-Path $PSScriptRoot $Relative)
    }
    $RequiredRuntime = @(
        'runtime\node\node.exe', 'runtime\node\npm.cmd',
        'runtime\node\node_modules\npm\bin\npm-cli.js',
        'node_modules\.bin\dsh.cmd', 'node_modules\.bin\pnpm.cmd',
        'node_modules\@deepseek-ai\dsh\package.json',
        'node_modules\@deepseek-ai\dsh\lib\bin.js'
    )
    $Node = Join-Path $Root 'runtime\node\node.exe'
    $LockHelper = Join-Path $PSScriptRoot 'portable-locks.cjs'
    foreach ($Ancestor in @($Root, (Join-Path $Root 'runtime'))) {
        if ((Get-Item -LiteralPath $Ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw (Get-PortableText 'package-portable.31' 'Linked runtime ancestors are unsupported: {0}' @(($Ancestor)))
        }
    }
    foreach ($Relative in ($RequiredFiles + $RequiredRuntime)) {
        if (!(Test-Path -LiteralPath (Join-Path $Root $Relative) -PathType Leaf)) {
            throw (Get-PortableText 'package-portable.32' 'Required portable file is missing: {0}' @(($Relative)))
        }
    }
    $Version = ((Read-PortableUtf8 (Join-Path $Root 'node_modules\@deepseek-ai\dsh\package.json')).Text | ConvertFrom-Json).version
    if ($Version -notmatch '^[0-9A-Za-z.+-]+$') { throw (Get-PortableText 'package-portable.33' 'Invalid DSH version for output filename.') }
    if (!$OutputPath) {
        $OutputPath = Join-Path $Root ("dist\DeepSeekHarness-portable-$Version-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$VariantTag.zip")
    }
    $OutputPath = [IO.Path]::GetFullPath($OutputPath)
    if ([IO.Path]::GetExtension($OutputPath) -ine '.zip') { throw (Get-PortableText 'package-portable.34' 'OutputPath must end in .zip.') }
    $OutputName = [IO.Path]::GetFileName($OutputPath)
    if ($OutputName -notmatch ('(?:^|-)' + [regex]::Escape($Version) + '(?:-|\.)') -or
        !$OutputName.EndsWith("-$VariantTag.zip", [StringComparison]::OrdinalIgnoreCase)) {
        throw (Get-PortableText 'package-portable.35' 'Output filename must include DSH version {0} and end in -{1}.zip.' @(($Version), ($VariantTag)))
    }
    if (Test-Path -LiteralPath $OutputPath) { throw (Get-PortableText 'package-portable.36' 'Refusing to overwrite existing output: {0}' @(($OutputPath))) }
    $CredentialSources = @()
    $CredentialOutput = [IO.Path]::ChangeExtension($OutputPath, '.credentials.zip')
    if (!$NonInteractive -and !$DryRun) {
        $CredentialSources = @(Select-PackCredentialSources $CredentialOutput)
    }
    $Trees = @('node_modules', 'runtime\node')
    $Generated = [ordered]@{}
    $PluginProfiles = @()
    if ($Variant -eq 'Plugins') {
        $Plugins = Get-PluginPayload
        $Trees += @($Plugins.Trees)
        $Generated = $Plugins.Metadata
        $PluginProfiles = @($Plugins.Profiles)
    }
    foreach ($Tree in $Trees) {
        $TreePath = (Join-Path $Root $Tree) + '\'
        if ($OutputPath.StartsWith($TreePath, [StringComparison]::OrdinalIgnoreCase)) {
            throw (Get-PortableText 'package-portable.44' 'OutputPath cannot be inside an included runtime tree.')
        }
    }

    $SevenZip = Find-SevenZip
    if (!$SevenZip -and !$DryRun) {
        $DownloadChoice = $SevenZipDownload
        if ($DownloadChoice -eq 'Ask') {
            if ($NonInteractive) { throw (Get-PortableText 'package-portable.45' '7-Zip not found. Use -SevenZipDownload Allow, or supply -SevenZipPath.') }
            Write-Host (Get-PortableText 'package-portable.46' '7-Zip is unavailable. Download the standalone tool from the official site?')
            $Answer = Read-PackChoice (Get-PortableText 'package-portable.47' 'Download 7-Zip? [y/N]') @('y', 'n', 'yes', 'no') 'n'
            if ($Answer -in @('y', 'yes')) { $DownloadChoice = 'Allow' } else { $DownloadChoice = 'Never' }
        }
        if ($DownloadChoice -ne 'Allow') { throw (Get-PortableText 'package-portable.48' '7-Zip download declined. Install 7-Zip or supply -SevenZipPath.') }
        . (Join-Path $PSScriptRoot 'portable-proxy.ps1')
        $ProxyMode = Select-PortableProxyMode $ProxyMode -NonInteractive:$NonInteractive
        $SevenZip = Download-PortableSevenZip (Get-PortableProxySettings $ProxyMode)
    }
    $Files = [Collections.Generic.List[string]]::new()
    $Queue = [Collections.Generic.Stack[IO.FileSystemInfo]]::new()
    foreach ($Relative in $RequiredFiles) { $Queue.Push((Get-Item -LiteralPath (Join-Path $Root $Relative) -Force)) }
    # A lockfile is useful for upgrades, but is not needed by the runtime.
    if (Test-Path -LiteralPath (Join-Path $Root 'package-lock.json')) {
        $Queue.Push((Get-Item -LiteralPath (Join-Path $Root 'package-lock.json') -Force))
    }
    foreach ($Tree in $Trees) { $Queue.Push((Get-Item -LiteralPath (Join-Path $Root $Tree) -Force)) }
    [long]$TotalBytes = 0
    $ExcludedCount = 0
    Write-Host (Get-PortableText 'package-portable.49' 'Collecting portable runtime files...')
    while ($Queue.Count -gt 0) {
        $Item = $Queue.Pop()
        if (Test-ExcludedName $Item.Name) { $ExcludedCount++; continue }
        if ($Item.Name -in @('.modules.yaml', '.pnpm-workspace-state-v1.json', '.pnpm-workspace-state.json', '.package-lock.json') -or
            $Item.FullName.EndsWith('\.pnpm\lock.yaml', [StringComparison]::OrdinalIgnoreCase)) {
            $ExcludedCount++; continue
        }
        # Never dereference junctions/symlinks: they could point into private
        # directories, and a ZIP would not preserve pnpm link semantics safely.
        if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw (Get-PortableText 'package-portable.50' 'Linked runtime files are unsupported; use a standalone dependency tree: {0}' @(($($Item.FullName))))
        }
        if ($Item.Attributes -band [IO.FileAttributes]::Directory) {
            foreach ($Child in $Item.EnumerateFileSystemInfos()) { $Queue.Push($Child) }
        } else {
            $Files.Add($Item.FullName.Substring($RootPrefix.Length))
            $TotalBytes += $Item.Length
        }
    }
    foreach ($Relative in $RequiredRuntime) {
        if (!$Files.Contains($Relative)) { throw (Get-PortableText 'package-portable.51' 'Required file excluded: {0}' @(($Relative))) }
    }
    foreach ($Relative in $Generated.Keys) {
        $Files.Add($Relative)
        $TotalBytes += [Text.Encoding]::UTF8.GetByteCount($Generated[$Relative])
    }
    $ExtraToolFiles = @('portable.cmd', 'portable-tools\.dsh-portable-managed', 'desktop.ini',
        'portable-tools\assets\project.ico', 'portable-tools\assets\setup.ico') + $ToolArchiveFiles
    foreach ($Relative in $ExtraToolFiles) { if (!$Files.Contains($Relative)) { $Files.Add($Relative) } }
    $TotalBytes += [Text.Encoding]::ASCII.GetByteCount((Get-PortableMenuCommand))
    foreach ($Relative in $ToolFiles) { $TotalBytes += (Get-Item -LiteralPath (Join-Path $PSScriptRoot $Relative)).Length }
    Write-Host (Get-PortableText 'package-portable.52' '7-Zip   : {0}' @(($SevenZip)))
    Write-Host (Get-PortableText 'package-portable.53' 'Variant : {0}' @(($VariantTag)))
    Write-Host (Get-PortableText 'package-portable.54' 'Output  : {0}' @(($OutputPath)))
    Write-Host ((Get-PortableText 'package-portable.55' 'Payload : {0:N0} files, {1:N1} MiB before compression') -f $Files.Count, ($TotalBytes / 1MB))
    Write-Host (Get-PortableText 'package-portable.56' 'Filtered: {0} runtime entries (credentials/config/cache patterns)' @(($ExcludedCount)))
    Write-Host (Get-PortableText 'package-portable.57' 'Included: launch/maintenance/package scripts, package manifests, node_modules, runtime/node')
    if ($Variant -eq 'Plugins') {
        Write-Host ((Get-PortableText 'package-portable.58' 'Plugins : profiles ') + ($PluginProfiles -join ', '))
        Write-Host (Get-PortableText 'package-portable.59' 'Included: profile node_modules, generated manifests and validated recovery locks where available')
    }
    Write-Host (Get-PortableText 'package-portable.60' 'Excluded: personal data/config/workspace*/cache/logs/backup/scripts, user patches and tools outside the allowlist')
    if (!$SevenZip) { Write-Host (Get-PortableText 'package-portable.61' '7-Zip is unavailable; dry run does not download tools.') }
    if ($DryRun) { Write-Host (Get-PortableText 'package-portable.62' 'Dry run complete; no files written.'); exit 0 }

    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($OutputPath)) | Out-Null
    $TemporaryZip = Join-Path ([IO.Path]::GetDirectoryName($OutputPath)) ('.portable-' + [Guid]::NewGuid().ToString('N') + '.zip')
    $ListFile = Join-Path ([IO.Path]::GetTempPath()) ('dsh-pack-' + [Guid]::NewGuid().ToString('N') + '.txt')
    $SourceFiles = @($Files | Where-Object { $_ -notin $ExtraToolFiles -and !$Generated.Contains($_) } | Sort-Object)
    [IO.File]::WriteAllLines($ListFile, [string[]]$SourceFiles, [Text.UTF8Encoding]::new($false))
    Push-Location -LiteralPath $Root
    try {
        # Exact file list, no wildcard interpretation or directory recursion.
        & $SevenZip a -tzip -mx=5 -mcu=on -mmt=on -scsUTF-8 -spd -r- -y -bso1 -bsp0 $TemporaryZip "@$ListFile"
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'package-portable.63' '7-Zip compression failed (exit {0}).' @(($LASTEXITCODE))) }
    } finally { Pop-Location }
    $MetadataRoot = Join-Path ([IO.Path]::GetTempPath()) ('dsh-pack-metadata-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($MetadataRoot)
    Install-PortableToolFiles $PSScriptRoot $MetadataRoot
    Write-PortableMenuCommand $MetadataRoot
    . (Join-Path $PSScriptRoot 'portable-presentation.ps1')
    Write-PortablePresentation $MetadataRoot
    (Get-Item -LiteralPath $MetadataRoot -Force).Attributes = [IO.FileAttributes]::Directory
    foreach ($Relative in $Generated.Keys) {
        $Target = Join-Path $MetadataRoot $Relative
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target))
        [IO.File]::WriteAllText($Target, $Generated[$Relative], [Text.UTF8Encoding]::new($false))
    }
    $MetadataListFile = Join-Path $MetadataRoot 'files.txt'
    [IO.File]::WriteAllLines($MetadataListFile, [string[]](@($Generated.Keys) + $ExtraToolFiles), [Text.UTF8Encoding]::new($false))
    Push-Location -LiteralPath $MetadataRoot
    try {
        & $SevenZip a -tzip -mx=5 -mcu=on -mmt=on -scsUTF-8 -spd -r- -y -bso1 -bsp0 $TemporaryZip "@$MetadataListFile"
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'package-portable.64' 'Cannot add sanitized plugin manifests (exit {0}).' @(($LASTEXITCODE))) }
    } finally { Pop-Location }
    & $SevenZip t -bso1 -bsp0 $TemporaryZip
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'package-portable.65' '7-Zip integrity check failed (exit {0}).' @(($LASTEXITCODE))) }

    # Also verify the actual archive contains exactly the allowlisted files.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Relative in $Files) { [void]$Expected.Add($Relative.Replace('\', '/')) }
    $Archive = [IO.Compression.ZipFile]::OpenRead($TemporaryZip)
    try {
        foreach ($Entry in $Archive.Entries) {
            if (!$Expected.Remove($Entry.FullName.Replace('\', '/'))) {
                throw (Get-PortableText 'package-portable.66' 'Unexpected or duplicate ZIP entry: {0}' @(($($Entry.FullName))))
            }
        }
        if ($Expected.Count -ne 0) { throw (Get-PortableText 'package-portable.67' 'ZIP is missing {0} expected files.' @(($($Expected.Count)))) }
    } finally { $Archive.Dispose() }
    if ($CredentialSources.Count) {
        $TemporaryCredentials = Join-Path ([IO.Path]::GetDirectoryName($OutputPath)) ('.credentials-' + [Guid]::NewGuid().ToString('N') + '.zip')
        Write-VerifiedCredentialArchive $TemporaryCredentials $CredentialSources
    }
    # File.Move refuses to overwrite, including if another process got there first.
    [IO.File]::Move($TemporaryZip, $OutputPath)
    $TemporaryZip = $null
    Write-Host ((Get-PortableText 'package-portable.69' 'Created : {0} ({1:N1} MiB)') -f $OutputPath, ((Get-Item -LiteralPath $OutputPath).Length / 1MB))
    if ($TemporaryCredentials) {
        [IO.File]::Move($TemporaryCredentials, $CredentialOutput)
        $TemporaryCredentials = $null
        Write-Host (Get-PortableText 'package-portable.70' 'Created separate credential ZIP: {0}' @(($CredentialOutput)))
    }
    exit 0
} catch {
    [Console]::Error.WriteLine((Get-PortableText 'package-portable.71' 'Packaging failed: {0}' @(($($_.Exception.Message)))))
    exit 1
} finally {
    foreach ($TemporaryFile in @($ListFile, $TemporaryZip, $TemporaryCredentials)) {
        if ($TemporaryFile -and (Test-Path -LiteralPath $TemporaryFile -PathType Leaf)) {
            Remove-Item -LiteralPath $TemporaryFile -Force -ErrorAction SilentlyContinue
        }
    }
    if ($MetadataRoot) {
        Remove-PackTemporaryDirectory $MetadataRoot ([IO.Path]::GetTempPath()) 'dsh-pack-metadata-'
    }
}
