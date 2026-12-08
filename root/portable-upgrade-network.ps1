
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
# Dot-source from upgrade-dsh.ps1. Windows PowerShell 5.1 compatible.
function Set-UpgradeNetwork([int]$TimeoutSeconds, [hashtable]$PreviousEnvironment) {
    $Network = @{
        NPM_CONFIG_FETCH_TIMEOUT = [string]($TimeoutSeconds * 1000)
        NPM_CONFIG_FETCH_RETRIES = '1'
        NPM_CONFIG_FETCH_RETRY_MINTIMEOUT = '1000'
        NPM_CONFIG_FETCH_RETRY_MAXTIMEOUT = '3000'
    }
    foreach ($Name in @($Network.Keys)) {
        $Network[($Name -replace '^NPM_', 'PNPM_')] = $Network[$Name]
    }
    # For Git dependencies, libcurl applies a low-speed timeout.
    $GitIndex = 0
    if ($env:GIT_CONFIG_COUNT -and ![int]::TryParse($env:GIT_CONFIG_COUNT, [ref]$GitIndex)) {
        throw (Get-PortableText 'portable-upgrade-network.1' 'Invalid GIT_CONFIG_COUNT in the current environment.')
    }
    if ($GitIndex -lt 0) { throw (Get-PortableText 'portable-upgrade-network.2' 'Invalid GIT_CONFIG_COUNT in the current environment.') }
    $GitOptions = [ordered]@{ 'http.lowSpeedLimit' = '1'; 'http.lowSpeedTime' = [string]$TimeoutSeconds }
    foreach ($Key in $GitOptions.Keys) {
        $Network["GIT_CONFIG_KEY_$GitIndex"] = $Key
        $Network["GIT_CONFIG_VALUE_$GitIndex"] = $GitOptions[$Key]
        $GitIndex++
    }
    $Network.GIT_CONFIG_COUNT = [string]$GitIndex
    Set-PortableNetworkEnvironment $Network $PreviousEnvironment
}

function Invoke-UpgradeNpm([string]$NodeExe, [string]$Label, [string[]]$Arguments) {
    $NpmCli = Join-Path ([IO.Path]::GetDirectoryName($NodeExe)) 'node_modules\npm\bin\npm-cli.js'
    $Start = [Diagnostics.ProcessStartInfo]::new()
    $Start.FileName = $NodeExe
    $Start.WorkingDirectory = (Get-Location).ProviderPath
    $Start.UseShellExecute = $false
    $Start.RedirectStandardOutput = $true
    $Start.RedirectStandardError = $true
    $Start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $Start.StandardErrorEncoding = [Text.Encoding]::UTF8
    $Start.Arguments = (@($NpmCli) + $Arguments | ForEach-Object {
        $Argument = $_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1'
        '"' + $Argument + '"'
    }) -join ' '
    $Process = [Diagnostics.Process]::Start($Start)
    $Clock = [Diagnostics.Stopwatch]::StartNew()
    $NextReport = 15
    try {
        $Streams = @($Process.StandardOutput, $Process.StandardError)
        $Reads = @($Streams[0].ReadLineAsync(), $Streams[1].ReadLineAsync())
        while ($Reads[0] -or $Reads[1]) {
            $Pending = @($Reads | Where-Object { $_ })
            [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$Pending, 1000)
            for ($Index = 0; $Index -lt $Streams.Count; $Index++) {
                $Read = $Reads[$Index]
                if (!$Read -or !$Read.IsCompleted) { continue }
                $Line = $Read.GetAwaiter().GetResult()
                if ($null -eq $Line) { $Reads[$Index] = $null }
                else { Write-Host $Line; $Reads[$Index] = $Streams[$Index].ReadLineAsync() }
            }
            if ($Clock.Elapsed.TotalSeconds -ge $NextReport) {
                Write-Host (Get-PortableText 'portable-upgrade-network.3' '[PROGRESS] {0} is still running ({1:mm\:ss} elapsed).' @($Label, $Clock.Elapsed))
                $NextReport += 15
            }
        }
        while (!$Process.WaitForExit(1000)) {
            if ($Clock.Elapsed.TotalSeconds -ge $NextReport) {
                Write-Host (Get-PortableText 'portable-upgrade-network.4' '[PROGRESS] {0} is still running ({1:mm\:ss} elapsed).' @($Label, $Clock.Elapsed))
                $NextReport += 15
            }
        }
        Write-Host (Get-PortableText 'portable-upgrade-network.5' '[PROGRESS] {0} finished in {1:mm\:ss} (exit {2}).' @($Label, $Clock.Elapsed, $Process.ExitCode))
        return $Process.ExitCode
    } finally {
        if (!$Process.HasExited) {
            # Stop the npm subprocess if the updater is interrupted while it owns staging files.
            try { $Process.Kill(); [void]$Process.WaitForExit(2000) } catch {}
        }
        $Process.Dispose()
    }
}
