# Deploy a Portable ZIP to a new directory. No installed Node or 7-Zip is needed.
[CmdletBinding()]
param(
    [string]$PackagePath,
    [string]$Version,
    [string]$NodeVersion,
    [string]$ManifestPath,
    [string]$CredentialPath,
    [string]$Destination,
    [switch]$NonInteractive,
    [switch]$InstallCurrentTools
)
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')


$ErrorActionPreference = 'Stop'
$MainZip = $null
$CredentialZip = $null
$Stage = $null
$ExitCode = 0
try {
    if ($PackagePath -and ($Version -or $ManifestPath -or $NodeVersion)) {
        throw (Get-PortableText 'deploy.exclusive' 'Specify a main ZIP, an online version, or a deployment manifest.')
    }
    if ($NonInteractive -and !$PackagePath -and !(($Version -or $ManifestPath) -and $Destination)) {
        throw (Get-PortableText 'deploy.noninteractive' 'Noninteractive deployment requires -Destination and a source selected with -PackagePath, -Version or -ManifestPath.')
    }
    if (!$PackagePath -and !$Version -and !$ManifestPath -and !$NonInteractive) {
        Write-Host (Get-PortableText 'deploy.choose-zip' '  1. Deploy a Portable ZIP')
        Write-Host (Get-PortableText 'deploy.choose-online' '  2. Download and deploy a specific DSH version')
        Write-Host (Get-PortableText 'deploy.choose-manifest' '  3. Deploy from a configuration manifest')
        Write-Host (Get-PortableText 'deploy.choose-exit' '  0. Return')
        $Choice = ([string](Read-Host (Get-PortableText 'deploy.choose' 'Choose a deployment mode [1]'))).Trim()
        switch ($Choice) {
            { $_ -in '', '1' } {}
            '2' {
                $Version = ([string](Read-Host (Get-PortableText 'deploy.version-input' 'Exact DSH version (for example 0.2.2-rc.5)'))).Trim()
                if (!$Version) { return }
            }
            '3' {
                $ManifestPath = ([string](Read-Host (Get-PortableText 'deploy.manifest-input' 'Path to the deployment JSON manifest'))).Trim().Trim('"')
                if (!$ManifestPath) { return }
            }
            '0' { return }
            default { throw (Get-PortableText 'deploy.bad-choice' 'Choose one of the listed deployment modes.') }
        }
    }
    if ($Version -or $ManifestPath) {
        if (!$CredentialPath -and !$NonInteractive) {
            $CredentialPath = ([string](Read-Host (Get-PortableText 'deploy.credentials' 'Path to the credentials ZIP (Enter to skip)'))).Trim().Trim('"')
        }
        if (!$Destination -and !$NonInteractive) {
            $Destination = ([string](Read-Host (Get-PortableText 'deploy.destination' 'Path to the new deployment directory'))).Trim().Trim('"')
        }
        if (!$Destination) { return }
        $DeployParameters = @{ Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination) }
        if ($Version) { $DeployParameters.Version = $Version }
        if ($ManifestPath) { $DeployParameters.ManifestPath = $ManifestPath }
        if ($NodeVersion) { $DeployParameters.NodeVersion = $NodeVersion }
        if ($CredentialPath) { $DeployParameters.CredentialPath = $CredentialPath }
        $global:LASTEXITCODE = 0
        & (Join-Path $PSScriptRoot 'deploy-online.ps1') @DeployParameters
        exit $LASTEXITCODE
    }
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
    foreach ($Required in 'package.json', 'runtime/node/node.exe', 'node_modules/.bin/dsh.cmd', 'node_modules/@deepseek-ai/dsh/package.json') {
        if (!$Names.Contains($Required)) { throw (Get-PortableText 'deploy-portable.6' 'Main ZIP does not contain a Portable installation: missing {0}' @(($Required))) }
    }
    $LegacyTools = $Names.Contains('start.cmd') -and $Names.Contains('start-portable.ps1') -and $Names.Contains('dsh.cmd')
    $NestedTools = $Names.Contains('portable-tools/portable-menu.ps1') -and $Names.Contains('portable-tools/portable.cmd')
    $CurrentLayout = $NestedTools -and $Names.Contains('portable.cmd') -and !$Names.Contains('DSH Portable.exe')
    if (!$LegacyTools -and !$NestedTools) {
        throw (Get-PortableText 'layout.archive-tools' 'The ZIP does not contain a supported Portable tools layout.')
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
    if ($InstallCurrentTools -or !$CurrentLayout) {
        Install-PortableToolFiles $PSScriptRoot $Stage -BackupFlatTools:($LegacyTools -or $Names.Contains('DSH Portable.exe'))
    }
    Write-PortableMenuCommand $Stage
    [IO.Directory]::Move($Stage, $Output)
    $Stage = $null
    Write-Host (Get-PortableText 'deploy-portable.15' 'Deployed: {0}' @(($Output)))
    $EntryPoint = 'portable.cmd'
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
