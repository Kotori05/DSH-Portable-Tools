[CmdletBinding()]
param(
    [string]$Root = (Join-Path (Split-Path -Parent $PSScriptRoot) 'root'),
    [string]$OutputPath,
    [string]$FolderName = 'DeepSeekHarness',
    [ValidateSet('Windows')][string]$Platform = 'Windows'
)
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path -LiteralPath $Root).ProviderPath
if ($FolderName -notmatch '\A[A-Za-z0-9][A-Za-z0-9 _.-]*\z' -or $FolderName.EndsWith('.') -or $FolderName.EndsWith(' ')) { throw 'Invalid folder name.' }
$ToolsFolderName = 'portable-tools'
if (!$PSBoundParameters.ContainsKey('OutputPath')) {
    $OutputPath = Join-Path (Split-Path -Parent $PSScriptRoot) ('dist\DSH-Portable-Tools-' + $Platform.ToLowerInvariant() + '.zip')
}
$OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$OutputDirectory = [IO.Path]::GetDirectoryName($OutputPath)
if (Test-Path -LiteralPath $OutputPath) { throw "Release already exists. Choose a new -OutputPath: $OutputPath" }
[void][IO.Directory]::CreateDirectory($OutputDirectory)
$BuildRoot = Join-Path $OutputDirectory ('.dsh-release-' + [guid]::NewGuid().ToString('N'))
$StageRoot = Join-Path $BuildRoot $FolderName
$ToolsRoot = Join-Path $StageRoot $ToolsFolderName
$TemporaryZip = $OutputPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
. (Join-Path $Root 'portable-layout.ps1')
. (Join-Path $Root 'portable-presentation.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
function Assert-LocalSource([string]$SourceRoot, [string]$Relative) {
    $Path = $SourceRoot
    foreach ($Segment in $Relative.Split('\')) {
        $Path = Join-Path $Path $Segment
        $Item = Get-Item -LiteralPath $Path -Force
        if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked payload source: $Path" }
    }
    if ($Item.PSIsContainer) { throw "Expected a file: $Path" }
    return $Item
}
try {
    [void][IO.Directory]::CreateDirectory($ToolsRoot)
    foreach ($Relative in Get-PortableToolFiles) {
        $Source = Assert-LocalSource $Root $Relative
        $Destination = Join-Path $ToolsRoot $Relative
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Destination))
        [IO.File]::Copy($Source.FullName, $Destination, $false)
    }
    [void][IO.Directory]::CreateDirectory((Join-Path $ToolsRoot 'tools'))
    $Marker = Join-Path $ToolsRoot '.dsh-portable-managed'
    [IO.File]::WriteAllText($Marker, "DSH portable tooling layout 1`n", [Text.UTF8Encoding]::new($false))

    Write-PortableMenuCommand $StageRoot
    Write-PortablePresentation $StageRoot

    $FileStream = [IO.File]::Open($TemporaryZip, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $Archive = [IO.Compression.ZipArchive]::new($FileStream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            $Prefix = $FolderName + '/'
            foreach ($Directory in @($StageRoot) + @(Get-ChildItem -LiteralPath $StageRoot -Directory -Recurse -Force | ForEach-Object { $_.FullName })) {
                $Relative = if ($Directory -eq $StageRoot) { $Prefix } else { $Prefix + $Directory.Substring($StageRoot.Length + 1).Replace('\','/') + '/' }
                $Entry = $Archive.CreateEntry($Relative)
                $Attributes = [IO.FileAttributes]::Directory
                if ((Get-Item -LiteralPath $Directory -Force).Attributes -band [IO.FileAttributes]::System) { $Attributes = $Attributes -bor [IO.FileAttributes]::System }
                if ((Get-Item -LiteralPath $Directory -Force).Attributes -band [IO.FileAttributes]::ReadOnly) { $Attributes = $Attributes -bor [IO.FileAttributes]::ReadOnly }
                $Entry.ExternalAttributes = [int]$Attributes
            }
            foreach ($File in Get-ChildItem -LiteralPath $StageRoot -File -Recurse -Force) {
                $Relative = $Prefix + $File.FullName.Substring($StageRoot.Length + 1).Replace('\','/')
                $Entry = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Archive, $File.FullName, $Relative, [IO.Compression.CompressionLevel]::Optimal)
                $DOS = 0
                if ($File.Attributes -band [IO.FileAttributes]::ReadOnly) { $DOS = $DOS -bor 1 }
                if ($File.Attributes -band [IO.FileAttributes]::Hidden) { $DOS = $DOS -bor 2 }
                if ($File.Attributes -band [IO.FileAttributes]::System) { $DOS = $DOS -bor 4 }
                $Entry.ExternalAttributes = $DOS
            }
        } finally { $Archive.Dispose() }
    } finally { $FileStream.Dispose() }
    [IO.File]::Move($TemporaryZip, $OutputPath)
    Write-Output $OutputPath
} finally {
    if ([IO.File]::Exists($TemporaryZip)) { [IO.File]::Delete($TemporaryZip) }
    if (Test-Path -LiteralPath $BuildRoot) {
        $ResolvedBuildRoot = (Resolve-Path -LiteralPath $BuildRoot).ProviderPath
        if ($ResolvedBuildRoot -ieq $BuildRoot -and [IO.Path]::GetDirectoryName($ResolvedBuildRoot) -ieq $OutputDirectory) {
            if ([IO.Directory]::Exists($StageRoot)) {
                (Get-Item -LiteralPath $StageRoot -Force).Attributes = [IO.FileAttributes]::Directory
            }
            Remove-Item -LiteralPath $ResolvedBuildRoot -Recurse -Force
        }
    }
}
