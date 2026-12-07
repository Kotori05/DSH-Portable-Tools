# Windows PowerShell 5.1+. Deploy exact public DSH packages to a new Portable directory.
[CmdletBinding()]
param(
    [string]$Version,
    [Parameter(Mandatory = $true)][string]$Destination,
    [string]$ManifestPath,
    [string]$NodeVersion,
    [string]$CredentialPath
)

$ErrorActionPreference = 'Stop'
$OnlineCatalog = $null
$OnlineEnvironment = @{}
$Stage = $null
$ExitCode = 0
$StableVersionPattern = '(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)'
$ExactVersionPattern = '^' + $StableVersionPattern + '(?:-(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z'

function Get-OnlineText([string]$Key, [string]$English, [object[]]$Values) {
    $Message = $English
    if ($OnlineCatalog -and $OnlineCatalog.PSObject.Properties[$Key]) { $Message = $OnlineCatalog.$Key }
    if ($Values.Count) { return ($Message -f $Values) }
    return $Message
}

function Set-OnlineEnv([string]$Name, [AllowNull()][string]$Value) {
    if (!$OnlineEnvironment.ContainsKey($Name)) {
        $OnlineEnvironment[$Name] = [Environment]::GetEnvironmentVariable($Name, 'Process')
    }
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Write-OnlineFile([string]$Path, [string]$Content) {
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

function Get-OnlineJson([string]$Path) {
    return (ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path)))
}

function New-OnlineDirectory([string]$Path) {
    [void][IO.Directory]::CreateDirectory($Path)
}

function Assert-OnlineLocal($Item) {
    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw (Get-OnlineText 'linked' 'Linked deployment paths are unsupported: {0}' @($Item.FullName))
    }
}

function Copy-OnlineTemplates([string]$TargetRoot) {
    # Mirror the distributable tooling allowlist. Source profile state, caches,
    # package metadata, credentials and arbitrary source trees are never copied.
    $Files = @(
        'dsh.cmd', 'start.cmd', 'start-portable.ps1', 'repair-pnpm-store.ps1',
        'portable-environment.ps1', 'portable-locks.cjs', 'portable-openalex.cjs', 'portable-pnpm-repair.cjs',
        'upgrade-dsh.cmd', 'upgrade-dsh.ps1', 'portable-node-upgrade.ps1', 'portable-node-plan.cjs',
        'portable-upgrade-network.ps1', 'portable-git-install.ps1', 'portable-git-download.cjs',
        'package-portable.cmd', 'package-portable.ps1', 'README-packaging.md', 'README-packaging.en.md',
        'portable.cmd', 'portable-menu.ps1', 'deploy-portable.ps1', 'portable-archives.ps1',
        'deploy-online.ps1', 'portable-manifest.ps1', 'export-portable-manifest.cjs',
        'portable-i18n.ps1', 'portable-i18n.cjs', 'locales\zh-CN.json', 'locales\zh-CN-node.json',
        'locales\zh-CN-online.json',
        'assets\project.png', 'assets\project.ico', 'assets\DSH Portable.exe',
        'tools\openalex\package.json', 'tools\openalex\package-lock.json'
    )
    foreach ($Directory in 'assets', 'locales', 'tools', 'tools\openalex', 'docs', 'data', 'config') {
        New-OnlineDirectory (Join-Path $TargetRoot $Directory)
        $SourceDirectory = Join-Path $PSScriptRoot $Directory
        if (Test-Path -LiteralPath $SourceDirectory) { Assert-OnlineLocal (Get-Item -LiteralPath $SourceDirectory -Force) }
    }
    foreach ($Relative in $Files) {
        $Source = Join-Path $PSScriptRoot $Relative
        # Clean ZIP deployments do not necessarily ship the optional OpenAlex templates.
        if ($Relative.StartsWith('tools\openalex\') -and !(Test-Path -LiteralPath $Source -PathType Leaf)) { continue }
        $Item = Get-Item -LiteralPath $Source -Force
        Assert-OnlineLocal $Item
        [IO.File]::Copy($Item.FullName, (Join-Path $TargetRoot $Relative), $false)
    }
    [IO.File]::Copy((Join-Path $TargetRoot 'assets\DSH Portable.exe'), (Join-Path $TargetRoot 'DSH Portable.exe'), $false)
}

function Invoke-OnlineNodeDownload([string]$Relative, [string]$Scratch, [switch]$ReadText) {
    # PowerShell's system/explicit-proxy transport and direct fallback share the
    # upgrade helper's timeout, TLS certificate validation and fixed origin.
    $RequestTimeoutSeconds = if ($ReadText) { 30 } else { 180 }
    $OutFile = Join-Path $Scratch ([IO.Path]::GetFileName($Relative))
    $Curl = Join-Path ([Environment]::SystemDirectory) 'curl.exe'
    foreach ($ProxyMode in 'Auto', 'Direct') {
        try {
            if ($ReadText) { return (Invoke-NodeReleaseRequest $Relative) }
            Invoke-NodeReleaseRequest $Relative $OutFile
            return $OutFile
        } catch {
            if ([IO.File]::Exists($OutFile)) { [IO.File]::Delete($OutFile) }
        }
        if (Test-Path -LiteralPath $Curl -PathType Leaf) {
            $CurlArgs = @('-q', '--fail', '--silent', '--proto', '=https', '--tlsv1.2', '--connect-timeout', '15', '--max-time', [string]$RequestTimeoutSeconds)
            if ($ProxyMode -eq 'Direct') { $CurlArgs += @('--noproxy', '*') }
            & $Curl @CurlArgs --output $OutFile ('https://nodejs.org/dist/' + $Relative)
            if ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($OutFile)) {
                if ($ReadText) { return [IO.File]::ReadAllText($OutFile) }
                return $OutFile
            }
            if ([IO.File]::Exists($OutFile)) { [IO.File]::Delete($OutFile) }
        }
        if ($ProxyMode -eq 'Auto') {
            Write-Host (Get-OnlineText 'direct' 'The default Node.js download route failed. Trying a direct HTTPS connection.')
        }
    }
    throw (Get-OnlineText 'download' 'Could not download {0} from nodejs.org. Check connectivity, TLS and proxy settings.' @($Relative))
}

function Install-OnlineNode([string]$TargetRoot, [string]$Scratch, [string]$RequestedVersion) {
    $Architecture = [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
    $ZipArch = @{ X64 = 'x64'; Arm64 = 'arm64'; X86 = 'x86' }[$Architecture]
    if (!$ZipArch) { throw (Get-OnlineText 'architecture' 'No supported Windows Node.js ZIP for {0}.' @($Architecture)) }
    if (!$RequestedVersion) {
        $Releases = ConvertFrom-Json -InputObject (Invoke-OnlineNodeDownload 'index.json' $Scratch -ReadText)
        $Release = $Releases | Where-Object {
            $_.version -cmatch ('^v' + $StableVersionPattern + '\z') -and $_.lts -is [string] -and $_.lts -and
            $_.npm -and "win-$ZipArch-zip" -in $_.files -and [version]($_.version.Substring(1)) -ge [version]'22.13.0'
        } | Sort-Object { [version]($_.version.Substring(1)) } -Descending | Select-Object -First 1
        if (!$Release) { throw (Get-OnlineText 'noNode' 'The official release index has no supported Windows LTS Node.js ZIP. Specify -NodeVersion to pin a stable release.') }
        $RequestedVersion = $Release.version.Substring(1)
    }
    $ArchiveRoot = "node-v$RequestedVersion-win-$ZipArch"
    Write-Host (Get-OnlineText 'node' '[NODE] Downloading and checking Node.js {0} ({1}) from nodejs.org...' @($RequestedVersion, $ZipArch))
    $Checksums = Invoke-OnlineNodeDownload "v$RequestedVersion/SHASUMS256.txt" $Scratch -ReadText
    $ZipPath = Invoke-OnlineNodeDownload "v$RequestedVersion/$ArchiveRoot.zip" $Scratch
    Assert-NodeZipChecksum $ZipPath $Checksums
    $NodeDir = Join-Path $TargetRoot 'runtime\node'
    New-OnlineDirectory $NodeDir
    $Zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($File in @(Get-PortableZipEntries $Zip)) {
            if (!$File.Name.StartsWith("$ArchiveRoot/", [StringComparison]::Ordinal)) {
                throw (Get-OnlineText 'nodeZip' 'Unexpected path in the official Node.js ZIP: {0}' @($File.Name))
            }
            $Target = Join-Path $NodeDir $File.Name.Substring($ArchiveRoot.Length + 1).Replace('/', '\')
            New-OnlineDirectory ([IO.Path]::GetDirectoryName($Target))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($File.Entry, $Target, $false)
        }
    } finally { $Zip.Dispose() }
    $NpmVersion = (Get-OnlineJson (Join-Path $NodeDir 'node_modules\npm\package.json')).version
    Assert-PortableNode $NodeDir @{ node = $RequestedVersion; arch = $(if ($ZipArch -eq 'x86') { 'ia32' } else { $ZipArch }); npm = $NpmVersion }
    return $NodeDir
}

function Initialize-OnlinePackageEnvironment([string]$TargetRoot, [string]$Scratch, [string]$NodeDir) {
    # Retain network proxy settings while disabling inherited package registries,
    # authentication, config, runtime loaders and DSH profile overrides.
    foreach ($Variable in Get-ChildItem Env:) {
        if ($Variable.Name -match '^(?:NPM_CONFIG_(?!HTTPS?_PROXY$|PROXY$|NOPROXY$)|PNPM_|COREPACK_|NODE_|DSH_(?!PORTABLE_LANG$)|XDG_|GIT_|NPM_TOKEN$|GITHUB_TOKEN$|GH_TOKEN$|CI_JOB_TOKEN$)') {
            Set-OnlineEnv $Variable.Name $null
        }
    }
    $UserConfig = Join-Path $Scratch 'user.npmrc'
    $GlobalConfig = Join-Path $Scratch 'global.npmrc'
    Write-OnlineFile $UserConfig ''
    Write-OnlineFile $GlobalConfig ''
    $IsolatedHome = Join-Path $Scratch 'home'
    New-OnlineDirectory $IsolatedHome
    foreach ($Name in 'HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'TEMP', 'TMP') {
        Set-OnlineEnv $Name $IsolatedHome
    }
    Set-OnlineEnv 'PATH' ("$(Join-Path $TargetRoot 'node_modules\.bin');$NodeDir;$env:PATH")
    Set-OnlineEnv 'DSH_HOME' (Join-Path $TargetRoot 'data')
    Set-OnlineEnv 'NPM_CONFIG_USERCONFIG' $UserConfig
    Set-OnlineEnv 'NPM_CONFIG_GLOBALCONFIG' $GlobalConfig
    Set-OnlineEnv 'NPM_CONFIG_CACHE' (Join-Path $Scratch 'npm-cache')
    Set-OnlineEnv 'NPM_CONFIG_REGISTRY' 'https://registry.npmjs.org/'
    Set-OnlineEnv 'NPM_CONFIG_STRICT_SSL' 'true'
    Set-OnlineEnv 'NPM_CONFIG_FETCH_TIMEOUT' '120000'
    Set-OnlineEnv 'NPM_CONFIG_FETCH_RETRIES' '1'
    Set-OnlineEnv 'NPM_CONFIG_UPDATE_NOTIFIER' 'false'
    Set-OnlineEnv 'GIT_CONFIG_NOSYSTEM' '1'
    Set-OnlineEnv 'GIT_CONFIG_GLOBAL' $UserConfig
    Set-OnlineEnv 'GIT_TERMINAL_PROMPT' '0'
    Set-OnlineEnv 'GIT_PROTOCOL_FROM_USER' '0'
    Set-OnlineEnv 'GIT_ALLOW_PROTOCOL' 'https'
    Set-OnlineEnv 'CI' 'true'
}

function Invoke-OnlineCommand([string]$Executable, [string]$Directory, [string]$Label, [string[]]$Arguments) {
    Push-Location -LiteralPath $Directory
    try {
        & $Executable @Arguments | Out-Host
        if ($LASTEXITCODE -ne 0) { throw (Get-OnlineText 'command' '{0} failed (exit {1}).' @($Label, $LASTEXITCODE)) }
    } finally { Pop-Location }
}

function Get-OnlinePackageBin([string]$TargetRoot, [string]$Name, [string]$Command, [string]$ExactVersion) {
    $Directory = Join-Path $TargetRoot ('node_modules\' + $Name.Replace('/', '\'))
    $Package = Get-OnlineJson (Join-Path $Directory 'package.json')
    $Relative = if ($Package.bin -is [string]) { $Package.bin } else { $Package.bin.$Command }
    if (!$Relative -or $Package.name -cne $Name -or $Package.version -cne $ExactVersion) {
        throw (Get-OnlineText 'package' 'Could not verify the exact package or its CLI: {0}@{1}' @($Name, $ExactVersion))
    }
    $Entry = [IO.Path]::GetFullPath((Join-Path $Directory $Relative))
    $Shim = Join-Path $TargetRoot ("node_modules\.bin\$Command.cmd")
    if (!$Entry.StartsWith("$Directory\", [StringComparison]::OrdinalIgnoreCase) -or
        !(Test-Path -LiteralPath $Entry -PathType Leaf) -or !(Test-Path -LiteralPath $Shim -PathType Leaf)) {
        throw (Get-OnlineText 'package' 'Could not verify the exact package or its CLI: {0}@{1}' @($Name, $ExactVersion))
    }
    return $Entry
}

function Assert-OnlineVersion([string]$Launcher, [string[]]$Arguments, [string]$Expected) {
    $Actual = ((& $Launcher @Arguments --version) -join "`n").Trim()
    if ($LASTEXITCODE -ne 0 -or $Actual -cne $Expected) {
        throw (Get-OnlineText 'versionCheck' 'Version check for {0} expected {1}, got {2}.' @($Launcher, $Expected, $Actual))
    }
}

function Install-OnlineCore([string]$TargetRoot, [string]$Scratch, [string]$NodeDir, [string]$DshVersion) {
    $PnpmVersion = '11.7.0'
    # Supported Windows releases distribute native binaries in their npm artifacts.
    # Keep lifecycle scripts off and test the installed binaries instead.
    $Core = [ordered]@{ private = $true; dependencies = [ordered]@{ '@deepseek-ai/dsh' = $DshVersion; pnpm = $PnpmVersion } }
    Write-OnlineFile (Join-Path $TargetRoot 'package.json') (($Core | ConvertTo-Json -Depth 8) + "`n")
    $NodeExe = Join-Path $NodeDir 'node.exe'
    $NpmCli = Join-Path $NodeDir 'node_modules\npm\bin\npm-cli.js'
    Write-Host (Get-OnlineText 'core' '[CORE] Installing DSH {0} and Portable pnpm {1} from the public npm registry...' @($DshVersion, $PnpmVersion))
    $Flags = @('--registry=https://registry.npmjs.org/', '--ignore-scripts', '--engine-strict',
        '--include=optional', '--no-audit', '--no-fund', '--no-progress')
    Invoke-OnlineCommand $NodeExe $TargetRoot 'npm install' (@($NpmCli, 'install', '--package-lock-only') + $Flags)
    # npm lockfiles use an empty root package key. Windows PowerShell's JSON
    # object parser cannot represent it, so use the newly verified Node runtime.
    $LockCheck = Join-Path $Scratch 'verify-core-lock.cjs'
    Write-OnlineFile $LockCheck @'
const fs = require('node:fs');
const [lockPath] = process.argv.slice(2);
const { packages } = JSON.parse(fs.readFileSync(lockPath, 'utf8'));
const publicTarball = /^https:\/\/registry\.npmjs\.org\/(?:@[a-z0-9_.-]+\/)?[a-z0-9_.-]+\/-\/[a-z0-9_.+-]+\.tgz$/i;
for (const [key, pkg] of Object.entries(packages)) {
  if (!key) continue;
  if (pkg.link || (!pkg.inBundle && (!publicTarball.test(pkg.resolved) || !pkg.integrity))) {
    console.error(`Expected an integrity-pinned public npm artifact for ${key}`);
    process.exit(1);
  }
}
'@
    & $NodeExe $LockCheck (Join-Path $TargetRoot 'package-lock.json')
    if ($LASTEXITCODE -ne 0) { throw (Get-OnlineText 'lockSource' 'Core dependencies could not be verified against the public npm registry.') }
    Invoke-OnlineCommand $NodeExe $TargetRoot 'npm ci' (@($NpmCli, 'ci') + $Flags)
    $NativeCheck = Join-Path $Scratch 'verify-native.cjs'
    Write-OnlineFile $NativeCheck @'
const fs = require('node:fs');
const path = require('node:path');
const root = process.argv[2];
const lock = JSON.parse(fs.readFileSync(path.join(root, 'package-lock.json'), 'utf8'));
for (const key of Object.keys(lock.packages)) {
  const name = key.replace(/^.*node_modules\//, '');
  if (name !== 'koffi' && name !== 'node-pty') continue;
  const dir = path.join(root, key);
  if (!fs.existsSync(dir) && lock.packages[key].optional) continue;
  require(dir);
}
'@
    Invoke-OnlineCommand $NodeExe $TargetRoot (Get-OnlineText 'nativeCheck' 'Windows native dependency check') @($NativeCheck, $TargetRoot)
    $DshBin = Get-OnlinePackageBin $TargetRoot '@deepseek-ai/dsh' 'dsh' $DshVersion
    $PnpmBin = Get-OnlinePackageBin $TargetRoot 'pnpm' 'pnpm' $PnpmVersion
    Assert-OnlineVersion $NodeExe @($DshBin) $DshVersion
    Assert-OnlineVersion $NodeExe @($PnpmBin) $PnpmVersion
    Assert-OnlineVersion (Join-Path $TargetRoot 'node_modules\.bin\dsh.cmd') @() $DshVersion
    Assert-OnlineVersion (Join-Path $TargetRoot 'node_modules\.bin\pnpm.cmd') @() $PnpmVersion
    return $PnpmBin
}

function Install-OnlineProfiles($Profiles, [string]$TargetRoot, [string]$Scratch, [string]$Output, [string]$NodeExe, [string]$PnpmBin, [string]$DshVersion) {
    if (!$Profiles) { return }
    $Store = Join-Path $TargetRoot 'cache\pnpm-store'
    Set-OnlineEnv 'PNPM_CONFIG_STORE_DIR' $Store
    Set-OnlineEnv 'PNPM_HOME' (Join-Path $Scratch 'pnpm-home')
    $Probe = Join-Path $Scratch 'verify-profile.cjs'
    Write-OnlineFile $Probe @'
const fs = require('node:fs');
const path = require('node:path');
const { createRequire } = require('node:module');
const [root, dir, version, destination] = process.argv.slice(2);
const read = file => JSON.parse(fs.readFileSync(file, 'utf8'));
const anchor = path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'package.json');
const fromDsh = createRequire(anchor);
const stagedPath = file => {
  const real = fs.realpathSync(file);
  const relative = path.relative(root, real);
  if (path.isAbsolute(relative) || relative === '..' || relative.startsWith(`..${path.sep}`)) {
    throw new Error(`Package resolved outside staging: ${file}`);
  }
  return real;
};
(async () => {
  const appBoot = await import(require('node:url').pathToFileURL(stagedPath(fromDsh.resolve('@deepseek-ai/dsh-app-boot'))));
  const profileManifest = read(path.join(dir, 'package.json'));
  for (const [name, spec] of Object.entries(profileManifest.dependencies)) {
    const pkg = read(stagedPath(path.join(dir, 'node_modules', name, 'package.json')));
    if (pkg.name !== name || !pkg.version || (!spec.startsWith('https://') && pkg.version !== spec)) {
      throw new Error(`Package identity does not match ${name}@${spec}`);
    }
    const issue = appBoot.evaluatePluginCompatibility(pkg, {}, version);
    if (issue) throw new Error(appBoot.pluginCompatibilityWarning(issue));
  }
  const profile = appBoot.loadProfileDirectory('dsh', dir, anchor, { userLayer: false });
  const required = profileManifest.dsh.profile.bundles;
  if (profile.skippedBundles.length) {
    throw new Error(profile.skippedBundles.map(item => `${item.packageName}: ${item.reason}`).join('\n'));
  }
  if (required.some(name => !profile.layers.some(layer => layer.packageName === name))) {
    throw new Error('DSH did not load all requested profile bundles.');
  }
  for (const layer of profile.layers) {
    stagedPath(layer.packageDir);
    for (const patch of layer.patchPaths) stagedPath(patch);
  }
  // pnpm's hoisted tree and copy import method are movable. Translate path
  // metadata so the existing Portable store checker recognizes the moved tree.
  const metadata = path.join(dir, 'node_modules', '.modules.yaml');
  if (fs.existsSync(metadata)) {
    const yaml = fromDsh('js-yaml');
    const modules = yaml.load(fs.readFileSync(metadata, 'utf8'));
    const key = 'storeDir';
    if (typeof modules[key] === 'string' && path.isAbsolute(modules[key])) {
      const relative = path.relative(root, modules[key]);
      if (path.isAbsolute(relative) || relative.startsWith('..')) throw new Error('pnpm used an external store');
      modules[key] = path.join(destination, relative);
      fs.writeFileSync(metadata, yaml.dump(modules));
    }
  }
})().catch(error => { console.error(error.message); process.exitCode = 1; });
'@
    foreach ($Profile in $Profiles) {
        $Directory = Join-Path $TargetRoot ('data\profiles\' + $Profile.name)
        New-OnlineDirectory $Directory
        $Dependencies = [ordered]@{}
        foreach ($Dependency in $Profile.dependencies.PSObject.Properties) {
            $Spec = $Dependency.Value
            if ($Spec -cmatch '^github:([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)#([0-9a-fA-F]{40})\z') {
                $Spec = 'https://codeload.github.com/{0}/{1}/tar.gz/{2}' -f $Matches[1], $Matches[2], $Matches[3]
            }
            $Dependencies[$Dependency.Name] = $Spec
        }
        $Package = [ordered]@{
            private = $true
            dependencies = $Dependencies
            dsh = @{ profile = @{ bundles = @($Profile.bundles) } }
        }
        Write-OnlineFile (Join-Path $Directory 'package.json') (($Package | ConvertTo-Json -Depth 8) + "`n")
        Write-OnlineFile (Join-Path $Directory 'pnpm-workspace.yaml') "packages:`n  - .`nnodeLinker: hoisted`nautoInstallPeers: false`npackageImportMethod: copy`nmanagePackageManagerVersions: false`n"
        Write-Host (Get-OnlineText 'profile' '[PROFILE] Installing and checking {0}...' @($Profile.name))
        if ($Dependencies.Count) {
            Invoke-OnlineCommand $NodeExe $Directory 'pnpm install' @(
                $PnpmBin, 'install', '--ignore-scripts', '--no-frozen-lockfile', '--reporter=append-only',
                '--registry=https://registry.npmjs.org/', '--store-dir', $Store
            )
        }
        Invoke-OnlineCommand $NodeExe $Directory 'DSH profile verification' @($Probe, $TargetRoot, $Directory, $DshVersion, $Output)
    }
}

function Add-OnlineCredentials([string]$TargetRoot, [string]$Path) {
    $File = Get-Item -LiteralPath $Path -Force
    Assert-OnlineLocal $File
    $Zip = [IO.Compression.ZipFile]::OpenRead($File.FullName)
    try {
        $Entries = @(Get-PortableZipEntries $Zip -Credentials)
        if (!$Entries.Count) { throw (Get-OnlineText 'emptyCredentials' 'The credential ZIP is empty.') }
        foreach ($Entry in $Entries) {
            $Target = Join-Path $TargetRoot $Entry.Name.Replace('/', '\')
            Assert-OnlineLocal (Get-Item -LiteralPath ([IO.Path]::GetDirectoryName($Target)) -Force)
            [IO.Compression.ZipFileExtensions]::ExtractToFile($Entry.Entry, $Target, $false)
        }
    } finally { $Zip.Dispose() }
}

try {
    # Preserve the caller's language environment even when invoked in its shell.
    Set-OnlineEnv 'DSH_PORTABLE_LANG' $env:DSH_PORTABLE_LANG
    . (Join-Path $PSScriptRoot 'portable-i18n.ps1')
    if ($env:DSH_PORTABLE_LANG -eq 'zh-CN') {
        $OnlineCatalog = Get-OnlineJson (Join-Path $PSScriptRoot 'locales\zh-CN-online.json')
    }
    if ($env:OS -ne 'Windows_NT') { throw (Get-OnlineText 'windows' 'Online Portable deployment requires Windows.') }
    if ($ManifestPath) {
        . (Join-Path $PSScriptRoot 'portable-manifest.ps1')
        $Manifest = Read-PortableDeploymentManifest -Path $ManifestPath
        if (($Version -and $Version -cne $Manifest.dshVersion) -or ($NodeVersion -and $NodeVersion -cne $Manifest.nodeVersion)) {
            throw (Get-OnlineText 'manifestMismatch' 'The requested DSH or Node.js version differs from the deployment manifest.')
        }
        $Version = $Manifest.dshVersion
        $NodeVersion = $Manifest.nodeVersion
    } else { $Manifest = $null }
    if ($Version -cnotmatch $ExactVersionPattern) {
        throw (Get-OnlineText 'dshVersion' 'Specify one exact DSH semantic version using -Version, or provide -ManifestPath.')
    }
    if ($NodeVersion -and $NodeVersion -cnotmatch ('^' + $StableVersionPattern + '\z')) {
        throw (Get-OnlineText 'nodeVersion' 'Specify an exact stable Node.js version (X.Y.Z).')
    }
    # Reject drive-relative paths, device paths, ADS and Windows-normalized aliases.
    if ($Destination -notmatch '^(?:[A-Z]:[\\/]|\\\\[^\\/.?][^\\/]*\\[^\\/]+\\)' -or
        $Destination.Substring(2) -match '[:*?"<>|\x00-\x1f]|[ .](?:[\\/]|$)') {
        throw (Get-OnlineText 'destination' 'Choose a new absolute Windows destination under an existing directory.')
    }
    $Output = [IO.Path]::GetFullPath($Destination).TrimEnd('\', '/')
    $Parent = [IO.Path]::GetDirectoryName($Output)
    $Leaf = [IO.Path]::GetFileName($Output)
    if (!$Parent -or !(Test-Path -LiteralPath $Parent -PathType Container) -or (Test-Path -LiteralPath $Output) -or
        $Leaf -match '^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3])\s*(?:\.|$)') {
        throw (Get-OnlineText 'destination' 'Choose a new absolute Windows destination under an existing directory.')
    }
    for ($Ancestor = Get-Item -LiteralPath $Parent -Force; $Ancestor; $Ancestor = $Ancestor.Parent) { Assert-OnlineLocal $Ancestor }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    . (Join-Path $PSScriptRoot 'portable-archives.ps1')
    . (Join-Path $PSScriptRoot 'portable-node-upgrade.ps1')
    $StagePath = Join-Path $Parent ('.dsh-online-' + [Guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $StagePath) { throw (Get-OnlineText 'stage' 'Could not allocate a new staging directory.') }
    New-OnlineDirectory $StagePath
    $Stage = $StagePath
    $TargetRoot = Join-Path $Stage 'portable'
    $Scratch = Join-Path $Stage 'scratch'
    New-OnlineDirectory $TargetRoot
    New-OnlineDirectory $Scratch
    Copy-OnlineTemplates $TargetRoot
    # Prevent ambient NODE_OPTIONS from running code during the very first Node probe.
    foreach ($Name in 'NODE_OPTIONS', 'NODE_PATH', 'NODE_EXTRA_CA_CERTS', 'NODE_TLS_REJECT_UNAUTHORIZED', 'ELECTRON_RUN_AS_NODE') {
        Set-OnlineEnv $Name $null
    }
    $NodeDir = Install-OnlineNode $TargetRoot $Scratch $NodeVersion
    Initialize-OnlinePackageEnvironment $TargetRoot $Scratch $NodeDir
    $PnpmBin = Install-OnlineCore $TargetRoot $Scratch $NodeDir $Version
    if ($Manifest) {
        Install-OnlineProfiles $Manifest.profiles $TargetRoot $Scratch $Output (Join-Path $NodeDir 'node.exe') $PnpmBin $Version
    }
    if ($CredentialPath) { Add-OnlineCredentials $TargetRoot $CredentialPath }
    Assert-OnlineLocal (Get-Item -LiteralPath $TargetRoot -Force)
    [IO.Directory]::Move($TargetRoot, $Output)
    Write-Host (Get-OnlineText 'deployed' 'Deployed DSH {0} to {1}. Open DSH Portable.exe there to launch it.' @($Version, $Output))
} catch {
    Write-Warning (Get-OnlineText 'failed' 'Online deployment failed: {0}' @($_.Exception.Message))
    $ExitCode = 1
} finally {
    foreach ($Name in $OnlineEnvironment.Keys) { [Environment]::SetEnvironmentVariable($Name, $OnlineEnvironment[$Name], 'Process') }
    if ($Stage -and (Test-Path -LiteralPath $Stage -PathType Container)) {
        try {
            $Item = Get-Item -LiteralPath $Stage -Force
            Assert-OnlineLocal $Item
            if ($Item.FullName -ine $Stage -or $Item.Name -notmatch '^\.dsh-online-[0-9a-f]{32}\z' -or $Item.Parent.FullName -ine $Parent) {
                throw (Get-OnlineText 'unsafeCleanup' 'Unexpected staging directory path.')
            }
            Remove-Item -LiteralPath $Item.FullName -Recurse -Force
        } catch { Write-Warning (Get-OnlineText 'cleanup' 'Could not clean the deployment staging directory: {0}' @($Stage)) }
    }
}
exit $ExitCode
