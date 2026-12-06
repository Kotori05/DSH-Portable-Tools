# Deploy a Portable ZIP to a new directory. No installed Node or 7-Zip is needed.
[CmdletBinding()]
param(
    [string]$PackagePath,
    [string]$CredentialPath,
    [string]$Destination,
    [switch]$NonInteractive
)
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')


$ErrorActionPreference = 'Stop'
$MainZip = $null
$CredentialZip = $null
$Stage = $null
$ExitCode = 0
try {
    . (Join-Path $PSScriptRoot 'portable-archives.ps1')
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if ($NonInteractive -and (!$PackagePath -or !$Destination)) { throw (Get-PortableText 'deploy-portable.1' 'Specify -PackagePath and -Destination for noninteractive deployment.') }
    if (!$PackagePath) { $PackagePath = ([string](Read-Host (Get-PortableText 'deploy-portable.2' 'Path to the Clean or Plugins ZIP'))).Trim().Trim('"') }
    if (!$PackagePath) { return }
    if (!$CredentialPath -and !$NonInteractive) {
        $CredentialPath = ([string](Read-Host (Get-PortableText 'deploy-portable.3' 'Path to the matching credentials ZIP (Enter to skip)'))).Trim().Trim('"')
    }
    if (!$Destination) { $Destination = ([string](Read-Host (Get-PortableText 'deploy-portable.4' 'Path to the new deployment directory'))).Trim().Trim('"') }
    if (!$Destination) { return }

    $Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination).TrimEnd('\', '/')
    $Parent = [IO.Path]::GetDirectoryName($Output)
    if (!$Parent -or !(Test-Path -LiteralPath $Parent -PathType Container) -or (Test-Path -LiteralPath $Output)) {
        throw (Get-PortableText 'deploy-portable.5' 'Choose a new destination directory under an existing parent.')
    }
    $MainZip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $PackagePath).ProviderPath)
    $MainEntries = @(Get-PortableZipEntries $MainZip)
    $Names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($File in $MainEntries) { [void]$Names.Add($File.Name) }
    foreach ($Required in 'start.cmd', 'start-portable.ps1', 'dsh.cmd', 'package.json', 'runtime/node/node.exe', 'node_modules/.bin/dsh.cmd', 'node_modules/@deepseek-ai/dsh/package.json') {
        if (!$Names.Contains($Required)) { throw (Get-PortableText 'deploy-portable.6' 'Main ZIP does not contain a Portable installation: missing {0}' @(($Required))) }
    }
    $CredentialEntries = @()
    if ($CredentialPath) {
        $CredentialZip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $CredentialPath).ProviderPath)
        $CredentialEntries = @(Get-PortableZipEntries $CredentialZip -Credentials)
        if (!$CredentialEntries.Count) { throw (Get-PortableText 'deploy-portable.7' 'The credential ZIP is empty.') }
        foreach ($File in $CredentialEntries) {
            if (!$Names.Add($File.Name)) { throw (Get-PortableText 'deploy-portable.8' 'Credential ZIP would replace a main ZIP file: {0}' @(($($File.Name)))) }
        }
    }
    foreach ($Name in $Names) {
        $Directory = [IO.Path]::GetDirectoryName($Name.Replace('/', '\'))
        while ($Directory) {
            if ($Names.Contains($Directory.Replace('\', '/'))) { throw (Get-PortableText 'deploy-portable.9' 'ZIP contains a file where a directory is needed: {0}' @(($Directory))) }
            $Directory = [IO.Path]::GetDirectoryName($Directory)
        }
    }

    Write-Host (Get-PortableText 'deploy-portable.10' 'Deployment directory: {0}' @(($Output)))
    Write-Host (Get-PortableText 'deploy-portable.11' 'Files to extract: {0} runtime, {1} credential configuration.' @(($($MainEntries.Count)), ($($CredentialEntries.Count))))
    if (!$NonInteractive -and (Read-Host (Get-PortableText 'deploy-portable.12' 'Deploy now? [Y/n]')) -notin '', 'y', 'yes') { return }
    $StagePath = Join-Path $Parent ('.dsh-deploy-' + [Guid]::NewGuid().ToString('N').Substring(0, 12))
    New-Item -Path $StagePath -ItemType Directory | Out-Null
    $Stage = $StagePath
    $Count = 0
    foreach ($File in ($MainEntries + $CredentialEntries)) {
        $Target = Join-Path $Stage $File.Name.Replace('/', '\')
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target))
        [IO.Compression.ZipFileExtensions]::ExtractToFile($File.Entry, $Target, $false)
        $Count++
        if ($Count % 250 -eq 0) {
            Write-Progress -Activity (Get-PortableText 'deploy-portable.13' 'Deploying DSH Portable') -Status (Get-PortableText 'deploy-portable.14' '{0} / {1} files' @(($Count), ($($Names.Count)))) -PercentComplete ([int](100 * $Count / $Names.Count))
        }
    }
    if ($Names.Contains('portable.cmd') -and !$Names.Contains('DSH Portable.exe')) {
        $InstalledLauncher = Join-Path $PSScriptRoot 'assets\DSH Portable.exe'
        if (Test-Path -LiteralPath $InstalledLauncher -PathType Leaf) {
            [IO.File]::Copy($InstalledLauncher, (Join-Path $Stage 'DSH Portable.exe'), $false)
            [void]$Names.Add('DSH Portable.exe')
        }
    }
    [IO.Directory]::Move($Stage, $Output)
    $Stage = $null
    Write-Host (Get-PortableText 'deploy-portable.15' 'Deployed: {0}' @(($Output)))
    $EntryPoint = if ($Names.Contains('DSH Portable.exe')) { 'DSH Portable.exe' }
        elseif ($Names.Contains('portable.cmd')) { 'portable.cmd' }
        else { 'start.cmd' }
    Write-Host (Get-PortableText 'deploy-portable.16' 'Open {0} in the deployment directory to use DSH.' @(($EntryPoint)))
} catch {
    Write-Warning (Get-PortableText 'deploy-portable.17' 'Deployment failed: {0}' @(($($_.Exception.Message))))
    $ExitCode = 1
} finally {
    Write-Progress -Activity (Get-PortableText 'deploy-portable.18' 'Deploying DSH Portable') -Completed
    if ($MainZip) { $MainZip.Dispose() }
    if ($CredentialZip) { $CredentialZip.Dispose() }
    if ($Stage -and (Test-Path -LiteralPath $Stage -PathType Container)) {
        $Actual = (Resolve-Path -LiteralPath $Stage).ProviderPath
        if ($Actual -ieq $Stage -and !((Get-Item -LiteralPath $Stage -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            try { Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction Stop }
            catch { Write-Warning (Get-PortableText 'deploy-portable.19' 'Could not clean the temporary deployment directory: {0}' @(($Stage))) }
        }
    }
}
exit $ExitCode
