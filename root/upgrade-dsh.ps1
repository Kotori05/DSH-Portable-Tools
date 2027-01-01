[CmdletBinding()]
param(
    [string]$Root,
    [string]$Version,
    [ValidatePattern('^(?:v?\d+\.\d+\.\d+)?$')][string]$NodeVersion,
    [string]$NodeZip,
    [string]$GitPath,
    [ValidateSet('Configured', 'Direct')][string]$ProxyMode,
    [ValidateRange(5, 600)][int]$RequestTimeoutSeconds = 60,
    [switch]$SkipPlugins,
    [switch]$PluginsOnly,
    [switch]$ReinstallCore,
    [switch]$RebuildWithoutLock,
    [switch]$Yes
)
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')


$ErrorActionPreference = 'Stop'
$ExitCode = 0
$TranscriptStarted = $false
$CoreUpgradeSucceeded = $false
$PluginUpdateFailed = $false
$DisableBundles = @()
$ManualDisable = @()
$BundlesDisabled = $false
$RootLocationPushed = $false
$UpgradeLock = $null
$UpgradeStage = $null
$PreviousNetwork = @{}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $Encoding = New-Object System.Text.UTF8Encoding -ArgumentList $false
    [System.IO.File]::WriteAllText($Path, $Content, $Encoding)
}

function Get-PackageManifest {
    param([string]$File)
    if (!(Test-Path -LiteralPath $File)) { return $null }
    try {
        return ((Read-PortableUtf8 $File).Text | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        return $null
    }
}

function Get-PackageVersion {
    param([string]$File)
    $Manifest = Get-PackageManifest $File
    if ($Manifest) { return [string]$Manifest.version }
    return $null
}

function ConvertTo-VersionList {
    param([object]$Value)

    $Result = New-Object 'System.Collections.Generic.List[string]'

    if ($null -eq $Value) {
        return
    }

    if ($Value -is [string]) {
        $Text = $Value.Trim()
        if ([string]::IsNullOrWhiteSpace($Text)) {
            return
        }

        # Some PowerShell/native-command combinations may hand back a JSON
        # array as one scalar string. Try decoding it once before tokenizing.
        try {
            $Nested = ConvertFrom-Json -InputObject $Text -ErrorAction Stop
            if ($Nested -is [System.Array]) {
                foreach ($Entry in $Nested) {
                    foreach ($VersionItem in @(ConvertTo-VersionList -Value $Entry)) {
                        if (!$Result.Contains([string]$VersionItem)) {
                            [void]$Result.Add([string]$VersionItem)
                        }
                    }
                }
                return $Result.ToArray()
            }
            if ($Nested -is [string] -and $Nested -ne $Text) {
                return @(ConvertTo-VersionList -Value $Nested)
            }
        } catch {
            # Plain whitespace-separated output is handled below.
        }

        # Extract individual semver tokens from plain text, JSON fragments,
        # or a scalar containing several versions separated by whitespace.
        $Pattern = '(?<![0-9A-Za-z.+-])\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?'
        foreach ($Match in [regex]::Matches($Text, $Pattern)) {
            $Candidate = [string]$Match.Value
            if (!$Result.Contains($Candidate)) {
                [void]$Result.Add($Candidate)
            }
        }

        return $Result.ToArray()
    }

    if ($Value -is [System.Collections.IEnumerable]) {
        foreach ($Entry in $Value) {
            foreach ($VersionItem in @(ConvertTo-VersionList -Value $Entry)) {
                if (!$Result.Contains([string]$VersionItem)) {
                    [void]$Result.Add([string]$VersionItem)
                }
            }
        }
        return $Result.ToArray()
    }

    return
}

function Backup-IfPresent {
    param([string]$Source, [string]$Destination)
    if (Test-Path -LiteralPath $Source) {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
        Write-Host (Get-PortableText 'upgrade-dsh.1' '  Backed up: {0}' @(($Source)))
    }
}

function Find-SemverModule {
    param([string]$PortableRoot, [string]$ProfileDirectory)

    $DirectCandidates = @(
        (Join-Path $PortableRoot 'node_modules\semver'),
        (Join-Path $ProfileDirectory 'node_modules\semver'),
        (Join-Path $PortableRoot 'runtime\node\node_modules\npm\node_modules\semver')
    )

    foreach ($Candidate in $DirectCandidates) {
        if (Test-Path -LiteralPath (Join-Path $Candidate 'package.json')) {
            return $Candidate
        }
    }

    $PnpmRoots = @(
        (Join-Path $PortableRoot 'node_modules\.pnpm'),
        (Join-Path $ProfileDirectory 'node_modules\.pnpm')
    )

    foreach ($PnpmRoot in $PnpmRoots) {
        if (!(Test-Path -LiteralPath $PnpmRoot)) { continue }

        $SemverPackages = Get-ChildItem -LiteralPath $PnpmRoot -Directory -Filter 'semver@*' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending

        foreach ($PackageDirectory in $SemverPackages) {
            $Candidate = Join-Path $PackageDirectory.FullName 'node_modules\semver'
            if (Test-Path -LiteralPath (Join-Path $Candidate 'package.json')) {
                return $Candidate
            }
        }
    }

    return $null
}

function Invoke-NodeHelper {
    param(
        [string]$NodeExe,
        [string]$HelperFile,
        [string]$SemverPath,
        [string]$Mode,
        [string]$InputFile
    )

    $Output = & $NodeExe $HelperFile $SemverPath $Mode $InputFile (Join-Path $PSScriptRoot 'portable-utf8.cjs')
    $Code = $LASTEXITCODE

    if ($Code -ne 0) {
        throw (Get-PortableText 'upgrade-dsh.2' 'Version helper failed in mode ''{0}'' (exit code {1}).' @(($Mode), ($Code)))
    }

    $Raw = ($Output | Out-String).Trim()
    if ([string]::IsNullOrWhiteSpace($Raw)) {
        throw (Get-PortableText 'upgrade-dsh.3' 'Version helper returned no output in mode ''{0}''.' @(($Mode)))
    }

    return (ConvertFrom-Json -InputObject $Raw)
}

function Get-NpmJson {
    param(
        [string]$NpmCmd,
        [string[]]$Arguments,
        [string]$Description
    )

    $Output = & $NpmCmd @Arguments 2>&1
    $Code = $LASTEXITCODE
    $Raw = ($Output | Out-String).Trim()

    if ($Code -ne 0) {
        throw (Get-PortableText 'upgrade-dsh.4' '{0} failed (npm exit code {1}). {2}' @(($Description), ($Code), ($Raw)))
    }

    if ([string]::IsNullOrWhiteSpace($Raw)) {
        throw (Get-PortableText 'upgrade-dsh.5' '{0} returned empty output.' @(($Description)))
    }

    try {
        return (ConvertFrom-Json -InputObject $Raw)
    } catch {
        throw (Get-PortableText 'upgrade-dsh.6' '{0} returned invalid JSON. {1}' @(($Description), ($Raw)))
    }
}

function Get-InstalledProfileBundles {
    param([string]$ProfileDirectory)

    $ManifestFile = Join-Path $ProfileDirectory 'package.json'
    $Manifest = Get-PackageManifest $ManifestFile

    if (!$Manifest -or !$Manifest.dsh -or !$Manifest.dsh.profile -or !$Manifest.dsh.profile.bundles) {
        return @()
    }

    return @($Manifest.dsh.profile.bundles | Where-Object {
        $_ -is [string] -and ![string]::IsNullOrWhiteSpace($_)
    })
}

function Get-ProfilePackagePath {
    param([string]$ProfileDirectory, [string]$PackageName)

    $RelativePackagePath = $PackageName.Replace('/', '\')
    return Join-Path $ProfileDirectory "node_modules\$RelativePackagePath\package.json"
}

function Test-ManualPatchReference {
    param(
        [string]$Root,
        [string]$PackageName
    )

    $Files = @(
        (Join-Path $Root 'data\profiles\web\cordis.patch.yml'),
        (Join-Path $Root 'data\cordis.patch.yml'),
        (Join-Path $Root 'data\.cordis.patch.yml')
    )

    foreach ($File in $Files) {
        if (!(Test-Path -LiteralPath $File)) { continue }

        $Content = (Read-PortableUtf8 $File).Text
        if ($Content -and $Content.Contains($PackageName)) {
            return $true
        }
    }

    return $false
}


function Get-MinimumReleaseAgeViolations {
    param([string]$OutputText)

    $Results = New-Object 'System.Collections.Generic.List[object]'
    $Pattern = '(?<package>(?:@[^/\s]+/)?[^@\s]+)@(?<version>\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)\s+was published at\s+(?<published>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z),\s+within the minimumReleaseAge cutoff\s+\((?<cutoff>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\)'

    foreach ($Match in [regex]::Matches($OutputText, $Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
        $PackageName = [string]$Match.Groups['package'].Value
        $PackageVersion = [string]$Match.Groups['version'].Value
        $PublishedText = [string]$Match.Groups['published'].Value
        $CutoffText = [string]$Match.Groups['cutoff'].Value
        $WaitUntilText = (Get-PortableText 'upgrade.wait-unspecified' 'could not be calculated')

        try {
            $PublishedAt = [DateTimeOffset]::Parse(
                $PublishedText,
                [Globalization.CultureInfo]::InvariantCulture
            )
            $CutoffAt = [DateTimeOffset]::Parse(
                $CutoffText,
                [Globalization.CultureInfo]::InvariantCulture
            )
            # pnpm's cutoff is effectively "current time minus minimumReleaseAge".
            # Therefore publishedAt - cutoff gives the remaining protection time.
            $Remaining = $PublishedAt - $CutoffAt
            if ($Remaining.TotalSeconds -lt 0) { $Remaining = [TimeSpan]::Zero }
            $WaitUntil = [DateTimeOffset]::Now.Add($Remaining)
            $WaitUntilText = $WaitUntil.ToString('yyyy-MM-dd HH:mm:ss zzz')
        } catch {}

        $Results.Add([pscustomobject]@{
            package = $PackageName
            version = $PackageVersion
            spec = "$PackageName@$PackageVersion"
            publishedAt = $PublishedText
            cutoff = $CutoffText
            waitUntilLocal = $WaitUntilText
        })
    }

    # Deduplicate repeated lockfile messages for the same exact package version.
    $Unique = New-Object 'System.Collections.Generic.List[object]'
    $Seen = @{}
    foreach ($Item in $Results) {
        if (!$Seen.ContainsKey($Item.spec)) {
            $Seen[$Item.spec] = $true
            $Unique.Add($Item)
        }
    }

    return $Unique.ToArray()
}

function Add-MinimumReleaseAgeExclusions {
    param(
        [string]$WorkspaceFile,
        [string[]]$Specs
    )

    if (!(Test-Path -LiteralPath $WorkspaceFile)) {
        throw (Get-PortableText 'upgrade-dsh.7' 'pnpm-workspace.yaml not found: {0}' @(($WorkspaceFile)))
    }

    $Original = Read-PortableUtf8 $WorkspaceFile
    $Content = $Original.Text
    $NewLine = "`r`n"
    if ($Content.Contains("`n") -and !$Content.Contains("`r`n")) {
        $NewLine = "`n"
    }

    $Rows = [regex]::Matches($Content, '[^\r\n]*(?:\r\n|\n|\r|$)')
    $Lines = @($Rows | Where-Object Length -gt 0 | ForEach-Object { $_.Value.TrimEnd("`r", "`n") })
    $LineEndings = @($Rows | Where-Object Length -gt 0 | ForEach-Object {
        $Ending = [regex]::Match($_.Value, '(?:\r\n|\n|\r)\z')
        $Ending.Value
    })
    $FinalNewLine = if ($LineEndings.Count) { $LineEndings[-1] } else { '' }
    $KeyIndex = -1
    $InlineValue = ''

    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^minimumReleaseAgeExclude\s*:(?<inline>.*)$') {
            $KeyIndex = $i
            $InlineValue = [string]$Matches['inline']
            break
        }
    }

    if ($KeyIndex -lt 0) {
        $LinesList = New-Object 'System.Collections.Generic.List[string]'
        foreach ($Line in $Lines) { $LinesList.Add([string]$Line) }
        if ($LinesList.Count -gt 0 -and ![string]::IsNullOrWhiteSpace($LinesList[$LinesList.Count - 1])) {
            $LinesList.Add('')
        }
        $LinesList.Add('minimumReleaseAgeExclude:')
        $KeyIndex = $LinesList.Count - 1
        $Lines = $LinesList.ToArray()
        $BlockEnd = $Lines.Count
    } else {
        if (![string]::IsNullOrWhiteSpace($InlineValue)) {
            if ($InlineValue -match '^\s*\[\s*\]\s*(?:#.*)?$') {
                $Lines[$KeyIndex] = 'minimumReleaseAgeExclude:'
            } else {
                throw (Get-PortableText 'upgrade-dsh.8' 'minimumReleaseAgeExclude uses an inline YAML value that this updater will not rewrite automatically. Please convert it to a block list first.')
            }
        }

        $BlockEnd = $Lines.Count
        for ($j = $KeyIndex + 1; $j -lt $Lines.Count; $j++) {
            if ($Lines[$j] -match '^[A-Za-z_][A-Za-z0-9_-]*\s*:') {
                $BlockEnd = $j
                break
            }
        }
    }

    $Existing = @{}
    for ($j = $KeyIndex + 1; $j -lt $BlockEnd; $j++) {
        $Line = [string]$Lines[$j]
        if ($Line -match '^\s*-\s*(?<value>.+?)\s*$') {
            $Value = [string]$Matches['value']
            $Value = ($Value -replace '\s+#.*$', '').Trim().Trim("'").Trim('"')
            if ($Value) { $Existing[$Value] = $true }
        }
    }

    $ToAdd = New-Object 'System.Collections.Generic.List[string]'
    foreach ($Spec in $Specs) {
        if ([string]::IsNullOrWhiteSpace($Spec)) { continue }
        $ExactSpec = $Spec.Trim()
        if (!$Existing.ContainsKey($ExactSpec)) {
            $ToAdd.Add($ExactSpec)
            $Existing[$ExactSpec] = $true
        }
    }

    if ($ToAdd.Count -eq 0) {
        Write-Host (Get-PortableText 'upgrade-dsh.9' '  All exact package versions are already present in minimumReleaseAgeExclude.')
        return @()
    }

    $Updated = [Text.StringBuilder]::new()
    for ($i = 0; $i -lt $BlockEnd; $i++) {
        $Ending = if ($i -lt $LineEndings.Count -and $LineEndings[$i]) { $LineEndings[$i] } else { $NewLine }
        [void]$Updated.Append($Lines[$i]).Append($Ending)
    }
    for ($i = 0; $i -lt $ToAdd.Count; $i++) {
        # JSON double-quoted strings are valid YAML scalars and safely preserve package specs.
        $Quoted = ConvertTo-Json -InputObject $ToAdd[$i] -Compress
        $Ending = if ($i -eq $ToAdd.Count - 1 -and $BlockEnd -eq $Lines.Count) { $FinalNewLine } else { $NewLine }
        [void]$Updated.Append("  - $Quoted").Append($Ending)
    }
    for ($i = $BlockEnd; $i -lt $Lines.Count; $i++) {
        [void]$Updated.Append($Lines[$i]).Append($LineEndings[$i])
    }
    Write-PortableUtf8Replacement $Node $WorkspaceFile $Updated.ToString() $Original.Bom
    return $ToAdd.ToArray()
}

function Resolve-MinimumReleaseAgeViolation {
    param(
        [string]$OutputText,
        [string]$WorkspaceFile,
        [switch]$NonInteractive
    )

    $Violations = @(Get-MinimumReleaseAgeViolations -OutputText $OutputText)
    if ($Violations.Count -eq 0) {
        return [pscustomobject]@{
            detected = $false
            approved = $false
            specs = @()
            waitUntil = @()
            error = $null
        }
    }

    Write-Host ''
    Write-Warning (Get-PortableText 'upgrade-dsh.10' 'pnpm blocked one or more packages because their release-age protection has not expired.')
    Write-Host (Get-PortableText 'upgrade-dsh.11' 'Exact package versions reported by pnpm:')
    foreach ($Violation in $Violations) {
        Write-Host "  - $($Violation.spec)"
        Write-Host (Get-PortableText 'upgrade-dsh.12' '      Published: {0}' @(($($Violation.publishedAt))))
        Write-Host (Get-PortableText 'upgrade-dsh.13' '      Estimated protection end (local time): {0}' @(($($Violation.waitUntilLocal)))) -ForegroundColor Yellow
    }

    $Specs = @($Violations | ForEach-Object { $_.spec } | Select-Object -Unique)
    if ($NonInteractive) {
        Write-Warning (Get-PortableText 'upgrade-dsh.14' 'Non-interactive mode: no release-age exemption was added. These versions remain protected.')
        return [pscustomobject]@{
            detected = $true
            approved = $false
            specs = $Specs
            waitUntil = @($Violations | ForEach-Object { $_.waitUntilLocal })
            error = 'Non-interactive mode defaults to keeping release-age protection.'
        }
    }

    $Answer = Read-Host (Get-PortableText 'upgrade-dsh.15' 'Add exact package@version entries to minimumReleaseAgeExclude and retry later? [y/N]')
    if ($Answer -notmatch '^(y|yes)$') {
        Write-Host (Get-PortableText 'upgrade-dsh.16' 'Keeping release-age protection. This plugin will not be retried in this run.')
        return [pscustomobject]@{
            detected = $true
            approved = $false
            specs = $Specs
            waitUntil = @($Violations | ForEach-Object { $_.waitUntilLocal })
            error = 'User declined the exact-version exemption.'
        }
    }

    try {
        $Added = @(Add-MinimumReleaseAgeExclusions -WorkspaceFile $WorkspaceFile -Specs $Specs)
        if ($Added.Count -gt 0) {
            Write-Host (Get-PortableText 'upgrade-dsh.17' 'Added exact release-age exemptions to pnpm-workspace.yaml:') -ForegroundColor Yellow
            $Added | ForEach-Object { Write-Host "  - $_" }
        }
        return [pscustomobject]@{
            detected = $true
            approved = $true
            specs = $Specs
            waitUntil = @($Violations | ForEach-Object { $_.waitUntilLocal })
            error = $null
        }
    } catch {
        Write-Warning (Get-PortableText 'upgrade-dsh.18' 'Could not write exact-version exclusions: {0}' @(($($_.Exception.Message))))
        return [pscustomobject]@{
            detected = $true
            approved = $false
            specs = $Specs
            waitUntil = @($Violations | ForEach-Object { $_.waitUntilLocal })
            error = $_.Exception.Message
        }
    }
}

$script:ReleaseAgeFallbackAll = $false

function Find-PreviousCompatiblePluginVersion {
    param(
        [string]$PnpmCmd,
        [string]$ProfileDirectory,
        [string]$BundleName,
        [string]$BlockedVersion,
        [string]$CurrentVersion,
        [string]$TargetVersion,
        [string]$NodeExe,
        [string]$HelperFile,
        [string]$SemverPath,
        [string]$CacheDir
    )

    $Found = [pscustomobject]@{ version = $null; manifest = $null; error = $null }
    Push-Location $ProfileDirectory
    try {
        $VersionOutput = & $PnpmCmd view $BundleName versions --json
        $VersionExit = $LASTEXITCODE
        if ($VersionExit -ne 0) {
            $Found.error = "Could not list published versions: $(($VersionOutput | Out-String).Trim())"
            return $Found
        }
        $InputFile = Join-Path $CacheDir 'dsh-plugin-fallback-input.json'
        Write-Utf8NoBom -Path $InputFile -Content (ConvertTo-Json -InputObject @{
            versions = (($VersionOutput | Out-String).Trim())
            before = $BlockedVersion
            after = $CurrentVersion
            limit = 30
        } -Depth 10 -Compress)
        $Order = Invoke-NodeHelper -NodeExe $NodeExe -HelperFile $HelperFile `
            -SemverPath $SemverPath -Mode 'fallback-order' -InputFile $InputFile
        $Errors = @()
        foreach ($CandidateVersion in @($Order.candidates)) {
            $ExactSpec = "$BundleName@$CandidateVersion"
            $ExactOutput = & $PnpmCmd view $ExactSpec version engines peerDependencies dsh --json
            $ExactExit = $LASTEXITCODE
            if ($ExactExit -ne 0) {
                $Errors += "$ExactSpec : $(($ExactOutput | Out-String).Trim())"
                continue
            }
            try {
                $ExactRaw = ($ExactOutput | Out-String).Trim()
                $ExactManifest = ConvertFrom-Json -InputObject $ExactRaw
                if (!$ExactManifest -or $ExactManifest.version -cne $CandidateVersion) {
                    throw "Expected metadata for version $CandidateVersion."
                }
                Write-Utf8NoBom -Path $InputFile -Content (ConvertTo-Json -InputObject @{
                    manifest = $ExactManifest
                    targetVersion = $TargetVersion
                } -Depth 100 -Compress)
                $Check = Invoke-NodeHelper -NodeExe $NodeExe -HelperFile $HelperFile `
                    -SemverPath $SemverPath -Mode 'check-plugin-candidate' -InputFile $InputFile
                if ($Check.compatible) {
                    $Found.version = [string]$CandidateVersion
                    $Found.manifest = $ExactManifest
                    return $Found
                }
            } catch {
                $Errors += "$ExactSpec : invalid metadata ($($_.Exception.Message))"
            }
        }
        if ($Errors.Count -gt 0) {
            $Found.error = 'Could not inspect earlier compatible versions: ' + (($Errors | Select-Object -First 3) -join ' | ')
        }
        return $Found
    } catch {
        $Found.error = $_.Exception.Message
        return $Found
    } finally {
        Pop-Location
    }
}

function Invoke-PluginUpdateWithFallback {
    param(
        [pscustomobject]$Item,
        [string]$PnpmCmd,
        [string]$ProfileDirectory,
        [string]$TargetVersion,
        [string]$NodeExe,
        [string]$HelperFile,
        [string]$SemverPath,
        [string]$CacheDir,
        [int]$InstallIndex = 0,
        [int]$UpdateCount = 0,
        [int]$RetryRound = 0,
        [switch]$NonInteractive
    )

    $CandidateVersion = [string]$Item.candidateVersion
    $UsedFallback = $false
    while ($true) {
        $Spec = "$($Item.name)@$CandidateVersion"
        Write-Host ''
        if ($UsedFallback) {
            Write-Host (Get-PortableText 'upgrade-dsh.181' '[FALLBACK] Trying previous compatible version {0}.' @(($Spec)))
            Write-Host (Get-PortableText 'upgrade-dsh.137' '  Using the Portable pnpm CLI directly (avoids DSH CLI startup compatibility gate).')
        } elseif ($RetryRound -gt 0) {
            Write-Host (Get-PortableText 'upgrade-dsh.143' 'Retrying {0} (retry {1}/{2})...' @(($Spec), ($RetryRound), (2)))
        } else {
            Write-Host (Get-PortableText 'upgrade-dsh.136' '[INSTALL {0}/{1}] Updating {2} ...' @(($InstallIndex), ($UpdateCount), ($Spec)))
            Write-Host (Get-PortableText 'upgrade-dsh.137' '  Using the Portable pnpm CLI directly (avoids DSH CLI startup compatibility gate).')
        }

        $Attempt = Invoke-PluginInstall -PnpmCmd $PnpmCmd -ProfileDirectory $ProfileDirectory -PackageSpec $Spec
        $InstalledPluginVersion = Get-PackageVersion (Get-ProfilePackagePath -ProfileDirectory $ProfileDirectory -PackageName $Item.name)
        if ($Attempt.exitCode -eq 0 -and $InstalledPluginVersion -eq $CandidateVersion) {
            Write-Host (Get-PortableText 'upgrade-dsh.138' 'Verified {0}@{1}' @(($Item.name), ($InstalledPluginVersion))) -ForegroundColor Green
            return [pscustomobject]@{ status = 'verified'; version = $CandidateVersion; usedFallback = $UsedFallback; reason = $null }
        }
        if ($Attempt.exitCode -eq 0) {
            Write-Warning (Get-PortableText 'upgrade-dsh.139' 'Version verification mismatch for {0}: expected {1}, found ''{2}''.' @(($Item.name), ($CandidateVersion), ($InstalledPluginVersion)))
        } else {
            Write-Warning (Get-PortableText 'upgrade-dsh.140' 'Update failed: {0} (exit code {1}).' @(($Spec), ($Attempt.exitCode)))
        }

        $Violations = @(Get-MinimumReleaseAgeViolations -OutputText $Attempt.outputText)
        if ($Violations.Count -eq 0) {
            return [pscustomobject]@{ status = 'retry'; version = $CandidateVersion; usedFallback = $UsedFallback; reason = "Installation failed for $Spec (exit code $($Attempt.exitCode))." }
        }

        Write-Warning (Get-PortableText 'upgrade-dsh.172' '{0} is still within the safety review period.' @(($Spec)))
        foreach ($Violation in $Violations) {
            Write-Host "  - $($Violation.spec)"
            Write-Host (Get-PortableText 'upgrade-dsh.12' '      Published: {0}' @(($Violation.publishedAt)))
            Write-Host (Get-PortableText 'upgrade-dsh.13' '      Estimated protection end (local time): {0}' @(($Violation.waitUntilLocal))) -ForegroundColor Yellow
        }
        Write-Host (Get-PortableText 'upgrade-dsh.173' 'Checking the previous compatible version without changing the configured review period.')
        $Previous = Find-PreviousCompatiblePluginVersion -PnpmCmd $PnpmCmd -ProfileDirectory $ProfileDirectory `
            -BundleName $Item.name -BlockedVersion $CandidateVersion -CurrentVersion ([string]$Item.currentVersion) `
            -TargetVersion $TargetVersion -NodeExe $NodeExe -HelperFile $HelperFile -SemverPath $SemverPath -CacheDir $CacheDir
        if ($Previous.error) {
            return [pscustomobject]@{ status = 'failed'; version = $CandidateVersion; usedFallback = $UsedFallback; reason = "Previous-version check failed: $($Previous.error)" }
        }
        if (!$Previous.version) {
            Write-Warning (Get-PortableText 'upgrade-dsh.174' 'No earlier compatible version newer than the installed version was found. Keeping installed version {0}.' @(("$($Item.name)@$($Item.currentVersion)")))
            return [pscustomobject]@{ status = 'failed'; version = $CandidateVersion; usedFallback = $UsedFallback; reason = "Safety review period: no compatible fallback version above $($Item.currentVersion) for $Spec." }
        }

        $FallbackSpec = "$($Item.name)@$($Previous.version)"
        $Answer = 'y'
        if (!$script:ReleaseAgeFallbackAll) {
            if ($NonInteractive) {
                return [pscustomobject]@{ status = 'failed'; version = $CandidateVersion; usedFallback = $UsedFallback; reason = "Non-interactive mode kept release-age protection for $Spec; compatible previous version $FallbackSpec was not installed." }
            }
            $Answer = Read-Host (Get-PortableText 'upgrade-dsh.175' 'Update {1} to previous compatible version {0} instead? [y] Yes [a] Yes to all [r] Retry current version [n] No [n]' @(($FallbackSpec), ($Item.name)))
            if ($Answer -match '^(r|retry)$') {
                Write-Host (Get-PortableText 'upgrade-dsh.176' 'Retrying the blocked version without bypassing the safety review period.')
                continue
            }
            if ($Answer -match '^(a|all|yes to all)$') {
                $script:ReleaseAgeFallbackAll = $true
                Write-Host (Get-PortableText 'upgrade-dsh.177' 'Yes to all: subsequent safety-review fallbacks in this run will use their previous compatible versions.')
            } elseif ($Answer -notmatch '^(y|yes)$') {
                Write-Warning (Get-PortableText 'upgrade-dsh.178' 'Kept the installed version without bypassing the safety review period for {0}.' @(($Spec)))
                return [pscustomobject]@{ status = 'failed'; version = $CandidateVersion; usedFallback = $UsedFallback; reason = "Safety review protection retained; previous compatible version $FallbackSpec was not installed." }
            }
        }

        Write-Host (Get-PortableText 'upgrade-dsh.179' 'Safety review fallback: {0} -> {1}.' @(($Spec), ($FallbackSpec))) -ForegroundColor Yellow
        $CandidateVersion = [string]$Previous.version
        $Item.candidateVersion = $CandidateVersion
        $UsedFallback = $true
    }
}

function Invoke-PluginInstall {
    param(
        [string]$PnpmCmd,
        [string]$ProfileDirectory,
        [string]$PackageSpec
    )

    $Captured = @()
    $Code = 1
    $PreviousCI = $env:CI
    Push-Location $ProfileDirectory
    try {
        $ErrorActionPreference = 'Continue'
        # Keep release-age handling in the updater (where previous-version fallback
        # is offered) and let pnpm record unapproved build scripts as pending instead
        # of failing the whole update. CI mode prevents pnpm's own interactive prompt.
        $env:CI = 'true'
        $Captured = @(& $PnpmCmd add --save-exact --reporter=append-only `
            --config.minimum-release-age-strict=true --config.strict-dep-builds=false $PackageSpec 2>&1 | ForEach-Object {
            Write-Host ([string]$_)
            $_
        })
        $Code = $LASTEXITCODE
    } catch {
        $Captured += $_.Exception.Message
        $Code = 1
    } finally {
        $env:CI = $PreviousCI
        Pop-Location
    }

    $OutputText = ($Captured | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{
        exitCode = $Code
        outputText = $OutputText
    }
}

function Initialize-UpgradeProfile([switch]$CheckOnly, [string]$CompatibilityPlan) {
    $Message = if ($CheckOnly) { (Get-PortableText 'upgrade.inspect-recovery' 'Checking Web Profile recovery requirements...') } else { (Get-PortableText 'upgrade.execute-recovery' 'Recovering the Web Profile with the selected compatible versions...') }
    Write-Host (Get-PortableText 'upgrade-dsh.19' '[PNPM] {0}' @(($Message)))
    $RepairScript = Join-Path $PSScriptRoot 'repair-pnpm-store.ps1'
    $PreviousPath = $env:PATH
    try {
        # Run in this PowerShell process so Read-Host uses the updater's console.
        & $RepairScript -Root $Root -Mode Update -NonInteractive:$Yes -RebuildWithoutLock:$RebuildWithoutLock `
            -GitPath $GitPath -ProxyMode $ProxyMode -RequestTimeoutSeconds $RequestTimeoutSeconds -InheritedProxy $PortableProxy `
            -CheckOnly:$CheckOnly -CompatibilityPlan $CompatibilityPlan | Out-Host
        $Recovered = $LASTEXITCODE -eq 0
    } finally { $env:PATH = $PreviousPath }
    if ($Recovered -and !$GitAvailable -and (Test-Path -LiteralPath (Join-Path $Root 'runtime\git') -PathType Container)) {
        [void](Add-PortableGitToPath $Root $GitPath)
    }
    return $Recovered
}

$PreviousConsoleEncoding = [Console]::OutputEncoding
try {
    # Node, npm and pnpm emit UTF-8 even when Windows PowerShell uses a legacy code page.
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    if ($PluginsOnly -and ($SkipPlugins -or $Version -or $NodeVersion -or $NodeZip -or $ReinstallCore)) {
        throw (Get-PortableText 'upgrade-dsh.20' '-PluginsOnly uses the installed core and cannot be combined with -SkipPlugins, -Version, -NodeVersion, -NodeZip or -ReinstallCore.')
    }
    if ($RebuildWithoutLock -and $SkipPlugins) { throw (Get-PortableText 'upgrade-dsh.21' '-RebuildWithoutLock requires enabling Profile plugin updates.') }
    if (!$Root) { $Root = Get-PortableInstallRoot $PSScriptRoot }
    $Root = [System.IO.Path]::GetFullPath($Root)

    if (!(Test-Path -LiteralPath $Root -PathType Container)) {
        throw (Get-PortableText 'upgrade-dsh.22' 'Portable root does not exist: {0}' @(($Root)))
    }

    $Node = Join-Path $Root 'runtime\node\node.exe'
    $Npm = Join-Path $Root 'runtime\node\npm.cmd'
    $Dsh = Join-Path $Root 'node_modules\.bin\dsh.cmd'
    $Pnpm = Join-Path $Root 'node_modules\.bin\pnpm.cmd'
    $Profile = Join-Path $Root 'data\profiles\web'
    $ProfilePackage = Join-Path $Profile 'package.json'
    $RootPackage = Join-Path $Root 'package.json'

    foreach ($Required in @($Node, $Npm, $RootPackage)) {
        if (!(Test-Path -LiteralPath $Required)) {
            throw (Get-PortableText 'upgrade-dsh.23' 'Required Portable file not found: {0}' @(($Required)))
        }
    }

    . (Join-Path $PSScriptRoot 'portable-environment.ps1')
    . (Join-Path $PSScriptRoot 'portable-integrity.ps1')
    . (Join-Path $PSScriptRoot 'portable-node-upgrade.ps1')
    . (Join-Path $PSScriptRoot 'portable-upgrade-network.ps1')
    . (Join-Path $PSScriptRoot 'portable-proxy.ps1')
    if ($NodeZip) {
        if (!$NodeVersion) { throw (Get-PortableText 'upgrade-dsh.24' '-NodeZip requires -NodeVersion.') }
        $NodeZip = (Resolve-Path -LiteralPath $NodeZip).Path
    }
    if ($GitPath) { $GitPath = (Resolve-Path -LiteralPath $GitPath).Path }
    Set-PortableEnvironment $Root
    Push-Location -LiteralPath $Root
    $RootLocationPushed = $true
    Assert-PortableIntegrity $Root
    $HasProfile = Test-Path -LiteralPath $ProfilePackage -PathType Leaf
    if (!$HasProfile -and $PluginsOnly) { throw (Get-PortableText 'upgrade-dsh.25' 'The Web Profile package.json is missing.') }

    New-Item -ItemType Directory -Force -Path (Join-Path $Root 'logs') | Out-Null
    $CacheDir = Join-Path $Root 'cache'
    Assert-UpgradePathLocal $CacheDir
    New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null
    $LockPath = Join-Path $CacheDir 'dsh-upgrade.lock'
    Assert-UpgradePathLocal $LockPath
    try { $UpgradeLock = [IO.File]::Open($LockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw (Get-PortableText 'upgrade-dsh.26' 'Cannot acquire the Portable upgrade lock. Check for another updater or inaccessible cache: {0}' @(($LockPath))) }

    $LogFile = Join-Path $Root ('logs\upgrade-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
    try {
        Start-Transcript -Path $LogFile -Force | Out-Null
        $TranscriptStarted = $true
    } catch {
        Write-Warning (Get-PortableText 'upgrade-dsh.27' 'Could not start transcript logging: {0}' @(($($_.Exception.Message))))
    }

    Write-Host ''
    Write-Host '============================================================'
    Write-Host (Get-PortableText 'upgrade-dsh.28' 'DeepSeek Harness Portable Updater')
    Write-Host '============================================================'
    Write-Host (Get-PortableText 'upgrade-dsh.29' 'Portable root: {0}' @(($Root)))
    $ProxyMode = Select-PortableProxyMode $ProxyMode -NonInteractive:$Yes
    $ReinstallCurrent = $false
    if (!$Yes -and !$PluginsOnly -and !$SkipPlugins -and !$ReinstallCore -and !$Version) {
        $ModeSelected = $false
        while (!$ModeSelected) {
            Write-Host ''
            Write-Host (Get-PortableText 'upgrade-dsh.30' '  1. Select a DSH version and choose whether to update plugins')
            Write-Host (Get-PortableText 'upgrade-dsh.31' '  2. Update Profile plugins only')
            Write-Host (Get-PortableText 'upgrade-dsh.32' '  3. Select a DSH version and skip plugin updates')
            Write-Host (Get-PortableText 'upgrade-dsh.33' '  4. Reinstall the current DSH core')
            Write-Host (Get-PortableText 'upgrade-dsh.34' '  5. Set proxy mode and request timeout')
            Write-Host (Get-PortableText 'upgrade-dsh.35' '  6. Set the Node version or select a local ZIP')
            Write-Host (Get-PortableText 'upgrade-dsh.36' '  0. Exit')
            switch (([string](Read-Host (Get-PortableText 'upgrade-dsh.37' 'Choose an option [1]'))).Trim()) {
                { $_ -in '', '1' } { $ModeSelected = $true }
                '2' {
                    if (!$HasProfile) { Write-Warning (Get-PortableText 'upgrade-dsh.38' 'The Web Profile package.json is missing.') }
                    elseif ($NodeVersion) { Write-Warning (Get-PortableText 'upgrade-dsh.39' 'Clear the Node override with option 6 before updating plugins only.') }
                    else { $PluginsOnly = $true; $ModeSelected = $true }
                }
                '3' { $SkipPlugins = $true; $ModeSelected = $true }
                '4' { $ReinstallCore = $true; $ReinstallCurrent = $true; $SkipPlugins = $true; $ModeSelected = $true }
                '5' {
                    $ProxyChoice = ([string](Read-Host (Get-PortableText 'upgrade-dsh.40' 'Proxy mode: 1 configured proxies, 2 direct [1]'))).Trim()
                    switch ($ProxyChoice) {
                        { $_ -in '', '1' } { $ProxyMode = 'Configured' }
                        '2' { $ProxyMode = 'Direct' }
                        default { Write-Warning (Get-PortableText 'upgrade-dsh.41' 'Unknown proxy choice. Keeping the existing setting.') }
                    }
                    $TimeoutText = ([string](Read-Host (Get-PortableText 'upgrade-dsh.42' 'HTTP request timeout in seconds [{0}]' @(($RequestTimeoutSeconds))))).Trim()
                    $TimeoutValue = 0
                    if ($TimeoutText) {
                        if ([int]::TryParse($TimeoutText, [ref]$TimeoutValue) -and $TimeoutValue -ge 5 -and $TimeoutValue -le 600) {
                            $RequestTimeoutSeconds = $TimeoutValue
                        } else { Write-Warning (Get-PortableText 'upgrade-dsh.43' 'Enter a timeout from 5 to 600 seconds.') }
                    }
                }
                '6' {
                    $NodeChoice = ([string](Read-Host (Get-PortableText 'upgrade-dsh.44' 'Exact Node version (Enter to use automatic selection)'))).Trim()
                    if (!$NodeChoice) { $NodeVersion = $null; $NodeZip = $null }
                    elseif ($NodeChoice -match '^v?\d+\.\d+\.\d+$') {
                        $ZipChoice = ([string](Read-Host (Get-PortableText 'upgrade-dsh.45' 'Path to official Node ZIP (Enter to download)'))).Trim().Trim('"')
                        if ($ZipChoice -and !(Test-Path -LiteralPath $ZipChoice -PathType Leaf)) { Write-Warning (Get-PortableText 'upgrade-dsh.46' 'The specified Node ZIP was not found.') }
                        else {
                            $NodeVersion = $NodeChoice
                            $NodeZip = if ($ZipChoice) { (Resolve-Path -LiteralPath $ZipChoice).Path } else { $null }
                        }
                    } else { Write-Warning (Get-PortableText 'upgrade-dsh.47' 'Enter a complete Node version such as 24.22.1.') }
                }
                '0' { Write-Host (Get-PortableText 'upgrade-dsh.48' 'Upgrade canceled.'); return }
                default { Write-Warning (Get-PortableText 'upgrade-dsh.49' 'Choose an option from the menu.') }
            }
        }
    }
    if (!$HasProfile) { $SkipPlugins = $true }
    $PortableProxy = Get-PortableProxySettings $ProxyMode
    Set-PortableProxyEnvironment $PortableProxy $PreviousNetwork
    Set-UpgradeNetwork $RequestTimeoutSeconds $PreviousNetwork
    Write-Host (Get-PortableText 'upgrade-dsh.51' '[NETWORK] Proxy mode: {0}. HTTP request timeout: {1}s. npm/pnpm retry once on transient errors.' @(($ProxyMode), (${RequestTimeoutSeconds})))
    $GitAvailable = Add-PortableGitToPath $Root $GitPath

    Write-Host ''
    Write-Host (Get-PortableText 'upgrade-dsh.52' '[1/6] Checking Portable runtime...')
    $NodeInfo = Get-PortableNodeInfo $Node
    $NpmVersion = (& $Npm --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'upgrade-dsh.53' 'Portable npm version check failed.') }
    Write-Host (Get-PortableText 'upgrade-dsh.54' 'Node {0} ({1}), npm {2}' @(($($NodeInfo.version)), ($($NodeInfo.arch)), ($NpmVersion)))

    $CurrentVersion = Get-PackageVersion (Join-Path $Root 'node_modules\@deepseek-ai\dsh\package.json')
    Write-Host (Get-PortableText 'upgrade-dsh.55' 'Current DSH version: {0}' @(($(if ($CurrentVersion) { $CurrentVersion } else { 'not detected' }))))
    if ($ReinstallCurrent) {
        if (!$CurrentVersion) { throw (Get-PortableText 'upgrade-dsh.56' 'Could not determine which installed version to reinstall.') }
        $Version = $CurrentVersion
    }

    $SemverPath = Find-SemverModule -PortableRoot $Root -ProfileDirectory $Profile
    $HelperFile = Join-Path $Root 'cache\dsh-updater-helper.cjs'

    $HelperSource = @'
const fs = require("fs");
const semver = require(process.argv[2]);
const mode = process.argv[3];
const inputPath = process.argv[4];
const { readJson } = require(process.argv[5]);
const input = readJson(inputPath);

function isCompatible(manifest, targetVersion) {
  if (!manifest || !semver.valid(targetVersion)) return false;

  const accepts = range => typeof range === "string" && range.trim() !== "" &&
    semver.satisfies(targetVersion, range, { includePrerelease: true });
  const engines = manifest.engines || {};
  if (Object.hasOwn(engines, "dsh")) return accepts(engines.dsh);

  const workspacePeers = new Set(["workspace:^", "workspace:~", "workspace:*"]);
  return Object.entries(manifest.peerDependencies || {}).every(([name, range]) =>
    (name !== "@deepseek-ai/dsh" && !name.startsWith("@deepseek-ai/dsh-")) ||
    workspacePeers.has(range) || accepts(range)
  );
}

function isDshBundle(manifest) {
  if (!manifest || !semver.valid(manifest.version)) return false;
  const peers = manifest.peerDependencies || {};
  return !!(manifest.engines?.dsh || manifest.dsh?.bundle || Object.keys(peers).some(name =>
    name === "@deepseek-ai/dsh" || name.startsWith("@deepseek-ai/dsh-")
  ));
}

function isCompatibleBundle(manifest, targetVersion) {
  return isDshBundle(manifest) && isCompatible(manifest, targetVersion);
}

if (mode === "sort-versions") {
  const raw = input.versions || [];
  const candidates = Array.isArray(raw)
    ? raw
    : (typeof raw === "string"
        ? (raw.match(/\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?/g) || [])
        : []);
  const versions = [...new Set(candidates.map(v => String(v)).filter(v => semver.valid(v)))];
  versions.sort(semver.rcompare);
  process.stdout.write(JSON.stringify(versions));
} else if (mode === "candidate-order") {
  const versions = [...new Set(input.versions)].filter(version => semver.valid(version)).sort(semver.rcompare);
  const newest = versions.slice(0, input.limit);
  process.stdout.write(JSON.stringify({ count: versions.length, candidates: [
    ...newest.filter(version => semver.prerelease(version) === null),
    ...newest.filter(version => semver.prerelease(version) !== null)
  ] }));
} else if (mode === "fallback-order") {
  const raw = input.versions || [];
  const found = Array.isArray(raw)
    ? raw
    : (typeof raw === "string" ? (raw.match(/\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?/g) || []) : []);
  const versions = [...new Set(found.map(v => String(v)))].filter(version =>
    semver.valid(version) && semver.lt(version, input.before) &&
    (!input.after || !semver.valid(input.after) || semver.gt(version, input.after))
  ).sort(semver.rcompare);
  const newest = versions.slice(0, input.limit || 30);
  process.stdout.write(JSON.stringify({ count: versions.length, candidates: [
    ...newest.filter(version => semver.prerelease(version) === null),
    ...newest.filter(version => semver.prerelease(version) !== null)
  ] }));
} else if (mode === "check-plugin-candidate") {
  process.stdout.write(JSON.stringify({ compatible: isCompatibleBundle(input.manifest, input.targetVersion) }));
} else if (mode === "plan-plugins") {
  const results = (input.plugins || []).map(plugin => {
    const currentVersion = plugin.currentVersion || null;
    const currentCompatible = isCompatible(plugin.currentManifest, input.targetVersion);

    if (plugin.lookupError) {
      return {
        name: plugin.name,
        currentVersion,
        action: "unknown",
        currentCompatible,
        reason: plugin.lookupError
      };
    }

    const manifests = Array.isArray(plugin.manifests) ? plugin.manifests : [];
    const compatible = manifests.filter(m => isCompatibleBundle(m, input.targetVersion));

    if (compatible.length === 0 && plugin.inspectionIncomplete && !currentCompatible) {
      return {
        name: plugin.name,
        currentVersion,
        action: "unknown",
        currentCompatible,
        reason: "Version inspection was incomplete; no compatible release was confirmed, so the bundle will not be disabled automatically."
      };
    }

    const stable = compatible.filter(m => semver.prerelease(m.version) === null);
    const pool = (stable.length ? stable : compatible)
      .sort((a, b) => semver.rcompare(a.version, b.version));

    if (pool.length === 0) {
      return {
        name: plugin.name,
        currentVersion,
        action: currentCompatible ? "keep" : "disable",
        currentCompatible,
        candidateVersion: null,
        reason: currentCompatible
          ? "Registry has no compatible candidate, but the installed version declares compatibility."
          : "No registry version declares compatibility with the selected DSH version."
      };
    }

    const candidateVersion = pool[0].version;
    const currentIsValid = currentVersion && semver.valid(currentVersion);
    const currentIsAtLeastCandidate =
      currentIsValid && semver.gte(currentVersion, candidateVersion);

    if (currentCompatible && currentIsAtLeastCandidate) {
      return {
        name: plugin.name,
        currentVersion,
        candidateVersion,
        action: "keep",
        currentCompatible,
        reason: "Installed version is compatible and is not older than the best compatible registry version."
      };
    }

    return {
      name: plugin.name,
      currentVersion,
      candidateVersion,
      action: "update",
      currentCompatible,
      reason: currentCompatible
        ? "A newer compatible version is available."
        : "The installed version is incompatible; a compatible version is available."
    };
  });

  process.stdout.write(JSON.stringify(results));
} else if (mode === "disable-bundles") {
  const file = input.profileFile;
  const pkg = readJson(file);
  if (!pkg.dsh || !pkg.dsh.profile || !Array.isArray(pkg.dsh.profile.bundles)) {
    throw new Error("Profile manifest has no dsh.profile.bundles array.");
  }

  const names = new Set(input.names || []);
  const before = pkg.dsh.profile.bundles;
  pkg.dsh.profile.bundles = before.filter(name => !names.has(name));

  fs.writeFileSync(file, JSON.stringify(pkg, null, 2) + "\n", "utf8");
  process.stdout.write(JSON.stringify({
    disabled: before.filter(name => names.has(name)),
    remaining: pkg.dsh.profile.bundles
  }));
} else {
  throw new Error("Unknown helper mode: " + mode);
}
'@

    Write-Utf8NoBom -Path $HelperFile -Content $HelperSource

    if ($SemverPath) {
        $SemverTest = & $Node -e "const s=require(process.argv[1]); process.stdout.write(s.valid('0.2.1-rc.4') || '');" $SemverPath
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($SemverTest | Out-String))) {
            $SemverPath = $null
        }
    }

    Write-Host ''
    if ($PluginsOnly) {
        $SelectedVersion = $CurrentVersion
        $SemverReady = [bool]$SemverPath
        Write-Host (Get-PortableText 'upgrade-dsh.57' '[2/6] Using installed DSH {0} for Profile plugin updates.' @(($CurrentVersion)))
    } else {
        Write-Host (Get-PortableText 'upgrade-dsh.58' '[2/6] Retrieving all published DSH versions from npm...')
        $VersionOutput = & $Npm view '@deepseek-ai/dsh' versions --json --silent 2>&1
        $VersionExit = $LASTEXITCODE
        if ($VersionExit -ne 0) {
            throw (Get-PortableText 'upgrade-dsh.59' 'Could not retrieve DSH versions from npm: {0}' @(($($VersionOutput | Out-String))))
        }

        $VersionRaw = ($VersionOutput | Out-String).Trim()
        try {
            $ParsedVersions = ConvertFrom-Json -InputObject $VersionRaw -ErrorAction Stop
        } catch {
            $ParsedVersions = $VersionRaw
        }

        $PublishedVersions = @(ConvertTo-VersionList -Value $ParsedVersions)
        if ($PublishedVersions.Count -eq 0) {
            $PublishedVersions = @(ConvertTo-VersionList -Value $VersionRaw)
        }
        if ($PublishedVersions.Count -eq 0) {
            $DiagnosticFile = Join-Path $Root 'cache\dsh-npm-versions-raw.txt'
            Write-Utf8NoBom -Path $DiagnosticFile -Content $VersionRaw
            throw (Get-PortableText 'upgrade-dsh.60' 'npm returned no usable DSH version strings. Raw output saved to: {0}' @(($DiagnosticFile)))
        }

        Write-Host ((Get-PortableText 'upgrade-dsh.61' 'npm returned {0} distinct version entries after normalization.') -f $PublishedVersions.Count)

        $SortedVersions = @()
        $SemverReady = $false

        if ($SemverPath) {
            Write-Host (Get-PortableText 'upgrade-dsh.62' 'SemVer module: {0}' @(($SemverPath)))
            $SortInput = Join-Path $Root 'cache\dsh-versions-input.json'
            Write-Utf8NoBom -Path $SortInput -Content (ConvertTo-Json -InputObject @{ versions = @($PublishedVersions) } -Depth 10 -Compress)

            try {
                $SortResult = Invoke-NodeHelper -NodeExe $Node -HelperFile $HelperFile `
                    -SemverPath $SemverPath -Mode 'sort-versions' -InputFile $SortInput

                $SortedVersions = @($SortResult | ForEach-Object {
                    if ($null -ne $_) { [string]$_ }
                } | Where-Object { ![string]::IsNullOrWhiteSpace($_) })

                if ($SortedVersions.Count -gt 0 -and $SortedVersions.Count -eq $PublishedVersions.Count) {
                    $SemverReady = $true
                    Write-Host ((Get-PortableText 'upgrade-dsh.63' 'SemVer successfully sorted {0} versions.') -f $SortedVersions.Count)
                } else {
                    Write-Warning ((Get-PortableText 'upgrade-dsh.64' 'SemVer sorting returned {0} entries for {1} published versions.') -f `
                        $SortedVersions.Count, $PublishedVersions.Count)
                }
            } catch {
                Write-Warning (Get-PortableText 'upgrade-dsh.65' 'SemVer sorting failed: {0}' @(($($_.Exception.Message))))
            }
        } else {
            Write-Warning (Get-PortableText 'upgrade-dsh.66' 'Could not locate the semver module.')
        }

        if (!$SemverReady) {
            # Safe display fallback: use the complete list returned by npm.
            # npm registry order is retained; no compatibility decisions are made
            # from this fallback ordering.
            $SortedVersions = @($PublishedVersions | ForEach-Object {
                if ($null -ne $_) { [string]$_ }
            } | Where-Object { ![string]::IsNullOrWhiteSpace($_) })

            if ($SortedVersions.Count -eq 0) {
                throw (Get-PortableText 'upgrade-dsh.67' 'npm returned no usable version strings. Check npm registry access and the saved diagnostic files under cache.')
            }

            Write-Warning (Get-PortableText 'upgrade-dsh.68' 'Displaying the npm registry version order as a fallback. Automatic plugin compatibility checks will be skipped because SemVer sorting was not verified.')
        }

        if (![string]::IsNullOrWhiteSpace($Version)) {
            if ($SortedVersions -notcontains $Version) {
                throw (Get-PortableText 'upgrade-dsh.69' 'Requested DSH version ''{0}'' was not found in the npm version list.' @(($Version)))
            }
            $SelectedVersion = $Version
        } else {
            Write-Host ''
            if ($SemverReady) {
                Write-Host (Get-PortableText 'upgrade-dsh.70' 'Available DSH versions (newest first):')
            } else {
                Write-Host (Get-PortableText 'upgrade-dsh.71' 'Available DSH versions (npm registry order; sorting could not be verified):')
            }
            for ($i = 0; $i -lt $SortedVersions.Count; $i++) {
                $Marker = if ($SortedVersions[$i] -eq $CurrentVersion) { (Get-PortableText 'upgrade.installed-marker' '  [installed]') } else { '' }
                Write-Host (' {0,3}. {1}{2}' -f ($i + 1), $SortedVersions[$i], $Marker)
            }

            Write-Host ''
            $Selection = Read-Host (Get-PortableText 'upgrade-dsh.72' 'Enter a version number or exact version (0 to cancel)')
            if ($Selection -eq '0') {
                Write-Host (Get-PortableText 'upgrade-dsh.73' 'Upgrade canceled.')
                return
            }

            if ($Selection -match '^\d+$') {
                $Index = [int]$Selection - 1
                if ($Index -lt 0 -or $Index -ge $SortedVersions.Count) {
                    throw (Get-PortableText 'upgrade-dsh.74' 'The selected version number is outside the list.')
                }
                $SelectedVersion = [string]$SortedVersions[$Index]
            } elseif ($SortedVersions -contains $Selection) {
                $SelectedVersion = $Selection
            } else {
                throw (Get-PortableText 'upgrade-dsh.75' 'Version ''{0}'' is not in the published version list.' @(($Selection)))
            }
        }

        Write-Host ''
        Write-Host (Get-PortableText 'upgrade-dsh.76' 'Selected DSH version: {0}' @(($SelectedVersion)))
        if ($SelectedVersion -eq $CurrentVersion -and !$ReinstallCore -and !$NodeVersion) {
            if ($SkipPlugins) {
                Write-Host (Get-PortableText 'upgrade-dsh.77' 'DSH {0} is already installed. Use -ReinstallCore to reinstall it.' @(($CurrentVersion)))
                return
            }
            $PluginsOnly = $true
            Write-Host (Get-PortableText 'upgrade-dsh.78' '[CORE] DSH {0} is already installed. Continuing with Profile plugins only.' @(($CurrentVersion)))
        }
    }

    $RuntimePlan = $null
    if ($PluginsOnly) {
        if (!$CurrentVersion) { throw (Get-PortableText 'upgrade-dsh.79' 'Could not determine the installed DSH version.') }
        Assert-PortableDsh $Node $Root $CurrentVersion
    }
    if (!$SemverPath) { throw (Get-PortableText 'upgrade-dsh.80' 'Portable semver is unavailable. Cannot check the selected update.') }

    $DoPluginScan = $false
    if (!$SkipPlugins) {
        if ($PluginsOnly -or $Yes) {
            $DoPluginScan = $true
        } else {
            $PluginAnswer = Read-Host (Get-PortableText 'upgrade-dsh.81' 'Pre-check and update compatible third-party Profile bundles too? [Y/n]')
            $DoPluginScan = ($PluginAnswer -notmatch '^(n|no)$')
        }
    }

    $NeedsProfileRepair = $false
    if ($DoPluginScan) {
        if (!$SemverReady -or !(Test-Path -LiteralPath $Pnpm -PathType Leaf)) {
            $ProfileProblem = (Get-PortableText 'upgrade-dsh.82' 'Plugin compatibility checks require verified semver and Portable pnpm.')
            if ($PluginsOnly) { throw $ProfileProblem }
            Write-Warning (Get-PortableText 'upgrade-dsh.83' '{0} Skipping plugin checks and continuing with the core upgrade plan.' @(($ProfileProblem)))
            $DoPluginScan = $false
            $PluginUpdateFailed = $true
        } else {
            # Lock repair no longer goes through DSH's compatibility gate, so it can
            # safely fix lock-only drift before scanning even while old plugins are
            # still installed. If manifest and installed versions truly disagree,
            # this returns false and the scan selects exact pins for recovery.
            $NeedsProfileRepair = !(Initialize-UpgradeProfile)
        }
    }

    if (!$PluginsOnly) {
        $UpgradeStage = @{ path = (Join-Path $CacheDir ('.dsh-core-upgrade-' + [Guid]::NewGuid().ToString('N'))); retain = $false }
        New-Item -ItemType Directory -Path $UpgradeStage.path | Out-Null
        $PlanInput = @{
            node = $NodeInfo.version
            npm = $NpmVersion
            arch = $NodeInfo.arch
            target = $SelectedVersion
            requested = ($NodeVersion -replace '^v', '')
        }
        $RuntimePlan = Resolve-PortableCorePlan $Root $Node $SemverPath $UpgradeStage.path $PlanInput $NodeZip
    }

    $PluginPlan = @()
    $DisableBundles = @()
    $ManualDisable = @()

    if ($DoPluginScan) {
        Write-Host ''
        Write-Host (Get-PortableText 'upgrade-dsh.84' '[3/6] Checking third-party plugin compatibility...')

        $ProfileManifest = Get-PackageManifest $ProfilePackage
        $RegistrySpecs = @{}
        foreach ($Field in 'dependencies', 'devDependencies', 'optionalDependencies') {
            foreach ($Entry in $ProfileManifest.$Field.PSObject.Properties) {
                if ($Entry.Name -match '^(?:@[a-z0-9_][a-z0-9_.-]*/)?[a-z0-9_][a-z0-9_.-]*$' -and
                    $Entry.Value -is [string] -and $Entry.Value -match '^[a-z0-9.*~^<>=| +_-]+$') {
                    $RegistrySpecs[$Entry.Name] = $Entry.Value
                }
            }
        }
        $Bundles = @(Get-InstalledProfileBundles -ProfileDirectory $Profile | Where-Object { $_ -notlike '@deepseek-ai/*' })
        if ($NeedsProfileRepair) {
            # Recovery validates all direct packages, including plugins absent from the enabled bundle list.
            foreach ($Name in @($RegistrySpecs.Keys | Sort-Object)) {
                if ($Name -in $Bundles -or $Name -like '@deepseek-ai/*') { continue }
                $Manifest = Get-PackageManifest (Get-ProfilePackagePath -ProfileDirectory $Profile -PackageName $Name)
                $DshPeer = @($Manifest.peerDependencies.PSObject.Properties.Name | Where-Object { $_ -match '^@deepseek-ai/dsh(?:-|$)' }).Count -gt 0
                if ($Manifest.engines.dsh -or $Manifest.dsh.bundle -or $DshPeer) { $Bundles += $Name }
            }
        }
        $ScanRetryCount = 0
        do {
        $PluginInputs = @()
        $BundleIndex = 0
        $ScanClock = [Diagnostics.Stopwatch]::StartNew()
        foreach ($BundleName in $Bundles) {
            $BundleIndex++
            $LocalManifestFile = Get-ProfilePackagePath -ProfileDirectory $Profile -PackageName $BundleName
            $LocalManifest = Get-PackageManifest $LocalManifestFile
            if (!$RegistrySpecs.ContainsKey($BundleName)) {
                Write-Host (Get-PortableText 'upgrade-dsh.85' '[SKIP] {0} (preserving its existing dependency source)' @(($BundleName)))
                continue
            }

            $CurrentPluginVersion = [string]$LocalManifest.version
            $CurrentManifest = if ($LocalManifest) { @{ engines = $LocalManifest.engines; peerDependencies = $LocalManifest.peerDependencies } }
            $BundleClock = [Diagnostics.Stopwatch]::StartNew()
            $InstalledLabel = if ($CurrentPluginVersion) { "$BundleName@$CurrentPluginVersion" } else { "$BundleName (installed version unavailable)" }
            Write-Host (Get-PortableText 'upgrade-dsh.86' '[SCAN {0}/{1}] {2} - listing published versions...' @(($BundleIndex), ($($Bundles.Count)), ($InstalledLabel)))

            # pnpm view <pkg>@* only resolves the highest matching version.
            # Ask for the full version list, then inspect each exact version.
            Push-Location $Profile
            try {
                $VersionOutput = & $Pnpm view $BundleName versions --json
                $VersionExit = $LASTEXITCODE
            } finally {
                Pop-Location
            }

            if ($VersionExit -ne 0) {
                $PluginInputs += [pscustomobject]@{
                    name = $BundleName
                    currentVersion = $CurrentPluginVersion
                    currentManifest = $CurrentManifest
                    manifests = @()
                    lookupError = "Could not list published versions: $(($VersionOutput | Out-String).Trim())"
                    inspectionIncomplete = $true
                    retryableCheck = $true
                }
                continue
            }

            try {
                $PluginVersionRaw = ($VersionOutput | Out-String).Trim()
                try {
                    $ParsedPluginVersions = ConvertFrom-Json -InputObject $PluginVersionRaw -ErrorAction Stop
                } catch {
                    $ParsedPluginVersions = $PluginVersionRaw
                }

                $PublishedPluginVersions = @(ConvertTo-VersionList -Value $ParsedPluginVersions)
                if ($PublishedPluginVersions.Count -eq 0) {
                    $PublishedPluginVersions = @(ConvertTo-VersionList -Value $PluginVersionRaw)
                }
                if ($PublishedPluginVersions.Count -eq 0) {
                    throw (Get-PortableText 'upgrade-dsh.87' 'No usable version strings were returned for {0}.' @(($BundleName)))
                }

                $ScanInput = Join-Path $CacheDir 'dsh-plugin-scan-input.json'
                $InspectionLimit = 50
                Write-Utf8NoBom -Path $ScanInput -Content (ConvertTo-Json -InputObject @{
                    versions = $PublishedPluginVersions
                    limit = $InspectionLimit
                } -Depth 10 -Compress)
                $Order = Invoke-NodeHelper -NodeExe $Node -HelperFile $HelperFile `
                    -SemverPath $SemverPath -Mode 'candidate-order' -InputFile $ScanInput
                $SortedPluginVersions = @($Order.candidates)
                $InspectionIncomplete = ($Order.count -gt $InspectionLimit)
                if (!$Order.count) { throw (Get-PortableText 'upgrade-dsh.88' 'No valid registry versions were returned for {0}.' @(($BundleName))) }

                $CleanManifests = @()
                $MetadataErrors = @()

                $VersionIndex = 0
                Write-Host (Get-PortableText 'upgrade-dsh.89' '[SCAN {0}/{1}] Checking up to {2} versions of {3}, stable releases first.' @(($BundleIndex), ($($Bundles.Count)), ($($SortedPluginVersions.Count)), ($BundleName)))
                foreach ($PluginVersion in $SortedPluginVersions) {
                    $VersionIndex++
                    $ExactSpec = "$BundleName@$PluginVersion"
                    Write-Progress -Id 3 -Activity (Get-PortableText 'upgrade-dsh.90' 'Checking third-party bundles') `
                        -Status (Get-PortableText 'upgrade-dsh.91' 'Bundle {0}/{1}, release {2}/{3}: {4}' @((${BundleIndex}), ($($Bundles.Count)), (${VersionIndex}), ($($SortedPluginVersions.Count)), ($ExactSpec))) `
                        -PercentComplete ([int](100 * ($BundleIndex - 1 + ($VersionIndex - 1) / $SortedPluginVersions.Count) / $Bundles.Count))
                    if ($VersionIndex -gt 1 -and ($VersionIndex - 1) % 10 -eq 0) {
                        Write-Host (Get-PortableText 'upgrade-dsh.92' '[SCAN {0}/{1}] Checked {2}/{3} versions of {4} ({5:mm\:ss}).' @($BundleIndex, $Bundles.Count, ($VersionIndex - 1), $SortedPluginVersions.Count, $BundleName, $BundleClock.Elapsed))
                    }
                    Push-Location $Profile
                    try {
                        $ExactOutput = & $Pnpm view $ExactSpec version engines peerDependencies dsh --json
                        $ExactExit = $LASTEXITCODE
                    } finally {
                        Pop-Location
                    }

                    if ($ExactExit -ne 0) {
                        $MetadataErrors += "$ExactSpec : $(($ExactOutput | Out-String).Trim())"
                        continue
                    }

                    try {
                        $ExactRaw = ($ExactOutput | Out-String).Trim()
                        $ExactManifest = ConvertFrom-Json -InputObject $ExactRaw
                        if (!$ExactManifest -or $ExactManifest.version -cne $PluginVersion) {
                            throw (Get-PortableText 'upgrade-dsh.93' 'Expected metadata for version {0}.' @(($PluginVersion)))
                        }
                        $CleanManifests += $ExactManifest
                        Write-Utf8NoBom -Path $ScanInput -Content (ConvertTo-Json -InputObject @{
                            manifest = $ExactManifest
                            targetVersion = $SelectedVersion
                        } -Depth 100 -Compress)
                        $Check = Invoke-NodeHelper -NodeExe $Node -HelperFile $HelperFile `
                            -SemverPath $SemverPath -Mode 'check-plugin-candidate' -InputFile $ScanInput
                        if ($Check.compatible) {
                            Write-Host (Get-PortableText 'upgrade-dsh.94' '[SCAN {0}/{1}] Found {2} after {3} exact version queries.' @(($BundleIndex), ($($Bundles.Count)), ($ExactSpec), ($VersionIndex)))
                            break
                        }
                    } catch {
                        $MetadataErrors += "$ExactSpec : invalid metadata ($($_.Exception.Message))"
                    }
                }

                $LookupError = $null
                if ($CleanManifests.Count -eq 0 -and
                    ($MetadataErrors.Count -gt 0 -or $InspectionIncomplete)) {
                    $LookupError = 'Version inspection was incomplete; no safe compatibility conclusion can be made. ' +
                        (($MetadataErrors | Select-Object -First 3) -join ' | ')
                }

                $PluginInputs += [pscustomobject]@{
                    name = $BundleName
                    currentVersion = $CurrentPluginVersion
                    currentManifest = $CurrentManifest
                    manifests = $CleanManifests
                    lookupError = $LookupError
                    inspectionIncomplete = ($InspectionIncomplete -or $MetadataErrors.Count -gt 0)
                    retryableCheck = ($MetadataErrors.Count -gt 0)
                }
            } catch {
                $PluginInputs += [pscustomobject]@{
                    name = $BundleName
                    currentVersion = $CurrentPluginVersion
                    currentManifest = $CurrentManifest
                    manifests = @()
                    lookupError = "Could not inspect registry versions: $($_.Exception.Message)"
                    inspectionIncomplete = $true
                    retryableCheck = $true
                }
            }
        }

        Write-Progress -Id 3 -Activity (Get-PortableText 'upgrade-dsh.95' 'Checking third-party bundles') -Completed
        Write-Host ((Get-PortableText 'upgrade-dsh.96' '[SCAN] Inspected {0} third-party bundles in {1:mm\:ss}.') -f $PluginInputs.Count, $ScanClock.Elapsed)
        $FailedPluginChecks = @($PluginInputs | Where-Object retryableCheck)
        if ($FailedPluginChecks.Count -eq 0 -or $Yes -or $ScanRetryCount -ge 2) { break }
        Write-Warning (Get-PortableText 'upgrade-dsh.182' 'Some third-party plugin checks did not finish or returned errors ({0}).' @(($FailedPluginChecks.Count)))
        foreach ($FailedCheck in $FailedPluginChecks) {
            $CheckIssue = if ($FailedCheck.lookupError) { $FailedCheck.lookupError } else { Get-PortableText 'upgrade-dsh.186' 'Some published versions could not be inspected.' }
            Write-Host "  - $($FailedCheck.name): $CheckIssue"
        }
        $RetryCheck = Read-Host (Get-PortableText 'upgrade-dsh.183' 'Retry these plugin checks before continuing with the update? [Y/n]')
        if ($RetryCheck -match '^(n|no)$') { break }
        if ($RetryCheck -notmatch '^(?:y|yes)?$') { break }
        $ScanRetryCount++
        Write-Host (Get-PortableText 'upgrade-dsh.184' 'Re-running third-party plugin compatibility checks (retry {0}/{1})...' @(($ScanRetryCount), (2)))
        } while ($true)
        $PlanInput = Join-Path $Root 'cache\dsh-plugin-plan-input.json'
        Write-Utf8NoBom -Path $PlanInput -Content (ConvertTo-Json -InputObject @{
            targetVersion = $SelectedVersion
            plugins = $PluginInputs
        } -Depth 100 -Compress)

        $PlanOutput = Invoke-NodeHelper -NodeExe $Node -HelperFile $HelperFile -SemverPath $SemverPath -Mode 'plan-plugins' -InputFile $PlanInput
        $PluginPlan = @($PlanOutput)

        Write-Host ''
        Write-Host (Get-PortableText 'upgrade-dsh.97' 'Plugin compatibility plan:')
        foreach ($Item in $PluginPlan) {
            switch ($Item.action) {
                'update' {
                    if ($Item.currentVersion) {
                        Write-Host ((Get-PortableText 'upgrade-dsh.98' ' [UPDATE]  {0}: {1} -> {2}') -f $Item.name, $Item.currentVersion, $Item.candidateVersion) -ForegroundColor Green
                    } else {
                        Write-Host ((Get-PortableText 'upgrade-dsh.99' ' [INSTALL] {0}@{1} (installed version unavailable)') -f $Item.name, $Item.candidateVersion) -ForegroundColor Green
                    }
                }
                'keep' {
                    Write-Host ((Get-PortableText 'upgrade-dsh.100' ' [KEEP]    {0}@{1}') -f $Item.name, $Item.currentVersion)
                }
                'disable' {
                    Write-Host ((Get-PortableText 'upgrade-dsh.101' ' [DISABLE] {0}@{1} - no compatible version; will be deselected after core upgrade') -f $Item.name, $Item.currentVersion) -ForegroundColor Yellow
                    if (Test-ManualPatchReference -Root $Root -PackageName $Item.name) {
                        $ManualDisable += [string]$Item.name
                    } else {
                        $DisableBundles += [string]$Item.name
                    }
                }
                default {
                    Write-Host ((Get-PortableText 'upgrade-dsh.102' ' [UNKNOWN] {0}@{1} - {2}') -f $Item.name, $Item.currentVersion, $Item.reason) -ForegroundColor Yellow
                }
            }
        }

        if ($ManualDisable.Count -gt 0) {
            Write-Warning (Get-PortableText 'upgrade-dsh.103' 'Some incompatible bundles are also referenced by a user patch. They will NOT be edited automatically:')
            $ManualDisable | ForEach-Object { Write-Host "  - $_" }
            Write-Warning (Get-PortableText 'upgrade-dsh.104' 'Disable these entries manually in the DSH Plugins page after the upgrade; a profile bundle toggle alone may not override a user patch.')
        }
    } else {
        Write-Host ''
        Write-Host (Get-PortableText 'upgrade-dsh.105' '[3/6] Skipping third-party plugin compatibility checks.')
    }

    $RecoveryPins = @()
    if ($DoPluginScan -and $NeedsProfileRepair) {
        $Unmatched = @()
        foreach ($Item in $PluginPlan) {
            if (!$RegistrySpecs.ContainsKey([string]$Item.name)) { continue }
            $PinVersion = if ($Item.action -eq 'update') { $Item.candidateVersion }
                elseif ($Item.currentCompatible) { $Item.currentVersion }
            if (!$PinVersion) {
                $Unmatched += $Item.name
                continue
            }
            $RecoveryPins += @{ name = $Item.name; previous = $RegistrySpecs[$Item.name]; version = $PinVersion }
        }
        if ($Unmatched.Count) {
            throw (Get-PortableText 'upgrade-dsh.106' 'No compatible version was confirmed for these Profile dependencies: {0}. Profile recovery has not started.' @(($($Unmatched -join ', '))))
        }
    }

    Write-Host ''
    Write-Host (Get-PortableText 'upgrade-dsh.107' 'Upgrade plan:')
    if ($PluginsOnly) {
        Write-Host (Get-PortableText 'upgrade-dsh.108' '  Profile plugins for installed DSH {0}' @(($SelectedVersion)))
    } elseif ($RuntimePlan.needsRuntime) {
        Write-Host (Get-PortableText 'upgrade-dsh.109' '  DSH: {0} -> {1}' @(($CurrentVersion), ($SelectedVersion)))
        Write-Host (Get-PortableText 'upgrade-dsh.110' '  Portable Node: {0} -> {1} ({2}); npm {3} -> {4}' @(($($NodeInfo.version)), ($($RuntimePlan.candidate.node)), ($($NodeInfo.arch)), ($NpmVersion), ($($RuntimePlan.candidate.npm))))
    } else {
        Write-Host (Get-PortableText 'upgrade-dsh.111' '  DSH: {0} -> {1}' @(($CurrentVersion), ($SelectedVersion)))
        Write-Host (Get-PortableText 'upgrade-dsh.112' '  Portable Node: {0} and npm {1} satisfy the resolved dependency requirements.' @(($($NodeInfo.version)), ($NpmVersion)))
    }
    if ($DoPluginScan) {
        $UpdateCount = @($PluginPlan | Where-Object { $_.action -eq 'update' }).Count
        Write-Host (Get-PortableText 'upgrade-dsh.113' '  Compatible plugin updates: {0}' @(($UpdateCount)))
        if ($NeedsProfileRepair) { Write-Host (Get-PortableText 'upgrade-dsh.114' '  Exact versions selected for Profile recovery: {0}' @(($($RecoveryPins.Count)))) }
        Write-Host (Get-PortableText 'upgrade-dsh.115' '  Bundles to disable: {0}' @(($($DisableBundles.Count))))
        Write-Host (Get-PortableText 'upgrade-dsh.116' '  Manual disable review: {0}' @(($($ManualDisable.Count))))
    } else {
        Write-Host (Get-PortableText 'upgrade-dsh.117' '  Plugins: unchanged')
    }

    if (!$Yes) {
        Write-Host ''
        if ($DisableBundles.Count -gt 0 -or $ManualDisable.Count -gt 0) {
            Write-Warning (Get-PortableText 'upgrade-dsh.118' 'One or more plugins have no compatible version for the selected DSH release.')
            $Confirm = Read-Host (Get-PortableText 'upgrade-dsh.119' 'Continue: update compatible plugins and disable incompatible bundles? [Y/N]')
            if ($Confirm -notmatch '^(y|yes)$') {
                Write-Host (Get-PortableText 'upgrade-dsh.120' 'Canceled the planned upgrade.')
                return
            }
        } else {
            $Confirm = Read-Host (Get-PortableText 'upgrade-dsh.121' 'Continue with this upgrade? [Y/n]')
            if ($Confirm -match '^(n|no)$') {
                Write-Host (Get-PortableText 'upgrade-dsh.122' 'Canceled the planned upgrade.')
                return
            }
        }
    }

    Write-Host ''
    Write-Host (Get-PortableText 'upgrade-dsh.123' '[4/6] Creating upgrade backup...')
    Assert-PortableIntegrity $Root
    Backup-PortableIntegrity $Root
    $Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    Assert-UpgradePathLocal (Join-Path $Root 'backup')
    $Backup = Join-Path $Root ('backup\upgrade-' + $Stamp + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    $RootBackup = Join-Path $Backup 'root'
    $ProfileBackup = Join-Path $Backup 'profile'
    New-Item -ItemType Directory -Force -Path $RootBackup, $ProfileBackup | Out-Null

    Backup-IfPresent $RootPackage $RootBackup
    Backup-IfPresent (Join-Path $Root 'package-lock.json') $RootBackup
    Backup-IfPresent $ProfilePackage $ProfileBackup
    Backup-IfPresent (Join-Path $Profile 'pnpm-lock.yaml') $ProfileBackup
    Backup-IfPresent (Join-Path $Profile 'pnpm-workspace.yaml') $ProfileBackup
    Backup-IfPresent (Join-Path $Profile 'cordis.patch.yml') $ProfileBackup
    Backup-IfPresent (Join-Path $Profile 'compatibility.json') $ProfileBackup
    Backup-IfPresent (Join-Path $Profile 'node_modules\.modules.yaml') $ProfileBackup

    if ($PluginPlan.Count -gt 0) {
        $PlanBackup = Join-Path $Backup 'plugin-update-plan.json'
        Write-Utf8NoBom -Path $PlanBackup -Content (ConvertTo-Json -InputObject $PluginPlan -Depth 100)
    }

    Write-Host (Get-PortableText 'upgrade-dsh.124' 'Backup directory: {0}' @(($Backup)))

    if (!$PluginsOnly) {
        $StagedNode = $null
        $InstallNode = Split-Path -Parent $Node
        if ($RuntimePlan.needsRuntime) {
            $StagedNode = Prepare-PortableNode $UpgradeStage.path $RuntimePlan.candidate $NodeZip
            $InstallNode = $StagedNode
        }
        Install-StagedPortableCore $UpgradeStage.path $InstallNode $SelectedVersion
    }

    Write-Host ''
    if ($PluginsOnly) {
        Write-Host (Get-PortableText 'upgrade-dsh.125' '[5/6] Applying Profile plugin updates...')
    } else {
        Write-Host (Get-PortableText 'upgrade-dsh.126' '[5/6] Upgrading DSH core...')
        $ExtensionNode = if ($RuntimePlan.candidate) { Join-Path $StagedNode 'node.exe' } else { $Node }
        & $ExtensionNode (Join-Path $PSScriptRoot 'portable-extensions.cjs') doctor $Root
        if ($LASTEXITCODE -ne 0) { Write-Warning 'External extension checks need attention. See the [EXTENSIONS] message above.' }
        Switch-PortableCore $Root $UpgradeStage.path $StagedNode $Backup $RuntimePlan.candidate $SelectedVersion $UpgradeStage
        $CoreUpgradeSucceeded = $true
        $SemverPath = Find-SemverModule -PortableRoot $Root -ProfileDirectory $Profile
        if ($DoPluginScan -and !$SemverPath) { throw (Get-PortableText 'upgrade-dsh.127' 'After activating DSH, semver is unavailable for Profile plugin verification.') }

        $InstalledVersion = Get-PackageVersion (Join-Path $Root 'node_modules\@deepseek-ai\dsh\package.json')
        if ($InstalledVersion -ne $SelectedVersion) {
            throw (Get-PortableText 'upgrade-dsh.128' 'DSH version verification failed. Expected {0}; found ''{1}''.' @(($SelectedVersion), ($InstalledVersion)))
        }

        $CoreUpgradeSucceeded = $true
        Write-Host (Get-PortableText 'upgrade-dsh.129' 'DSH core verified: {0}' @(($InstalledVersion))) -ForegroundColor Green

        Write-Host ''
        Write-Host (Get-PortableText 'upgrade-dsh.130' 'Checking npm install-script approvals...')
        $ScriptOutput = & $Npm install-scripts ls 2>&1
        $ScriptExit = $LASTEXITCODE
        if ($ScriptOutput) { $ScriptOutput | ForEach-Object { Write-Host $_ } }
        if ($ScriptExit -ne 0) { Write-Warning (Get-PortableText 'upgrade-dsh.131' 'npm install-scripts ls returned a non-zero exit code.') }
        Write-Host (Get-PortableText 'upgrade-dsh.132' 'The updater does not approve install scripts automatically.')
    }

    if ($DoPluginScan) {
        Write-Host ''
        Write-Host (Get-PortableText 'upgrade-dsh.133' 'Updating compatible Profile bundles with Portable pnpm...')

        if (!(Test-Path -LiteralPath $Pnpm)) {
            throw (Get-PortableText 'upgrade-dsh.134' 'Portable pnpm shim not found. DSH core is upgraded; plugin updates stopped.')
        }

        $FailedPlugins = @()
        $FinalPluginFailures = @()
        $RetryQueue = @()
        $MaxPluginRetries = 2
        $WorkspaceFile = Join-Path $Profile 'pnpm-workspace.yaml'

        # Initial pass: attempt every eligible plugin once before retrying any failures.
        $Updates = @($PluginPlan | Where-Object action -eq 'update')
        if ($NeedsProfileRepair) {
            $RecoveryPlanFile = Join-Path $Backup 'profile-recovery-plan.json'
            Write-Utf8NoBom -Path $RecoveryPlanFile -Content (ConvertTo-Json -InputObject @{
                targetVersion = $SelectedVersion
                pins = $RecoveryPins
            } -Depth 10)
            if (!(Initialize-UpgradeProfile -CompatibilityPlan $RecoveryPlanFile)) {
                throw (Get-PortableText 'upgrade-dsh.135' 'Web Profile repair did not complete. See the [PNPM] message above.')
            }
            # The recovery transaction verifies every exact version before it reports success.
            $Updates = @()
        }
        $InstallIndex = 0
        foreach ($Item in $Updates) {
            $InstallIndex++
            $Outcome = Invoke-PluginUpdateWithFallback -Item $Item -PnpmCmd $Pnpm -ProfileDirectory $Profile `
                -TargetVersion $SelectedVersion -NodeExe $Node -HelperFile $HelperFile -SemverPath $SemverPath -CacheDir $CacheDir `
                -InstallIndex $InstallIndex -UpdateCount $Updates.Count -NonInteractive:$Yes
            if ($Outcome.status -eq 'retry') {
                # Ordinary installation or verification failure: continue with the
                # remaining plugins, then retry this package in a later retry round.
                $RetryQueue += $Item
            } elseif ($Outcome.status -eq 'failed') {
                $FinalPluginFailures += [pscustomobject]@{ item = $Item; reason = $Outcome.reason }
            }
        }

        # Retry only after all first-pass plugin updates have been attempted.
        for ($RetryRound = 1; $RetryRound -le $MaxPluginRetries -and $RetryQueue.Count -gt 0; $RetryRound++) {
            Write-Host ''
            Write-Host (Get-PortableText 'upgrade-dsh.142' 'Plugin retry round {0} of {1}...' @(($RetryRound), ($MaxPluginRetries))) -ForegroundColor Cyan
            $NextRetryQueue = @()

            foreach ($Item in $RetryQueue) {
                $Outcome = Invoke-PluginUpdateWithFallback -Item $Item -PnpmCmd $Pnpm -ProfileDirectory $Profile `
                    -TargetVersion $SelectedVersion -NodeExe $Node -HelperFile $HelperFile -SemverPath $SemverPath -CacheDir $CacheDir `
                    -RetryRound $RetryRound -NonInteractive:$Yes
                if ($Outcome.status -eq 'retry' -and $RetryRound -lt $MaxPluginRetries) {
                    $NextRetryQueue += $Item
                } elseif ($Outcome.status -ne 'verified') {
                    $FinalPluginFailures += [pscustomobject]@{
                        item = $Item
                        reason = if ($Outcome.status -eq 'failed') { $Outcome.reason } else { "Installation still failed after $RetryRound retries." }
                    }
                }
            }

            $RetryQueue = $NextRetryQueue
        }

        # Anything still queued has exhausted the two additional retry attempts.
        foreach ($Item in $RetryQueue) {
            $FinalPluginFailures += [pscustomobject]@{
                item = $Item
                reason = "Installation did not complete after the initial attempt and $MaxPluginRetries retries."
            }
        }

        # Apply the existing safety behavior only to plugins that remain unresolved.
        foreach ($Failure in $FinalPluginFailures) {
            $Item = $Failure.item
            $FailedPlugins += [string]$Item.name
            Write-Warning (Get-PortableText 'upgrade-dsh.148' 'Final plugin failure: {0} - {1}' @(($($Item.name)), ($($Failure.reason))))

            if (!$Item.currentCompatible -and !(Test-ManualPatchReference -Root $Root -PackageName $Item.name)) {
                $DisableBundles += [string]$Item.name
            } elseif (!$Item.currentCompatible) {
                $ManualDisable += [string]$Item.name
            }
        }

        $PluginUpdateFailed = ($FinalPluginFailures.Count -gt 0)
        $DisableBundles = @($DisableBundles | Select-Object -Unique)
        if ($DisableBundles.Count -gt 0) {
            Write-Host ''
            Write-Host (Get-PortableText 'upgrade-dsh.149' 'Disabling incompatible bundles while retaining their installed files...')

            $DisableInput = Join-Path $Root 'cache\dsh-disable-bundles-input.json'
            Write-Utf8NoBom -Path $DisableInput -Content (ConvertTo-Json -InputObject @{
                profileFile = $ProfilePackage
                names = $DisableBundles
            } -Depth 20 -Compress)

            $DisableResult = Invoke-NodeHelper -NodeExe $Node -HelperFile $HelperFile -SemverPath $SemverPath -Mode 'disable-bundles' -InputFile $DisableInput
            foreach ($Name in @($DisableResult.disabled)) {
                Write-Host (Get-PortableText 'upgrade-dsh.150' '  Disabled bundle: {0}' @(($Name))) -ForegroundColor Yellow
            }
            $BundlesDisabled = $true
        } else {
            $BundlesDisabled = $true
        }

        if ($FailedPlugins.Count -gt 0) {
            Write-Warning (Get-PortableText 'upgrade-dsh.151' 'Some compatible plugin updates remain unresolved after retry processing. Their previous installed versions were retained where pnpm rolled back successfully.')
            $FailedPlugins | Select-Object -Unique | ForEach-Object { Write-Host "  - $_" }
        } else {
            Write-Host (Get-PortableText 'upgrade-dsh.152' 'All eligible third-party plugin updates were verified.') -ForegroundColor Green
        }
    } else {
        Write-Host ''
        Write-Host (Get-PortableText 'upgrade-dsh.153' 'Plugin updates were skipped.')
    }

    Write-Host ''
    Write-Host (Get-PortableText 'upgrade-dsh.154' '[6/6] Final verification...')
    Assert-PortableIntegrity $Root
    if ($DoPluginScan -and !(Initialize-UpgradeProfile -CheckOnly)) {
        if (!(Initialize-UpgradeProfile)) {
            Write-Warning (Get-PortableText 'upgrade-dsh.185' 'The Web Profile lockfile or dependencies could not be restored after plugin updates. Review the [PNPM] messages above.')
            $PluginUpdateFailed = $true
        }
    }
    & $Node (Join-Path $PSScriptRoot 'portable-extensions.cjs') doctor $Root
    if ($LASTEXITCODE -ne 0) { Write-Warning 'External extension checks need attention. See the [EXTENSIONS] message above.' }
    $FinalVersion = Get-PackageVersion (Join-Path $Root 'node_modules\@deepseek-ai\dsh\package.json')
    Write-Host (Get-PortableText 'upgrade-dsh.155' 'DSH version: {0}' @(($FinalVersion)))

    if ($FinalVersion -ne $SelectedVersion) {
        throw (Get-PortableText 'upgrade-dsh.156' 'Final DSH version does not match selected version ''{0}''.' @(($SelectedVersion)))
    }

    $RemainingBundles = @(Get-InstalledProfileBundles -ProfileDirectory $Profile)
    if ($DisableBundles.Count -gt 0) {
        foreach ($Name in $DisableBundles) {
            if ($RemainingBundles -contains $Name) {
                throw (Get-PortableText 'upgrade-dsh.157' 'Bundle ''{0}'' still appears enabled in dsh.profile.bundles.' @(($Name)))
            }
        }
    }

    Write-Host ''
    Write-Host '============================================================'
    if ($PluginUpdateFailed) {
        Write-Warning (Get-PortableText 'upgrade-dsh.158' 'DSH core upgrade completed, but one or more plugin updates need review.')
    } else {
        Write-Host (Get-PortableText 'upgrade-dsh.159' 'Upgrade completed successfully.') -ForegroundColor Green
    }
    Write-Host (Get-PortableText 'upgrade-dsh.160' 'DSH version : {0}' @(($FinalVersion)))
    $FinalNodeInfo = Get-PortableNodeInfo $Node
    Write-Host (Get-PortableText 'upgrade-dsh.161' 'Node version: {0} ({1})' @(($($FinalNodeInfo.version)), ($($FinalNodeInfo.arch))))
    Write-Host (Get-PortableText 'upgrade-dsh.162' 'Backup      : {0}' @(($Backup)))
    Write-Host (Get-PortableText 'upgrade-dsh.163' 'Log         : {0}' @(($LogFile)))
    if ($DisableBundles.Count -gt 0) {
        Write-Host (Get-PortableText 'upgrade-dsh.164' 'Disabled bundles (files retained):')
        $DisableBundles | ForEach-Object { Write-Host "  - $_" }
    }
    if ($ManualDisable.Count -gt 0) {
        Write-Host (Get-PortableText 'upgrade-dsh.165' 'Manual disable required in DSH Plugins page:')
        $ManualDisable | Select-Object -Unique | ForEach-Object { Write-Host "  - $_" }
    }
    Write-Host '============================================================'
}
catch {
    $ExitCode = 1
    Write-Host ''
    Write-Host (Get-PortableText 'upgrade-dsh.166' '[ERROR] {0}' @(($($_.Exception.Message)))) -ForegroundColor Red

    # Even if a later plugin operation failed, try to leave known-incompatible
    # bundles disabled after the core runtime has already been upgraded.
    if ($CoreUpgradeSucceeded -and !$BundlesDisabled -and
        $DisableBundles.Count -gt 0 -and $SemverPath -and
        $HelperFile -and $Node -and $ProfilePackage) {
        try {
            Write-Warning (Get-PortableText 'upgrade-dsh.167' 'Attempting to disable known-incompatible bundles despite the earlier error...')
            $DisableInput = Join-Path $Root 'cache\dsh-disable-bundles-recovery-input.json'
            Write-Utf8NoBom -Path $DisableInput -Content (ConvertTo-Json -InputObject @{
                profileFile = $ProfilePackage
                names = @($DisableBundles | Select-Object -Unique)
            } -Depth 20 -Compress)

            $RecoveryResult = Invoke-NodeHelper -NodeExe $Node -HelperFile $HelperFile `
                -SemverPath $SemverPath -Mode 'disable-bundles' -InputFile $DisableInput

            foreach ($Name in @($RecoveryResult.disabled)) {
                Write-Host (Get-PortableText 'upgrade-dsh.168' '  Disabled bundle: {0}' @(($Name))) -ForegroundColor Yellow
            }
            $BundlesDisabled = $true
        } catch {
            Write-Warning (Get-PortableText 'upgrade-dsh.169' 'Could not complete fallback bundle disable: {0}' @(($($_.Exception.Message))))
        }
    }

    if ($CoreUpgradeSucceeded) {
        Write-Warning (Get-PortableText 'upgrade-dsh.170' 'The DSH core upgrade succeeded, but a later step failed. Review the log and backup before retrying.')
    }
}
finally {
    if ($UpgradeStage -and !$UpgradeStage.retain) {
        $StagingPath = [IO.Path]::GetFullPath($UpgradeStage.path)
        if ([IO.Path]::GetDirectoryName($StagingPath) -ieq $CacheDir -and
            [IO.Path]::GetFileName($StagingPath) -match '^\.dsh-core-upgrade-[0-9a-f]{32}$' -and
            (Test-Path -LiteralPath $StagingPath -PathType Container) -and (Test-Path -LiteralPath $Node -PathType Leaf)) {
            & $Node -e 'require(`node:fs`).rmSync(process.argv[1], {recursive:true, force:true, maxRetries:2})' $StagingPath
            if ($LASTEXITCODE -ne 0) { Write-Warning (Get-PortableText 'upgrade-dsh.171' 'Could not remove upgrade staging directory: {0}' @(($StagingPath))) }
        }
    }
    if ($UpgradeLock) { $UpgradeLock.Dispose() }
    foreach ($Name in $PreviousNetwork.Keys) {
        [Environment]::SetEnvironmentVariable($Name, $PreviousNetwork[$Name], 'Process')
    }
    if ($TranscriptStarted) {
        try { Stop-Transcript | Out-Null } catch {}
    }
    if ($RootLocationPushed) { Pop-Location }
    [Console]::OutputEncoding = $PreviousConsoleEncoding
}

if ($ExitCode -ne 0 -or $PluginUpdateFailed) {
    exit 1
}
