[CmdletBinding()]
param(
    [ValidateRange(0, 65535)][int]$Port = 3080,
    [string]$BindAddress = '127.0.0.1',
    [switch]$NoOpen,
    [switch]$NonInteractive,
    [switch]$CheckOnly,
    [switch]$NoPause
)
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')


$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
. (Join-Path $Root 'portable-environment.ps1')
Set-PortableEnvironment $Root
$Node = Join-Path $Root 'runtime\node\node.exe'
$Npm = Join-Path $Root 'runtime\node\npm.cmd'
$Pnpm = Join-Path $Root 'node_modules\.bin\pnpm.cmd'
$Dsh = Join-Path $Root 'node_modules\.bin\dsh.cmd'
$OpenAlexHelper = Join-Path $Root 'portable-openalex.cjs'
$Overlay = $null
$OverlayCreated = $false

function Get-BindError([Net.IPAddress]$Address, [int]$TcpPort) {
    $Listener = [Net.Sockets.TcpListener]::new($Address, $TcpPort)
    try {
        $Listener.ExclusiveAddressUse = $true
        $Listener.Start()
    } catch {
        $Cause = $_.Exception.GetBaseException()
        if ($Cause -isnot [Net.Sockets.SocketException]) { throw }
        return $Cause.SocketErrorCode
    } finally { $Listener.Stop() }
}

function Get-ListenerSnapshot([Net.IPAddress]$Address) {
    $Wildcard = if ($Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) { '0.0.0.0' } else { '::' }
    $Addresses = @($Address.ToString(), $Wildcard)
    $Listeners = @{}
    # Match the remote port-zero endpoint so localized state labels are immaterial.
    $Endpoint = '^\s+TCP\s+(?<ip>\[[^\]]+\]|\S+):(?<port>\d+)\s+(?:0\.0\.0\.0|\[::\]):0\s+\S+\s+(?<pid>\d+)\s*$'
    try {
        foreach ($Line in (& netstat.exe -ano)) {
            if ($Line -match $Endpoint -and $Matches.ip.Trim('[', ']') -in $Addresses) {
                $TcpPort = [int]$Matches.port
                $Owner = [int]$Matches.pid
                if (!$Listeners.ContainsKey($TcpPort)) { $Listeners[$TcpPort] = @() }
                if ($Owner -notin $Listeners[$TcpPort]) { $Listeners[$TcpPort] += $Owner }
            }
        }
    } catch {
        Write-Warning (Get-PortableText 'start-portable.1' '[PORT] Could not list listeners. Port selection will continue using bind results.')
    }
    return $Listeners
}

function Confirm-PortRelease([Net.IPAddress]$Address, [int]$TcpPort, [int[]]$Owners) {
    if ($Owners.Count -ne 1 -or $Owners[0] -le 4 -or $Owners[0] -eq $PID) {
        Write-Host ((Get-PortableText 'start-portable.2' '[PORT] Listener PID(s): {0}. Moving to the next port.') -f ($Owners -join ', '))
        return
    }
    $Process = Get-Process -Id $Owners[0] -ErrorAction SilentlyContinue
    if (!$Process) { return }
    Write-Host (Get-PortableText 'start-portable.3' '[PORT] Listener: {0}, PID {1}.' @(($($Process.ProcessName)), ($($Process.Id))))
    if ($NonInteractive -or $CheckOnly) { return }
    try { $Started = $Process.StartTime } catch { return }
    if ((Read-Host (Get-PortableText 'start-portable.4' 'Stop this process and retry this port? Active work in that process may be lost [y/N]')) -notmatch '^(y|yes)$') { return }
    try {
        $CurrentOwners = (Get-ListenerSnapshot $Address)[$TcpPort]
        $Current = Get-Process -Id $Process.Id -ErrorAction Stop
        if ($CurrentOwners.Count -ne 1 -or $CurrentOwners[0] -ne $Process.Id -or $Current.StartTime -ne $Started) {
            Write-Warning (Get-PortableText 'start-portable.5' '[PORT] The listening process changed before it could be stopped.')
            return
        }
        Stop-Process -InputObject $Current -ErrorAction Stop
        [void]$Current.WaitForExit(2000)
    } catch {
        Write-Warning (Get-PortableText 'start-portable.6' '[PORT] Could not release port {0}: {1}' @((${TcpPort}), ($($_.Exception.Message))))
    }
}

function Write-SkippedPorts([int]$From, [int]$Through, [string]$Code) {
    if (!$From) { return }
    $Range = if ($From -eq $Through) { [string]$From } else { "$From-$Through" }
    Write-Host (Get-PortableText 'start-portable.7' '[PORT] Skipped {0} ({1}, no matching listener).' @(($Range), ($Code)))
}

function Select-WebPort([Net.IPAddress]$Address, [int]$FirstPort) {
    $FallbackPort = 30808
    $LastPort = [Math]::Min([Math]::Max($FirstPort, $FallbackPort) + 511, 65535)
    $Listeners = $null
    $SkippedFrom = 0
    $SkippedCode = $null
    for ($Candidate = $FirstPort; $FirstPort -ne 0 -and $Candidate -le $LastPort; $Candidate++) {
        if ($Candidate -eq ($FirstPort + 3) -and $Candidate -lt $FallbackPort) {
            Write-SkippedPorts $SkippedFrom ($Candidate - 1) $SkippedCode
            $SkippedFrom = 0
            $SkippedCode = $null
            $Candidate = $FallbackPort
            Write-Host (Get-PortableText 'start-portable.8' '[PORT] Three consecutive unavailable ports. Continuing from {0}.' @(($FallbackPort)))
        }
        $BindError = Get-BindError $Address $Candidate
        if ($null -eq $BindError) {
            Write-SkippedPorts $SkippedFrom ($Candidate - 1) $SkippedCode
            return $Candidate
        }
        switch ($BindError) {
            AddressAlreadyInUse { $Code = 'EADDRINUSE' }
            AccessDenied { $Code = 'EACCES' }
            default { throw (Get-PortableText 'start-portable.9' 'Cannot bind {0}:{1} ({2}). Check the bind address.' @((${Address}), (${Candidate}), ($BindError))) }
        }
        if ($null -eq $Listeners) { $Listeners = Get-ListenerSnapshot $Address }
        $Owners = $Listeners[$Candidate]
        if (!$Owners) {
            if ($SkippedCode -ne $Code) {
                Write-SkippedPorts $SkippedFrom ($Candidate - 1) $SkippedCode
                $SkippedFrom = $Candidate
                $SkippedCode = $Code
            }
            continue
        }
        Write-SkippedPorts $SkippedFrom ($Candidate - 1) $SkippedCode
        $SkippedFrom = 0
        $SkippedCode = $null
        Write-Host (Get-PortableText 'start-portable.10' '[PORT] {0}:{1} is unavailable ({2}).' @((${Address}), (${Candidate}), ($Code)))
        Confirm-PortRelease $Address $Candidate $Owners
        if ($null -eq (Get-BindError $Address $Candidate)) { return $Candidate }
    }
    Write-SkippedPorts $SkippedFrom $LastPort $SkippedCode
    if ($FirstPort) { Write-Host (Get-PortableText 'start-portable.11' '[PORT] No available fixed port in the scanned ranges. Asking Windows to assign one.') }
    $BindError = Get-BindError $Address 0
    if ($null -ne $BindError) { throw (Get-PortableText 'start-portable.12' 'Windows could not assign a TCP port on {0} ({1}). Check local network policy or specify -Port.' @(($Address), ($BindError))) }
    return 0
}

function Get-OpenAlexState {
    $Json = & $Node $OpenAlexHelper --inspect
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'start-portable.13' 'Could not inspect the OpenAlex profile configuration.') }
    return ConvertFrom-Json -InputObject ($Json -join "`n")
}

function Restore-OpenAlex {
    $Directory = Join-Path $Root 'tools\openalex'
    if (!(Test-Path -LiteralPath $Npm -PathType Leaf)) { throw (Get-PortableText 'start-portable.14' 'Portable npm is missing: {0}' @(($Npm))) }
    foreach ($Path in @((Join-Path $Root 'tools'), $Directory, (Join-Path $Directory 'node_modules'))) {
        if ((Test-Path -LiteralPath $Path) -and
            ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw (Get-PortableText 'start-portable.15' 'Replace the linked directory with a local directory before repair: {0}' @(($Path)))
        }
    }
    Push-Location -LiteralPath $Directory
    try {
        & $Npm ci --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'start-portable.16' 'npm ci failed (exit {0}).' @(($LASTEXITCODE))) }
    } finally { Pop-Location }
}

function Find-PortableEdge {
    foreach ($Hive in @('HKCU:', 'HKLM:')) {
        foreach ($AppPaths in @('SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths', 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths')) {
            $Key = Get-Item -LiteralPath "$Hive\$AppPaths\msedge.exe" -ErrorAction SilentlyContinue
            if (!$Key) { continue }
            $Candidate = ([string]$Key.GetValue('')).Trim().Trim('"')
            if ([IO.Path]::IsPathRooted($Candidate) -and (Test-Path -LiteralPath $Candidate -PathType Leaf)) {
                return $Candidate
            }
        }
    }
    foreach ($Directory in @(${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramFiles, $env:LOCALAPPDATA)) {
        if (!$Directory) { continue }
        $Candidate = Join-Path $Directory 'Microsoft\Edge\Application\msedge.exe'
        if (Test-Path -LiteralPath $Candidate -PathType Leaf) { return $Candidate }
    }
}

function Open-PortableWeb([string]$Edge, [uri]$Url) {
    try {
        $Start = [Diagnostics.ProcessStartInfo]::new($Edge, '"' + $Url.AbsoluteUri + '"')
        $Start.UseShellExecute = $false
        foreach ($Name in @($Start.EnvironmentVariables.Keys)) {
            if ($Name -match '^DSH_|KEY|PASSWORD|SECRET|TOKEN') { $Start.EnvironmentVariables.Remove($Name) }
        }
        $Browser = [Diagnostics.Process]::Start($Start)
        if (!$Browser) { throw (Get-PortableText 'start-portable.17' 'Microsoft Edge could not be started.') }
        try {
            if ($Browser.WaitForExit(200) -and $Browser.ExitCode -ne 0) { throw (Get-PortableText 'start-portable.18' 'Microsoft Edge exited during startup.') }
        } finally { $Browser.Dispose() }
        Write-Host (Get-PortableText 'start-portable.19' '[BROWSER] Sent the DSH Web address to Microsoft Edge.')
    } catch {
        Write-Warning (Get-PortableText 'start-portable.20' '[BROWSER] Microsoft Edge could not be started. Using the Windows default browser.')
        try { Start-Process -FilePath $Url.AbsoluteUri -ErrorAction Stop }
        catch { Write-Warning (Get-PortableText 'start-portable.21' '[BROWSER] Could not open the browser. Use the dsh web URL printed above.') }
    }
}

$ExitCode = 1
Push-Location -LiteralPath $Root
try {
    $Address = [Net.IPAddress]::Parse($BindAddress)
    if ($Address.Equals([Net.IPAddress]::Any) -or $Address.Equals([Net.IPAddress]::IPv6Any) -or
        ($Address.IsIPv4MappedToIPv6 -and $Address.MapToIPv4().Equals([Net.IPAddress]::Any))) {
        throw (Get-PortableText 'start-portable.22' 'Specify one concrete local IP address with -BindAddress.')
    }
    foreach ($Required in @($Node, $Pnpm, $Dsh, $OpenAlexHelper)) {
        if (!(Test-Path -LiteralPath $Required -PathType Leaf)) { throw (Get-PortableText 'start-portable.23' 'Required portable file missing: {0}' @(($Required))) }
    }
    if (!$CheckOnly) {
        foreach ($Dir in @('data', 'workspace', 'cache\npm', 'cache\pnpm-store', 'config', 'logs')) {
            [IO.Directory]::CreateDirectory((Join-Path $Root $Dir)) | Out-Null
        }
    }
    Write-Host (Get-PortableText 'start-portable.24' 'DeepSeek Harness Portable')
    Write-Host (Get-PortableText 'start-portable.25' 'ROOT     = {0}' @(($Root)))
    Write-Host (Get-PortableText 'start-portable.26' 'DSH_HOME = {0}' @(($env:DSH_HOME)))
    $NodeVersion = & $Node --version
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'start-portable.27' 'Portable Node version check failed.') }
    $PnpmVersion = & $Pnpm --version
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'start-portable.28' 'Portable pnpm version check failed.') }
    Write-Host (Get-PortableText 'start-portable.29' 'Node     = {0}' @(($NodeVersion)))
    Write-Host (Get-PortableText 'start-portable.30' 'pnpm     = {0}' @(($PnpmVersion)))

    $RepairFlags = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Root 'repair-pnpm-store.ps1'), '-Root', $Root)
    if ($NonInteractive) { $RepairFlags += '-NonInteractive' }
    if ($CheckOnly) { $RepairFlags += '-CheckOnly' }
    & powershell.exe @RepairFlags
    $StoreOk = $LASTEXITCODE -eq 0
    if (!$StoreOk -and !$CheckOnly) {
        Write-Warning (Get-PortableText 'start-portable.31' '[PNPM] The Web Profile still needs attention.')
        if (!$NonInteractive -and (Read-Host (Get-PortableText 'start-portable.32' 'Continue starting DSH? [y/N]')) -notmatch '^(y|yes)$') { throw (Get-PortableText 'start-portable.33' 'Startup canceled.') }
    }

    $OpenAlexCheckOk = $true
    try {
        $OpenAlex = Get-OpenAlexState
    } catch {
        $OpenAlexCheckOk = $false
        $OpenAlex = $null
        Write-Warning (Get-PortableText 'start-portable.34' '[OpenAlex] {0}' @(($($_.Exception.Message))))
    }
    if ($OpenAlex.configured -and !$OpenAlex.entry) {
        Write-Warning (Get-PortableText 'start-portable.35' '[OpenAlex] {0}' @(($($OpenAlex.problem))))
        if (!$OpenAlex.manifest -or !$OpenAlex.lock) {
            Write-Warning (Get-PortableText 'start-portable.36' '[OpenAlex] Restore both tools\openalex\package.json and package-lock.json to enable locked recovery.')
        } elseif (!$CheckOnly -and !$NonInteractive -and
            (Read-Host (Get-PortableText 'start-portable.37' 'Restore OpenAlex from its npm lockfile? npm ci rebuilds its node_modules [y/N]')) -match '^(y|yes)$') {
            try {
                Restore-OpenAlex
                $OpenAlex = Get-OpenAlexState
                if (!$OpenAlex.entry) { throw $OpenAlex.problem }
            } catch {
                Write-Warning (Get-PortableText 'start-portable.38' '[OpenAlex] {0}' @(($($_.Exception.Message))))
            }
        } elseif ($NonInteractive -or $CheckOnly) {
            Write-Host (Get-PortableText 'start-portable.39' '[OpenAlex] Run start.cmd interactively to offer locked recovery.')
        }
    }
    if ($OpenAlex.entry) { Write-Host (Get-PortableText 'start-portable.40' '[OpenAlex] Verified entry: {0}' @(($($OpenAlex.entry)))) }

    $DshArgs = @('--profile', 'web')
    if (!$CheckOnly -and $OpenAlex.configured) {
        $Overlay = Join-Path $Root ('cache\portable-openalex-' + [Guid]::NewGuid().ToString('N') + '.yml')
        $Action = if ($OpenAlex.entry) { 'run' } else { 'disable' }
        if ($Action -eq 'disable') { Write-Warning (Get-PortableText 'start-portable.41' '[OpenAlex] The local MCP will be skipped for this launch.') }
        & $Node $OpenAlexHelper --overlay $Overlay $Action
        if ($LASTEXITCODE -ne 0) {
            Write-Warning (Get-PortableText 'start-portable.42' '[OpenAlex] Could not prepare the launch overlay. DSH will use the original profile.')
        } else {
            $OverlayCreated = $true
            $DshArgs += @('--patch', $Overlay)
        }
    }
    $SelectedPort = Select-WebPort $Address $Port
    $OriginHost = if ($Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) { "[$Address]" } else { $Address.ToString() }
    if ($SelectedPort) {
        Write-Host (Get-PortableText 'start-portable.43' '[PORT] Web address: http://{0}:{1}' @((${OriginHost}), ($SelectedPort)))
    } else {
        Write-Host (Get-PortableText 'start-portable.44' '[PORT] Windows can assign a port. DSH will print the Web address when it starts.')
    }
    if ($CheckOnly) {
        $ExitCode = if ($StoreOk -and $OpenAlexCheckOk -and (!$OpenAlex.configured -or $OpenAlex.entry)) { 0 } else { 1 }
    } else {
        $DshArgs += @('--host', $Address.ToString(), '--port', [string]$SelectedPort)
        $Edge = $null
        if (!$NoOpen -and !$env:SSH_CONNECTION -and !$env:SSH_TTY) { $Edge = Find-PortableEdge }
        if ($NoOpen -or $Edge) { $DshArgs += '--no-open' }
        if ($Edge) {
            # Wait for DSH's ready line, which carries the actual port and the current login URL.
            $BrowserRequested = $false
            $PreviousEncoding = [Console]::OutputEncoding
            try {
                # PowerShell 5.1 decodes piped native stdout using the console encoding.
                [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
                & $Dsh @DshArgs | ForEach-Object {
                    Write-Output $_
                    if (!$BrowserRequested -and $_ -cmatch '^dsh web: (https?://[^\s"<>]+)$') {
                        [uri]$ReadyUrl = $null
                        if ([uri]::TryCreate($Matches[1], [UriKind]::Absolute, [ref]$ReadyUrl)) {
                            $BrowserRequested = $true
                            Open-PortableWeb $Edge $ReadyUrl
                        }
                    }
                }
            } finally {
                [Console]::OutputEncoding = $PreviousEncoding
            }
        } else {
            & $Dsh @DshArgs
        }
        $ExitCode = $LASTEXITCODE
        Write-Host (Get-PortableText 'start-portable.45' 'DSH exited with code {0}' @(($ExitCode)))
    }
} catch {
    Write-Warning (Get-PortableText 'start-portable.46' '[START] {0}' @(($($_.Exception.Message))))
} finally {
    if ($OverlayCreated) { Remove-Item -LiteralPath $Overlay -ErrorAction SilentlyContinue }
    Pop-Location
    if (!$NoPause -and !$NonInteractive -and !$CheckOnly) { [void](Read-Host (Get-PortableText 'start-portable.47' 'Press Enter to close')) }
}
exit $ExitCode
