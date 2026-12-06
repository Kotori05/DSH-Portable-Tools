
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
# Download PortableGit only after a Profile operation has confirmed it needs Git.
function Invoke-PortableGitRequest([string]$NodeExe, [uri]$Uri, [string]$OutFile, [string]$ProxyMode, [int]$RequestTimeoutSeconds) {
    $PreviousProxy = $env:PORTABLE_GIT_SYSTEM_PROXY
    try {
        $env:PORTABLE_GIT_SYSTEM_PROXY = $null
        if ($ProxyMode -eq 'Configured' -and !($env:NPM_CONFIG_HTTPS_PROXY -or $env:HTTPS_PROXY -or $env:ALL_PROXY -or $env:NPM_CONFIG_PROXY -or $env:HTTP_PROXY)) {
            $SystemProxy = [Net.WebRequest]::DefaultWebProxy
            if ($SystemProxy -and !$SystemProxy.IsBypassed($Uri)) { $env:PORTABLE_GIT_SYSTEM_PROXY = $SystemProxy.GetProxy($Uri).AbsoluteUri }
        }
        $DownloadHelper = Join-Path $PSScriptRoot 'portable-git-download.cjs'
        if ($OutFile) { & $NodeExe $DownloadHelper $Uri.AbsoluteUri $OutFile $ProxyMode $RequestTimeoutSeconds | Out-Host }
        else { $Response = & $NodeExe $DownloadHelper $Uri.AbsoluteUri '-' $ProxyMode $RequestTimeoutSeconds }
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'portable-git-install.1' '[GIT] Download request to {0} failed. See the [GIT] error above.' @(($($Uri.Host)))) }
        if (!$OutFile) { return ($Response -join "`n") }
    } finally { $env:PORTABLE_GIT_SYSTEM_PROXY = $PreviousProxy }
}

function Install-PortableGit([string]$Root, [string]$ProxyMode, [int]$RequestTimeoutSeconds) {
    $WindowsArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    $Flavor = @{ AMD64 = '64-bit'; ARM64 = 'arm64'; x86 = '32-bit' }[$WindowsArch]
    if (!$Flavor) { throw (Get-PortableText 'portable-git-install.2' '[GIT] Cannot select PortableGit for Windows architecture ''{0}''. Specify a working installation with -GitPath.' @(($WindowsArch))) }

    $Runtime = Join-Path $Root 'runtime'
    $GitRoot = Join-Path $Runtime 'git'
    foreach ($Directory in $Runtime, $GitRoot) {
        if (Test-Path -LiteralPath $Directory) {
            $Item = Get-Item -LiteralPath $Directory -Force
            if (!$Item.PSIsContainer -or ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw (Get-PortableText 'portable-git-install.3' '[GIT] Automatic installation requires a local directory at {0}. Use -GitPath for a Git installation elsewhere.' @(($Directory)))
            }
        }
    }

    $OriginalPath = $env:PATH
    $NodeExe = Join-Path $Runtime 'node\node.exe'
    $Stage = Join-Path $Runtime ('.git-' + [Guid]::NewGuid().ToString('N').Substring(0, 16))
    New-Item -ItemType Directory -Path $Stage | Out-Null
    try {
        Write-Host (Get-PortableText 'portable-git-install.4' '[GIT] Looking up the latest stable PortableGit on GitHub...')
        $IndexUrl = [uri]'https://api.github.com/repos/git-for-windows/git/releases/latest'
        $Release = Invoke-PortableGitRequest $NodeExe $IndexUrl '' $ProxyMode $RequestTimeoutSeconds | ConvertFrom-Json
        $Tag = [string]$Release.tag_name
        if ($Tag -cnotmatch '^v\d+\.\d+\.\d+\.windows\.\d+$' -or $Release.prerelease -or $Release.draft) {
            throw (Get-PortableText 'portable-git-install.5' '[GIT] The official release response did not contain a stable Git for Windows release.')
        }
        $NamePattern = '^PortableGit-\d+\.\d+\.\d+(?:\.\d+)?-' + [regex]::Escape($Flavor) + '\.7z\.exe$'
        $Assets = @($Release.assets | Where-Object { $_.name -cmatch $NamePattern -and $_.state -eq 'uploaded' })
        if ($Assets.Count -ne 1) { throw (Get-PortableText 'portable-git-install.6' '[GIT] No unique PortableGit asset is available for {0} in {1}. Specify an existing Git with -GitPath.' @(($WindowsArch), ($Tag))) }
        $Asset = $Assets[0]
        if ($Asset.digest -notmatch '^sha256:([0-9a-f]{64})$') { throw (Get-PortableText 'portable-git-install.7' '[GIT] The release asset did not include a valid SHA-256 digest.') }
        $ExpectedHash = $Matches[1]
        $AssetUrl = [uri]('https://github.com/git-for-windows/git/releases/download/' + $Tag + '/' + $Asset.name)
        if ($Asset.browser_download_url -cne $AssetUrl.AbsoluteUri) { throw (Get-PortableText 'portable-git-install.8' '[GIT] The release asset URL differs from the official Git for Windows download path.') }

        $Archive = Join-Path $Stage $Asset.name
        Write-Host ((Get-PortableText 'portable-git-install.9' '[GIT] Downloading {0} ({1:N1} MiB)...') -f $Asset.name, ($Asset.size / 1MB))
        Invoke-PortableGitRequest $NodeExe $AssetUrl $Archive $ProxyMode $RequestTimeoutSeconds
        if ((Get-FileHash -LiteralPath $Archive -Algorithm SHA256).Hash -ine $ExpectedHash) { throw (Get-PortableText 'portable-git-install.10' '[GIT] PortableGit SHA-256 verification failed.') }

        # The official self-extractor defaults to PortableGit beside the archive.
        $Payload = Join-Path $Stage 'PortableGit'
        Write-Host (Get-PortableText 'portable-git-install.11' '[GIT] SHA-256 verified. Extracting PortableGit...')
        $Extractor = Start-Process -FilePath $Archive -ArgumentList '-y -gm2' -WorkingDirectory $Stage -Wait -PassThru
        try {
            if ($Extractor.ExitCode -ne 0) { throw (Get-PortableText 'portable-git-install.12' '[GIT] PortableGit extraction failed (exit {0}).' @(($($Extractor.ExitCode)))) }
        } finally { $Extractor.Dispose() }
        [void](Add-PortableGitToPath $Root $Payload)
        $env:PATH = $OriginalPath

        $Destination = $GitRoot
        if (Test-Path -LiteralPath $GitRoot) {
            $DirectoryName = $Asset.name -creplace '\.7z\.exe$', ''
            $Destination = Join-Path $GitRoot $DirectoryName
            if (Test-Path -LiteralPath $Destination) { $Destination += '-' + [Guid]::NewGuid().ToString('N') }
        }
        [IO.Directory]::Move($Payload, $Destination)
        [void](Add-PortableGitToPath $Root $Destination)
        Write-Host (Get-PortableText 'portable-git-install.13' '[GIT] PortableGit is ready at {0}.' @(($Destination)))
    } catch {
        $env:PATH = $OriginalPath
        throw
    } finally {
        # Only remove the fresh staging directory we created. The installed Git lives outside it.
        if ([IO.Path]::GetDirectoryName($Stage) -ieq $Runtime -and [IO.Path]::GetFileName($Stage) -match '^\.git-[0-9a-f]{16}$' -and
            (Test-Path -LiteralPath $Stage -PathType Container) -and !((Get-Item -LiteralPath $Stage -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            & $NodeExe -e 'require(`node:fs`).rmSync(process.argv[1], {recursive:true, force:true, maxRetries:2})' $Stage
            if ($LASTEXITCODE -ne 0) { Write-Warning (Get-PortableText 'portable-git-install.14' '[GIT] Could not remove the temporary directory {0}.' @(($Stage))) }
        }
    }
}
