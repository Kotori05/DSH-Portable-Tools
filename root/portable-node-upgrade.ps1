
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
# Dot-source from upgrade-dsh.ps1. Windows PowerShell 5.1 compatible.
function Get-PortableNodeInfo([string]$NodeExe) {
    $Json = & $NodeExe -p 'JSON.stringify({version: process.versions.node, arch: process.arch})'
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'portable-node-upgrade.1' 'Could not read Node version and architecture: {0}' @(($NodeExe))) }
    return ConvertFrom-Json -InputObject ($Json -join "`n")
}

function Assert-UpgradePathLocal([string]$Path) {
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -Force -LiteralPath $Path).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw (Get-PortableText 'portable-node-upgrade.2' 'Replace the linked upgrade path with a local path: {0}' @(($Path)))
    }
}

function Invoke-NodeReleaseRequest([string]$Relative, [string]$OutFile) {
    Add-Type -AssemblyName System.Net.Http
    $Uri = [uri]('https://nodejs.org/dist/' + $Relative)
    $OriginalProtocol = [Net.ServicePointManager]::SecurityProtocol
    $Handler = [Net.Http.HttpClientHandler]::new()
    $Handler.AllowAutoRedirect = $false
    $Client = [Net.Http.HttpClient]::new($Handler)
    $Client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    $Deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($RequestTimeoutSeconds))
    $Response = $null
    $FileStream = $null
    $Download = $null
    try {
        [Net.ServicePointManager]::SecurityProtocol = $OriginalProtocol -bor [Net.SecurityProtocolType]::Tls12
        if ($ProxyMode -eq 'Direct') {
            $Handler.UseProxy = $false
        } else {
            $ProxyAddress = @($env:NPM_CONFIG_HTTPS_PROXY, $env:HTTPS_PROXY, $env:ALL_PROXY, $env:NPM_CONFIG_PROXY, $env:HTTP_PROXY) |
                Where-Object { $_ } | Select-Object -First 1
            $Bypass = @($env:NO_PROXY -split ',' | ForEach-Object { $_.Trim().TrimStart('.') })
            $MatchesBypass = @($Bypass | Where-Object { $_ -and ($Uri.Host -ieq $_ -or $Uri.Host.EndsWith('.' + $_, [StringComparison]::OrdinalIgnoreCase)) })
            if ('*' -in $Bypass -or $MatchesBypass.Count) {
                $Handler.UseProxy = $false
            } elseif ($ProxyAddress) {
                $ProxyUri = [uri]$ProxyAddress
                $Proxy = [Net.WebProxy]::new($ProxyUri)
                if ($ProxyUri.UserInfo) {
                    $Credentials = $ProxyUri.UserInfo -split ':', 2
                    $Proxy.Credentials = [Net.NetworkCredential]::new([uri]::UnescapeDataString($Credentials[0]), [uri]::UnescapeDataString([string]$Credentials[1]))
                }
                $Handler.Proxy = $Proxy
            }
        }
        $Response = $Client.GetAsync($Uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $Deadline.Token).GetAwaiter().GetResult()
        [void]$Response.EnsureSuccessStatusCode()
        $Download = $Response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        if ($OutFile) { $FileStream = [IO.File]::Open($OutFile, 'CreateNew', 'Write') }
        else { $FileStream = [IO.MemoryStream]::new() }
        $Task = $Download.CopyToAsync($FileStream, 81920, $Deadline.Token)
        while (!$Task.Wait(1000)) {
            if ($OutFile) { Write-Progress -Activity (Get-PortableText 'portable-node-upgrade.3' 'Downloading Node.js') -Status ((Get-PortableText 'portable-node-upgrade.4' '{0:N1} MiB received') -f ($FileStream.Length / 1MB)) }
            $Deadline.Token.ThrowIfCancellationRequested()
        }
        if (!$OutFile) { return [Text.Encoding]::UTF8.GetString($FileStream.ToArray()) }
    } catch {
        $Reason = if ($Deadline.IsCancellationRequested) { "Request timed out after $RequestTimeoutSeconds seconds." } else { $_.Exception.GetBaseException().Message }
        throw (Get-PortableText 'portable-node-upgrade.5' 'Could not retrieve {0}. {1} You can supply the official Windows ZIP and its SHASUMS256.txt using -NodeVersion and -NodeZip.' @(($Uri), ($Reason)))
    } finally {
        if ($OutFile) { Write-Progress -Activity (Get-PortableText 'portable-node-upgrade.6' 'Downloading Node.js') -Completed }
        if ($FileStream) { $FileStream.Dispose() }
        if ($Download) { $Download.Dispose() }
        if ($Response) { $Response.Dispose() }
        $Client.Dispose()
        $Deadline.Dispose()
        [Net.ServicePointManager]::SecurityProtocol = $OriginalProtocol
    }
}

function Get-NodeEnginePlan([string]$NodeExe, [string]$Semver, [string]$PlanDir, $InputData) {
    $InputFile = Join-Path $PlanDir 'node-plan.json'
    Write-Utf8NoBom -Path $InputFile -Content (ConvertTo-Json -InputObject $InputData -Depth 12 -Compress)
    $Helper = Join-Path $PSScriptRoot 'portable-node-plan.cjs'
    $Json = & $NodeExe $Helper $Semver (Join-Path $PlanDir 'package-lock.json') $InputFile
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'portable-node-upgrade.7' 'Could not determine the selected DSH version''s Node/npm requirements.') }
    return ConvertFrom-Json -InputObject ($Json -join "`n")
}

function Resolve-PortableCorePlan([string]$Root, [string]$NodeExe, [string]$Semver, [string]$PlanDir, $PlanInput, [string]$LocalZip) {
    foreach ($Name in 'package.json', 'package-lock.json', '.npmrc') {
        $Source = Join-Path $Root $Name
        if (Test-Path -LiteralPath $Source -PathType Leaf) { Copy-Item -LiteralPath $Source -Destination $PlanDir }
    }
    Write-Host (Get-PortableText 'portable-node-upgrade.8' '[NODE] Resolving the selected DSH dependency lock in a temporary directory...')
    Push-Location -LiteralPath $PlanDir
    try {
        $NpmExit = Invoke-UpgradeNpm $NodeExe 'Resolving the core lockfile' @(
            'install', '--package-lock-only', '--ignore-scripts', '--engine-strict=false', '--save-exact',
            '--no-audit', '--no-fund', '--loglevel=http', "@deepseek-ai/dsh@$($PlanInput.target)"
        )
        if ($NpmExit -ne 0) { throw (Get-PortableText 'portable-node-upgrade.9' 'Temporary dependency resolution failed (npm exit {0}). See the npm debug log under cache\npm\_logs.' @(($NpmExit))) }
    } finally { Pop-Location }
    $Plan = Get-NodeEnginePlan $NodeExe $Semver $PlanDir $PlanInput
    if (!$Plan.needsRuntime) { return $Plan }
    foreach ($Constraint in @($Plan.blockers | Select-Object -First 8)) {
        Write-Host (Get-PortableText 'portable-node-upgrade.10' '[NODE] {0} requires {1} {2}.' @(($($Constraint.name)), ($($Constraint.engine)), ($($Constraint.range))))
    }
    if ($LocalZip) {
        $Archive = Get-Item -LiteralPath $LocalZip
        $VersionTag = 'v' + $PlanInput.requested
        $FileArch = @{ x64 = 'x64'; arm64 = 'arm64'; ia32 = 'x86' }[$PlanInput.arch]
        $ExpectedName = "node-$VersionTag-win-$FileArch.zip"
        if ($Archive.PSIsContainer -or $Archive.Name -cne $ExpectedName) { throw (Get-PortableText 'portable-node-upgrade.11' 'Expected the official ZIP filename {0}.' @(($ExpectedName))) }
        $Checksums = (Read-PortableUtf8 (Join-Path $Archive.DirectoryName 'SHASUMS256.txt')).Text
        Assert-NodeZipChecksum $Archive.FullName $Checksums
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Zip = [IO.Compression.ZipFile]::OpenRead($Archive.FullName)
        try {
            $ManifestName = "node-$VersionTag-win-$FileArch/node_modules/npm/package.json"
            $Entry = $Zip.GetEntry($ManifestName)
            if (!$Entry) { $Entry = $Zip.GetEntry($ManifestName.Replace('/', '\')) }
            if (!$Entry) { throw (Get-PortableText 'portable-node-upgrade.12' 'Cannot read the bundled npm version from the specified Node ZIP.') }
            $Reader = [IO.StreamReader]::new($Entry.Open())
            try { $BundledNpm = (ConvertFrom-Json -InputObject $Reader.ReadToEnd()).version } finally { $Reader.Dispose() }
        } finally { $Zip.Dispose() }
        $PlanInput.releases = @(@{version=$VersionTag; npm=$BundledNpm; files=@("win-$FileArch-zip")})
    } else {
        Write-Host (Get-PortableText 'portable-node-upgrade.13' '[NODE] Reading the official Node.js release index...')
        $PlanInput.releases = Invoke-NodeReleaseRequest 'index.json'
    }
    $Plan = Get-NodeEnginePlan $NodeExe $Semver $PlanDir $PlanInput
    if (!$Plan.candidate) {
        if ($PlanInput.requested) { throw (Get-PortableText 'portable-node-upgrade.14' 'Node {0} has no compatible Windows ZIP for the selected DSH and runtime architecture.' @(($($PlanInput.requested)))) }
        throw (Get-PortableText 'portable-node-upgrade.15' 'No newer stable Windows Node ZIP satisfies the selected DSH dependency requirements. A compatible older version can be requested explicitly with -NodeVersion.')
    }
    return $Plan
}

function Assert-NodeZipChecksum([string]$ArchivePath, [string]$Checksums) {
    $ArchiveName = [IO.Path]::GetFileName($ArchivePath)
    $ChecksumPattern = '(?m)^([0-9a-fA-F]{64})[ \t]+\*?' + [regex]::Escape($ArchiveName) + '[ \t\r]*$'
    $MatchesFound = [regex]::Matches($Checksums, $ChecksumPattern)
    if ($MatchesFound.Count -ne 1) { throw (Get-PortableText 'portable-node-upgrade.16' 'Missing unique SHA-256 for {0} in SHASUMS256.txt.' @(($ArchiveName))) }
    if ((Get-FileHash -LiteralPath $ArchivePath -Algorithm SHA256).Hash -ine $MatchesFound[0].Groups[1].Value) {
        throw (Get-PortableText 'portable-node-upgrade.17' 'SHA-256 verification failed for {0}.' @(($ArchiveName)))
    }
}

function Prepare-PortableNode([string]$PlanDir, $Candidate, [string]$LocalZip) {
    $VersionTag = 'v' + $Candidate.node
    $ArchiveRoot = "node-$VersionTag-win-$($Candidate.fileArch)"
    if ($VersionTag -notmatch '^v\d+\.\d+\.\d+$' -or $Candidate.fileArch -notin @('x64', 'arm64', 'x86')) {
        throw (Get-PortableText 'portable-node-upgrade.18' 'Invalid Windows Node ZIP selection.')
    }
    $ArchiveName = "$ArchiveRoot.zip"
    $ArchivePath = Join-Path $PlanDir $ArchiveName
    if ($LocalZip) {
        $Checksums = (Read-PortableUtf8 (Join-Path ([IO.Path]::GetDirectoryName($LocalZip)) 'SHASUMS256.txt')).Text
        Copy-Item -LiteralPath $LocalZip -Destination $ArchivePath
    } else {
        $Checksums = Invoke-NodeReleaseRequest "$VersionTag/SHASUMS256.txt"
        Write-Host (Get-PortableText 'portable-node-upgrade.19' '[NODE] Downloading {0} from nodejs.org...' @(($ArchiveName)))
        Invoke-NodeReleaseRequest "$VersionTag/$ArchiveName" $ArchivePath
    }
    Assert-NodeZipChecksum $ArchivePath $Checksums
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Archive = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        foreach ($Entry in $Archive.Entries) {
            $Name = $Entry.FullName.Replace('\', '/')
            if (!$Name.StartsWith("$ArchiveRoot/", [StringComparison]::Ordinal) -or
                $Name -match '(^|/)\.\.?(/|$)|:') {
                throw (Get-PortableText 'portable-node-upgrade.20' 'Unexpected path in the Node ZIP: {0}' @(($Name)))
            }
        }
    } finally { $Archive.Dispose() }
    [IO.Compression.ZipFile]::ExtractToDirectory($ArchivePath, $PlanDir)
    $StagedNode = Join-Path $PlanDir $ArchiveRoot
    Assert-PortableNode $StagedNode $Candidate
    return $StagedNode
}

function Assert-PortableNode([string]$NodeDirectory, $Candidate) {
    $NodeExe = Join-Path $NodeDirectory 'node.exe'
    $NpmCli = Join-Path $NodeDirectory 'node_modules\npm\bin\npm-cli.js'
    foreach ($File in @($NodeExe, $NpmCli, (Join-Path $NodeDirectory 'npm.cmd'))) {
        if (!(Test-Path -LiteralPath $File -PathType Leaf)) { throw (Get-PortableText 'portable-node-upgrade.21' 'Missing Portable runtime file: {0}' @(($File))) }
    }
    $Info = Get-PortableNodeInfo $NodeExe
    $NpmVersion = (& $NodeExe $NpmCli --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $Info.version -ne $Candidate.node -or $Info.arch -ne $Candidate.arch -or $NpmVersion -ne $Candidate.npm) {
        throw (Get-PortableText 'portable-node-upgrade.22' 'Portable runtime verification failed. Expected Node {0} {1} and npm {2}.' @(($($Candidate.node)), ($($Candidate.arch)), ($($Candidate.npm))))
    }
}

function Assert-PortableDsh([string]$NodeExe, [string]$Directory, [string]$Version) {
    $PackageDir = Join-Path $Directory 'node_modules\@deepseek-ai\dsh'
    $Manifest = Get-PackageManifest (Join-Path $PackageDir 'package.json')
    $Bin = if ($Manifest.bin -is [string]) { $Manifest.bin } else { $Manifest.bin.dsh }
    if (!$Bin) { $Bin = 'lib\bin.js' }
    $DshCli = [IO.Path]::GetFullPath((Join-Path $PackageDir $Bin))
    $DshShim = Join-Path $Directory 'node_modules\.bin\dsh.cmd'
    if (!$DshCli.StartsWith("$PackageDir\", [StringComparison]::OrdinalIgnoreCase) -or
        !(Test-Path -LiteralPath $DshShim -PathType Leaf) -or !(Test-Path -LiteralPath $DshCli -PathType Leaf)) {
        throw (Get-PortableText 'portable-node-upgrade.23' 'The installed DSH CLI or its Windows launcher is missing.')
    }
    $Reported = (& $NodeExe $DshCli --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $Reported -ne $Version) { throw (Get-PortableText 'portable-node-upgrade.24' 'DSH CLI smoke test expected {0}; received ''{1}''.' @(($Version), ($Reported))) }
}

function Install-StagedPortableCore([string]$PlanDir, [string]$NodeDirectory, [string]$Version) {
    $NodeExe = Join-Path $NodeDirectory 'node.exe'
    $PreviousPath = $env:PATH
    Push-Location -LiteralPath $PlanDir
    try {
        $env:PATH = "$NodeDirectory;$PreviousPath"
        Write-Host (Get-PortableText 'portable-node-upgrade.25' '[CORE] Installing from the lockfile resolved in this run...')
        $NpmExit = Invoke-UpgradeNpm $NodeExe 'Installing the DSH core' @('ci', '--engine-strict', '--prefer-offline', '--no-audit', '--no-fund')
        if ($NpmExit -ne 0) { throw (Get-PortableText 'portable-node-upgrade.26' 'Staged DSH package install failed (npm exit {0}). See the npm debug log under cache\npm\_logs.' @(($NpmExit))) }
        Assert-PortableDsh $NodeExe $PlanDir $Version
    } finally {
        $env:PATH = $PreviousPath
        Pop-Location
    }
}

function Switch-PortableCore([string]$Root, [string]$PlanDir, [string]$StagedNode, [string]$Backup, $Candidate, [string]$Version, $Stage) {
    $Runtime = Join-Path $Root 'runtime\node'
    $ActivationBackup = Join-Path $Backup 'activation'
    Assert-UpgradePathLocal (Join-Path $Root 'runtime')
    [IO.Directory]::CreateDirectory($ActivationBackup) | Out-Null
    $Moves = @()
    if ($Candidate) {
        $Moves += @{ live = $Runtime; next = $StagedNode; previous = (Join-Path $ActivationBackup 'node'); directory = $true }
    }
    $Moves += @(
        @{ live = (Join-Path $Root 'node_modules'); next = (Join-Path $PlanDir 'node_modules'); previous = (Join-Path $ActivationBackup 'node_modules'); directory = $true },
        @{ live = (Join-Path $Root 'package.json'); next = (Join-Path $PlanDir 'package.json'); previous = (Join-Path $ActivationBackup 'package.json'); directory = $false },
        @{ live = (Join-Path $Root 'package-lock.json'); next = (Join-Path $PlanDir 'package-lock.json'); previous = (Join-Path $ActivationBackup 'package-lock.json'); directory = $false }
    )
    function Move-UpgradePath($Item, [string]$From, [string]$To) {
        if ($Item.directory) { [IO.Directory]::Move($From, $To) } else { [IO.File]::Move($From, $To) }
    }
    try {
        foreach ($Item in $Moves) {
            Assert-UpgradePathLocal $Item.live
            if (Test-Path -LiteralPath $Item.live) {
                Move-UpgradePath $Item $Item.live $Item.previous
                $Item.saved = $true
            }
            Move-UpgradePath $Item $Item.next $Item.live
            $Item.activated = $true
        }
        if ($Candidate) { Assert-PortableNode $Runtime $Candidate }
        Assert-PortableDsh (Join-Path $Runtime 'node.exe') $Root $Version
    } catch {
        $Failure = $_
        $Failures = [Collections.Generic.List[string]]::new()
        for ($Index = $Moves.Count - 1; $Index -ge 0; $Index--) {
            $Item = $Moves[$Index]
            try {
                if ($Item.activated) { Move-UpgradePath $Item $Item.live $Item.next }
                if ($Item.saved) { Move-UpgradePath $Item $Item.previous $Item.live }
            } catch { $Failures.Add($_.Exception.Message) }
        }
        if ($Failures.Count) {
            $Stage.retain = $true
            throw (Get-PortableText 'portable-node-upgrade.27' 'Activation failed: {0} Rollback could not finish: {1}. Backup: {2}. Staging: {3}.' @(($($Failure.Exception.Message)), ($($Failures -join ' | ')), ($ActivationBackup), ($PlanDir)))
        }
        throw (Get-PortableText 'portable-node-upgrade.28' 'Could not activate the staged DSH upgrade: {0} Previous files are in place. Close Portable DSH before retrying.' @(($($Failure.Exception.Message))))
    }
    if ($Candidate) { Write-Host (Get-PortableText 'portable-node-upgrade.29' '[NODE] Activated Node {0}.' @(($($Candidate.node)))) }
    Write-Host (Get-PortableText 'portable-node-upgrade.30' '[CORE] Activated DSH {0}. Previous files: {1}' @(($Version), ($ActivationBackup)))
}
