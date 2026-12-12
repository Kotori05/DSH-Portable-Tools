
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
# Dot-source from portable PowerShell entry points.
function Get-GitExecutables([string]$Directory) {
    foreach ($Relative in 'cmd\git.exe', 'bin\git.exe', 'git.exe') { Join-Path $Directory $Relative }
}

function Add-PortableGitToPath([string]$Root, [string]$GitPath) {
    $PortableGit = Join-Path $Root 'runtime\git'
    if ($GitPath) {
        $Requested = Get-Item -LiteralPath $GitPath -ErrorAction Stop
        $Candidates = if ($Requested.PSIsContainer) { @(Get-GitExecutables $Requested.FullName) }
        elseif ($Requested.Name -ieq 'git.exe') { @($Requested.FullName) }
        else { throw (Get-PortableText 'portable-environment.1' '[GIT] Specify a Git installation directory or a file named git.exe.') }
    } else {
        $Candidates = @(Get-GitExecutables $PortableGit)
        foreach ($Directory in Get-ChildItem -LiteralPath $PortableGit -Directory -Filter 'PortableGit*' -ErrorAction SilentlyContinue) {
            $Candidates += @(Get-GitExecutables $Directory.FullName)
        }
        $Candidates += @(Get-Command git.exe -CommandType Application -All -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
        $InstallRoots = @()
        foreach ($Key in 'HKCU:\SOFTWARE\GitForWindows', 'HKLM:\SOFTWARE\GitForWindows', 'HKLM:\SOFTWARE\WOW6432Node\GitForWindows') {
            $InstallPath = (Get-ItemProperty -LiteralPath $Key -Name InstallPath -ErrorAction SilentlyContinue).InstallPath
            if ($InstallPath) { $InstallRoots += [Environment]::ExpandEnvironmentVariables($InstallPath) }
        }
        foreach ($Directory in @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)}) | Select-Object -Unique) {
            if ($Directory) { $InstallRoots += Join-Path $Directory 'Git' }
        }
        if ($env:LOCALAPPDATA) { $InstallRoots += Join-Path $env:LOCALAPPDATA 'Programs\Git' }
        foreach ($Directory in $InstallRoots | Select-Object -Unique) {
            if ([IO.Path]::IsPathRooted($Directory)) { $Candidates += @(Get-GitExecutables $Directory) }
        }
    }

    $NodeExe = Join-Path $Root 'runtime\node\node.exe'
    $Probe = @'
const result = require(`node:child_process`).spawnSync(process.argv[1], [`--version`], {
  stdio: [`ignore`, `inherit`, `ignore`], windowsHide: true, timeout: 5000,
});
if (result.status !== 0) {
  console.log(result.error?.code ?? result.signal ?? `exit ${result.status}`);
  process.exitCode = 1;
}
'@
    foreach ($Candidate in $Candidates | Select-Object -Unique) {
        if ($Candidate.Contains(';') -or !(Test-Path -LiteralPath $Candidate -PathType Leaf)) { continue }
        $Report = @(& $NodeExe -e $Probe $Candidate)
        $ProbeExit = $LASTEXITCODE
        $Version = $Report | Where-Object { $_ -match '^git version ' } | Select-Object -First 1
        if ($ProbeExit -ne 0 -or !$Version) {
            $Reason = if ($ProbeExit -ne 0 -and $Report.Count) { $Report[-1] } else { 'unexpected version output' }
            Write-Warning (Get-PortableText 'portable-environment.2' '[GIT] git --version failed at {0} ({1}).' @(($Candidate), ($Reason)))
            continue
        }
        $GitDir = [IO.Path]::GetDirectoryName($Candidate)
        if (($env:PATH -split ';', 2)[0] -ine $GitDir) { $env:PATH = "$GitDir;$env:PATH" }
        Write-Host (Get-PortableText 'portable-environment.3' '[GIT] Verified {0} at {1}' @(($Version), ($Candidate)))
        return $true
    }
    if ($GitPath) { throw (Get-PortableText 'portable-environment.4' '[GIT] No working git.exe found at {0}. Use the full Git installation or PortableGit directory.' @(($GitPath))) }
    Write-Host (Get-PortableText 'portable-environment.5' '[GIT] No working git.exe found in {0}, PATH, or registered Git for Windows locations.' @(($PortableGit)))
    return $false
}

function Set-PortableEnvironment([string]$Root) {
    $env:DSH_PORTABLE_ROOT = $Root
    $env:DSH_HOME = Join-Path $Root 'data'
    $env:NPM_CONFIG_CACHE = Join-Path $Root 'cache\npm'
    $env:NPM_CONFIG_USERCONFIG = Join-Path $Root 'config\npmrc'
    $env:PNPM_CONFIG_STORE_DIR = Join-Path $Root 'cache\pnpm-store'
    $env:PNPM_HOME = Join-Path $Root 'runtime\pnpm-home'
    $env:XDG_CONFIG_HOME = Join-Path $Root 'config'
    $env:PATH = "$(Join-Path $Root 'node_modules\.bin');$(Join-Path $Root 'runtime\node');$env:PATH"
}
