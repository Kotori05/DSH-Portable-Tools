function Select-PortableProxyMode([string]$Mode, [switch]$NonInteractive) {
    if ($Mode) { return $Mode }
    if (!$NonInteractive) {
        while ($true) {
            $Answer = ([string](Read-Host (Get-PortableText 'proxy.prompt' 'Use this computer''s proxy settings for this operation? [Y/n]'))).Trim()
            if ($Answer -in '', 'y', 'yes') { break }
            if ($Answer -in 'n', 'no') { return 'Direct' }
            Write-Warning (Get-PortableText 'proxy.answer' 'Enter Y to use the configured proxies or N to connect directly.')
        }
    }
    return 'Configured'
}

function Get-PortableProxySettings([string]$Mode) {
    $Explicit = $null
    $SystemProxy = $null
    if ($Mode -eq 'Configured') {
        $Explicit = @($env:NPM_CONFIG_HTTPS_PROXY, $env:PNPM_CONFIG_HTTPS_PROXY, $env:HTTPS_PROXY, $env:ALL_PROXY,
            $env:NPM_CONFIG_PROXY, $env:PNPM_CONFIG_PROXY, $env:HTTP_PROXY) |
            Where-Object { $_ -and $_ -notin 'null', 'false' } | Select-Object -First 1
        if (!$Explicit) { $SystemProxy = [Net.WebRequest]::GetSystemWebProxy() }
    }
    [pscustomobject]@{
        Mode = $Mode
        Explicit = $Explicit
        SystemProxy = $SystemProxy
        Bypass = $(if ($env:NO_PROXY) { $env:NO_PROXY } else { $env:NPM_CONFIG_NOPROXY })
    }
}

function Test-PortableProxyBypass([uri]$Uri, [string]$Bypass) {
    foreach ($Entry in ($Bypass -split ',')) {
        $HostName = $Entry.Trim().TrimStart('.')
        if ($HostName -eq '*') { return $true }
        if ($HostName -match '^([^:]+):(\d+)$') {
            if ($Uri.Port -ne [int]$Matches[2]) { continue }
            $HostName = $Matches[1]
        }
        if ($HostName -and ($Uri.Host -ieq $HostName -or $Uri.Host.EndsWith('.' + $HostName, [StringComparison]::OrdinalIgnoreCase))) { return $true }
    }
    return $false
}

function Get-PortableProxyAddress($Settings, [uri]$Uri) {
    if ($Settings.Mode -eq 'Direct' -or (Test-PortableProxyBypass $Uri $Settings.Bypass)) { return }
    if ($Settings.Explicit) { return [string]$Settings.Explicit }
    if ($Settings.SystemProxy -and !$Settings.SystemProxy.IsBypassed($Uri)) {
        $Address = $Settings.SystemProxy.GetProxy($Uri)
        if ($Address -and $Address -ne $Uri) { return $Address.AbsoluteUri }
    }
}

function Get-PortableRequestProxy($Settings, [uri]$Uri) {
    if ($Settings.Mode -ne 'Direct' -and !(Test-PortableProxyBypass $Uri $Settings.Bypass)) {
        if ($Settings.SystemProxy) { return $Settings.SystemProxy }
        if ($Settings.Explicit) {
            $Address = [uri]$Settings.Explicit
            $Proxy = [Net.WebProxy]::new($Address)
            if ($Address.UserInfo) {
                $UserInfo = $Address.UserInfo -split ':', 2
                $Proxy.Credentials = [Net.NetworkCredential]::new([uri]::UnescapeDataString($UserInfo[0]), [uri]::UnescapeDataString([string]$UserInfo[1]))
            }
            return $Proxy
        }
    }
    return [Net.GlobalProxySelection]::GetEmptyWebProxy()
}

function Set-PortableNetworkEnvironment([hashtable]$Values, [hashtable]$Previous) {
    foreach ($Name in $Values.Keys) {
        if (!$Previous.ContainsKey($Name)) { $Previous[$Name] = [Environment]::GetEnvironmentVariable($Name, 'Process') }
        [Environment]::SetEnvironmentVariable($Name, $Values[$Name], 'Process')
    }
}

function Set-PortableProxyEnvironment($Settings, [hashtable]$Previous) {
    if ($Settings.Mode -eq 'Direct') {
        $Values = @{
            NO_PROXY = '*'; NPM_CONFIG_NOPROXY = '*'; PNPM_CONFIG_NO_PROXY = '*'; PNPM_CONFIG_NOPROXY = '*'
            NPM_CONFIG_PROXY = 'null'; NPM_CONFIG_HTTPS_PROXY = 'null'; NPM_CONFIG_HTTP_PROXY = $null
            PNPM_CONFIG_PROXY = 'false'; PNPM_CONFIG_HTTPS_PROXY = 'null'; PNPM_CONFIG_HTTP_PROXY = 'null'
            HTTP_PROXY = $null; HTTPS_PROXY = $null; ALL_PROXY = $null; PROXY = $null
            GIT_CONFIG_PARAMETERS = ([string]$env:GIT_CONFIG_PARAMETERS + " 'http.proxy='").Trim()
        }
    } else {
        $Values = @{}
        $RegistryProxy = Get-PortableProxyAddress $Settings ([uri]'https://registry.npmjs.org/')
        if ($RegistryProxy -and !$env:HTTPS_PROXY) { $Values.HTTPS_PROXY = $RegistryProxy }
        if ($Settings.SystemProxy -and $RegistryProxy) {
            # npm/pnpm use environment proxy settings instead of the Windows proxy API.
            $Bypass = @($Settings.Bypass -split ',' | Where-Object { $_ })
            foreach ($HostName in 'github.com', 'api.github.com', 'codeload.github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com') {
                if ($Settings.SystemProxy.IsBypassed([uri]"https://$HostName/")) { $Bypass += $HostName }
            }
            if ($Bypass.Count) { $Values.NO_PROXY = $Bypass -join ',' }
        }
    }
    Set-PortableNetworkEnvironment $Values $Previous
}

function Restore-PortableNetworkEnvironment([hashtable]$Previous) {
    foreach ($Name in $Previous.Keys) { [Environment]::SetEnvironmentVariable($Name, $Previous[$Name], 'Process') }
}

function Invoke-PortableWebRequest($Settings, [uri]$Uri, [int]$TimeoutSeconds, [string]$OutFile) {
    # Windows PowerShell 5.1 has no Invoke-WebRequest -NoProxy switch.
    $Previous = [Net.WebRequest]::DefaultWebProxy
    try {
        [Net.WebRequest]::DefaultWebProxy = Get-PortableRequestProxy $Settings $Uri
        $Arguments = @{ UseBasicParsing = $true; Uri = $Uri; TimeoutSec = $TimeoutSeconds }
        if ($OutFile) { $Arguments.OutFile = $OutFile }
        Invoke-WebRequest @Arguments
    } finally { [Net.WebRequest]::DefaultWebProxy = $Previous }
}
