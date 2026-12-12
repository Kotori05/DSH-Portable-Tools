# Shared validator for the configuration-only Portable manifest.
$PortableExactVersion = '^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*)?(?:\+[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*)?$'
$PortablePackageName = '^(?:@[a-z0-9_](?:[a-z0-9_.-]*[a-z0-9_-])?/)?(?!(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|$))[a-z0-9_](?:[a-z0-9_.-]*[a-z0-9_-])?\z'
$PortableCommitSource = '^(?:github:[a-zA-Z0-9][a-zA-Z0-9-]*/[a-zA-Z0-9_-][a-zA-Z0-9_.-]*#[0-9a-fA-F]{40}|https://codeload\.github\.com/[a-zA-Z0-9][a-zA-Z0-9-]*/[a-zA-Z0-9_-][a-zA-Z0-9_.-]*/tar\.gz/[0-9a-fA-F]{40})\z'

function Assert-PortableManifestFields($Value, [string[]]$Fields) {
    if ($Value -isnot [pscustomobject] -or @($Value.PSObject.Properties).Count -ne $Fields.Count -or
        @($Value.PSObject.Properties | Where-Object { $_.Name -cnotin $Fields }).Count) {
        throw (Get-PortableText 'manifest.structure' 'Invalid deployment manifest structure.')
    }
}

function Test-PortableProfileName([string]$Name) {
    return ($Name -cmatch '^[a-z0-9][a-z0-9_-]{0,63}$' -and $Name -notmatch '^(?:con|prn|aux|nul|com[0-9]|lpt[0-9])$')
}

function Assert-PortableDeploymentManifest($Manifest) {
    $Fields = @('schemaVersion', 'dshVersion', 'nodeVersion', 'profiles')
    if ($Manifest.schemaVersion -eq 2) { $Fields += 'extensions' }
    Assert-PortableManifestFields $Manifest $Fields
    if ($Manifest.schemaVersion -isnot [int] -or $Manifest.schemaVersion -notin 1, 2 -or
        ($Manifest.schemaVersion -eq 2 -and ($Manifest.extensions -isnot [array] -or $Manifest.extensions.Count -gt 32)) -or
        $Manifest.dshVersion -isnot [string] -or $Manifest.dshVersion -cnotmatch $PortableExactVersion -or
        $Manifest.nodeVersion -isnot [string] -or $Manifest.nodeVersion -cnotmatch '^\d+\.\d+\.\d+$' -or
        $Manifest.profiles -isnot [array] -or $Manifest.profiles.Count -gt 64) {
        throw (Get-PortableText 'manifest.version' 'Expected schema version 1 or 2, exact DSH and stable Node versions, and a profiles array.')
    }
    $Profiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Profile in $Manifest.profiles) {
        Assert-PortableManifestFields $Profile @('name', 'dependencies', 'bundles')
        if ($Profile.name -isnot [string] -or !(Test-PortableProfileName $Profile.name) -or !$Profiles.Add($Profile.name) -or
            $Profile.dependencies -isnot [pscustomobject] -or @($Profile.dependencies.PSObject.Properties).Count -gt 512 -or
            $Profile.bundles -isnot [array] -or $Profile.bundles.Count -gt 512) {
            throw (Get-PortableText 'manifest.profile' 'Invalid or duplicate Profile in deployment manifest.')
        }
        foreach ($Dependency in $Profile.dependencies.PSObject.Properties) {
            if ($Dependency.Name -cnotmatch $PortablePackageName -or $Dependency.Value -isnot [string] -or
                ($Dependency.Value -cnotmatch $PortableExactVersion -and $Dependency.Value -cnotmatch $PortableCommitSource)) {
                throw (Get-PortableText 'manifest.dependency' 'Only exact npm versions and public GitHub commit sources are supported for {0}.' @($Dependency.Name))
            }
        }
        $Bundles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($Name in $Profile.bundles) {
            if ($Name -isnot [string] -or $Name -cnotmatch $PortablePackageName -or !$Bundles.Add($Name)) {
                throw (Get-PortableText 'manifest.bundle' 'Invalid or duplicate bundle in deployment manifest.')
            }
        }
    }
}

function Read-PortableDeploymentManifest([string]$Path) {
    $File = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($File.PSIsContainer -or $File.Length -gt 1MB) {
        throw (Get-PortableText 'manifest.file' 'Select a deployment JSON file no larger than 1 MiB.')
    }
    $Manifest = (Read-PortableUtf8 $File.FullName).Text | ConvertFrom-Json -ErrorAction Stop
    Assert-PortableDeploymentManifest $Manifest
    return $Manifest
}
