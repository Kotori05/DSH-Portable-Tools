[CmdletBinding()]
param(
    [string]$Root,
    [ValidateSet('Launch', 'Update')][string]$Mode = 'Launch',
    [switch]$NonInteractive,
    [switch]$CheckOnly,
    [switch]$RebuildWithoutLock,
    [string]$FromBackup,
    [string]$GitPath,
    [string]$CompatibilityPlan,
    [ValidateSet('Configured', 'Direct')][string]$ProxyMode,
    [ValidateRange(5, 600)][int]$RequestTimeoutSeconds = 60,
    [Parameter(DontShow)][pscustomobject]$InheritedProxy
)
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')


$ErrorActionPreference = 'Stop'
if (!$Root) { $Root = Get-PortableInstallRoot $PSScriptRoot }
. (Join-Path $PSScriptRoot 'portable-environment.ps1')
$Root = [IO.Path]::GetFullPath($Root)
Set-PortableEnvironment $Root

$Profile = Join-Path $Root 'data\profiles\web'
$Node = Join-Path $Root 'runtime\node\node.exe'
$Pnpm = Join-Path $Root 'node_modules\.bin\pnpm.cmd'
$Helper = Join-Path $PSScriptRoot 'portable-locks.cjs'
$Recovery = Join-Path $PSScriptRoot 'portable-pnpm-repair.cjs'
$PreviousNetwork = @{}
$ReconciledLock = $false
$AutomaticLockRepair = $false
$SavedLock = $null

function Read-ProfileState {
    $Json = & $Node $Helper inspect $Profile
    if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'repair-pnpm-store.1' 'Could not inspect the Web Profile dependencies.') }
    return ConvertFrom-Json -InputObject ($Json -join "`n")
}

function Read-PnpmPath([string[]]$Arguments) {
    $PreviousEncoding = [Console]::OutputEncoding
    Push-Location -LiteralPath $Profile
    try {
        # pnpm's redirected stdout is UTF-8. PowerShell 5.1 otherwise uses the console code page.
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $Output = @(& $Pnpm @Arguments | Where-Object { ![string]::IsNullOrWhiteSpace($_) })
        if ($LASTEXITCODE -ne 0 -or $Output.Count -eq 0) { throw (Get-PortableText 'repair-pnpm-store.2' 'Could not read the effective pnpm Store path.') }
        return $Output[-1].Trim()
    } finally {
        [Console]::OutputEncoding = $PreviousEncoding
        Pop-Location
    }
}

function Normalize-Store([string]$Store) {
    if ([string]::IsNullOrWhiteSpace($Store)) { return }
    return [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Store)).TrimEnd([char[]]@('\', '/'))
}

try {
    if (!(Test-Path -LiteralPath (Join-Path $Profile 'package.json') -PathType Leaf)) {
        Write-Host (Get-PortableText 'repair-pnpm-store.3' '[PNPM] Web Profile will be initialized on first launch.')
        exit 0
    }
    $State = Read-ProfileState
    if (!$State.hasDependencies -and @($State.missing).Count -eq 0) {
        Write-Host (Get-PortableText 'repair-pnpm-store.4' '[PNPM] Web Profile has no local dependencies to repair.')
        exit 0
    }

    $Recorded = Normalize-Store $State.storeDir
    $Expected = Normalize-Store (Read-PnpmPath @('store', 'path'))
    $RecordedVirtual = Normalize-Store $State.virtualStoreDir
    $VirtualSetting = Read-PnpmPath @('config', 'get', 'virtual-store-dir')
    if ($VirtualSetting -eq 'undefined') {
        $ModulesSetting = Read-PnpmPath @('config', 'get', 'modules-dir')
        if ($ModulesSetting -eq 'undefined') { $ModulesSetting = 'node_modules' }
        $VirtualSetting = Join-Path $ModulesSetting '.pnpm'
    }
    $ExpectedVirtual = Normalize-Store $(if ([IO.Path]::IsPathRooted($VirtualSetting)) { $VirtualSetting } else { Join-Path $Profile $VirtualSetting })
    if ($State.lockUsable) {
        Write-Host (Get-PortableText 'repair-pnpm-store.5' '[PNPM] pnpm-lock.yaml matches the Web Profile manifest.')
    } elseif ($State.lockExists) {
        Write-Warning (Get-PortableText 'repair-pnpm-store.6' '[PNPM] {0}' @(($($State.lockProblem))))
    } else {
        Write-Host (Get-PortableText 'repair-pnpm-store.7' '[PNPM] Web Profile has no pnpm-lock.yaml.')
    }
    foreach ($Package in $State.missing) { Write-Warning (Get-PortableText 'repair-pnpm-store.8' '[PNPM] {0}' @(($Package))) }
    $Missing = @($State.missing).Count -gt 0
    if (!$State.lockUsable -and !$CheckOnly -and !$CompatibilityPlan) {
        $SearchArgs = @($Recovery, 'find-lock', $Root)
        if ($FromBackup) { $SearchArgs += $FromBackup }
        $Json = & $Node @SearchArgs
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'repair-pnpm-store.17' 'Could not check the pnpm recovery backup.') }
        $SavedLock = (ConvertFrom-Json -InputObject ($Json -join "`n")).file
        if ($SavedLock) {
            Write-Host (Get-PortableText 'repair-pnpm-store.18' '[PNPM] Matching backup lockfile: {0}' @(($SavedLock)))
        } else {
            Write-Host (Get-PortableText 'repair-pnpm-store.29' '[PNPM] pnpm-lock.yaml does not match package.json. Rebuilding the lockfile automatically...')
            & $Node $Recovery reconcile-lock $Root
            if ($LASTEXITCODE -ne 0) {
                throw (Get-PortableText 'repair-pnpm-store.30' 'Automatic lockfile repair failed. The previous Profile files were restored.')
            }
            $State = Read-ProfileState
            if (!$State.lockUsable) {
                throw (Get-PortableText 'repair-pnpm-store.30' 'Automatic lockfile repair failed. The previous Profile files were restored.')
            }
            $Missing = @($State.missing).Count -gt 0
            $ReconciledLock = $true
            Write-Host (Get-PortableText 'repair-pnpm-store.31' '[PNPM] pnpm-lock.yaml was rebuilt with the installed dependency versions.')
        }
    }
    $AutomaticLockRepair = $ReconciledLock -or [bool]$SavedLock -or [bool]$CompatibilityPlan
    if (!$CompatibilityPlan -and $Recorded -and $Recorded -eq $Expected -and $RecordedVirtual -eq $ExpectedVirtual -and
        !$Missing -and $State.lockUsable) {
        Write-Host (Get-PortableText 'repair-pnpm-store.9' '[PNPM] Store path is correct: {0}' @(($Expected)))
        exit 0
    }
    if ($Recorded -and $Recorded -ne $Expected) {
        Write-Warning (Get-PortableText 'repair-pnpm-store.10' '[PNPM] Store path changed after relocation.')
        Write-Host (Get-PortableText 'repair-pnpm-store.11' '  Recorded: {0}' @(($Recorded)))
        Write-Host (Get-PortableText 'repair-pnpm-store.12' '  Current : {0}' @(($Expected)))
    } elseif (!$Recorded) {
        Write-Host (Get-PortableText 'repair-pnpm-store.13' '[PNPM] Store metadata is missing or has no storeDir.')
    }
    if ($RecordedVirtual -and $RecordedVirtual -ne $ExpectedVirtual) {
        Write-Warning (Get-PortableText 'repair-pnpm-store.virtual-mismatch' '[PNPM] Virtual store changed. Recorded: {0}; expected: {1}' @($RecordedVirtual, $ExpectedVirtual))
    }
    if (!$Missing -and $Mode -eq 'Launch' -and $State.lockUsable) {
        Write-Host (Get-PortableText 'repair-pnpm-store.14' '[PNPM] Required packages and selected bundle files are present. Launch can proceed.')
        Write-Host (Get-PortableText 'repair-pnpm-store.15' '[PNPM] Use repair-pnpm-store.ps1 -Mode Update to prepare for plugin updates.')
        exit 0
    }

    if ($State.lockExists -and !$State.lockUsable -and !$ReconciledLock -and !$SavedLock -and !$CompatibilityPlan) {
        throw (Get-PortableText 'repair-pnpm-store.16' 'Restore a pnpm-lock.yaml that matches the Web Profile package.json before retrying.')
    }
    if ($CheckOnly) {
        Write-Host (Get-PortableText 'repair-pnpm-store.19' '[PNPM] Web Profile requires recovery.')
        exit 1
    }
    $Frozen = $State.lockUsable -or $SavedLock
    if (!$Frozen) {
        if ($Mode -ne 'Update' -or ($NonInteractive -and !$RebuildWithoutLock -and !$CompatibilityPlan)) {
            throw (Get-PortableText 'repair-pnpm-store.20' 'No matching pnpm lockfile was found. Restore the lockfile or explicitly run -Mode Update -RebuildWithoutLock to resolve versions again.')
        }
        if ($CompatibilityPlan) {
            Write-Host (Get-PortableText 'repair-pnpm-store.32' '[PNPM] Rebuilding pnpm-lock.yaml from the exact compatible versions selected for this update...')
        } else {
            Write-Warning (Get-PortableText 'repair-pnpm-store.21' '[PNPM] No matching lockfile was found. Creating one resolves the dependency ranges again.')
        }
    }
    . (Join-Path $PSScriptRoot 'portable-proxy.ps1')
    $ProxyMode = Select-PortableProxyMode $ProxyMode -NonInteractive:($NonInteractive -or $AutomaticLockRepair)
    $LockedPrompt = if ($CompatibilityPlan) { (Get-PortableText 'repair.selected-lock' 'Recover from the matching lockfile with the selected version changes? [y/N]') }
        else { (Get-PortableText 'repair.existing-lock' 'Recover Web Profile dependencies from the matching lockfile? [y/N]') }
    if ($Frozen -and !$NonInteractive -and !$AutomaticLockRepair -and (Read-Host $LockedPrompt) -notmatch '^(y|yes)$') {
        throw (Get-PortableText 'repair-pnpm-store.22' 'Locked dependency repair was declined.')
    }
    if (!$Frozen -and !$NonInteractive -and !$AutomaticLockRepair -and (Read-Host (Get-PortableText 'repair-pnpm-store.23' 'Build a new lockfile from dependency ranges? Versions may change [y/N]')) -notmatch '^(y|yes)$') {
        throw (Get-PortableText 'repair-pnpm-store.24' 'Lockless repair was declined.')
    }
    $PortableProxy = $InheritedProxy
    if (!$PortableProxy) {
        $PortableProxy = Get-PortableProxySettings $ProxyMode
        Set-PortableProxyEnvironment $PortableProxy $PreviousNetwork
    }
    $LockMode = if ($Frozen) { 'frozen' } else { 'unlocked' }
    $InstallArgs = @($Recovery, 'repair', $Root, $Expected, $LockMode,
        $(if ($SavedLock) { $SavedLock } else { '-' }),
        $(if ($CompatibilityPlan) { (Resolve-Path -LiteralPath $CompatibilityPlan).Path } else { '-' }),
        $ExpectedVirtual)
    if (!(Add-PortableGitToPath $Root $GitPath) -and $Mode -eq 'Update') {
        $GitJson = & $Node $Recovery git-dependencies $Root
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'repair-pnpm-store.25' 'Could not determine which Profile dependencies require Git.') }
        $GitDependencies = (ConvertFrom-Json -InputObject ($GitJson -join "`n")).names
        if (@($GitDependencies).Count -gt 0) {
            Write-Host (Get-PortableText 'repair-pnpm-store.26' '[GIT] Profile dependencies require Git: {0}' @(($($GitDependencies -join ', '))))
            . (Join-Path $PSScriptRoot 'portable-git-install.ps1')
            try { Install-PortableGit $Root $PortableProxy $RequestTimeoutSeconds }
            catch { throw (Get-PortableText 'repair-pnpm-store.27' 'Automatic PortableGit setup failed. {0} Retry or provide an existing Git with -GitPath. Profile packages are still in place.' @(($($_.Exception.Message)))) }
        }
    }
    $PreviousEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        & $Node @InstallArgs
        $RepairExit = $LASTEXITCODE
    } finally { [Console]::OutputEncoding = $PreviousEncoding }
    exit $RepairExit
} catch {
    Write-Warning (Get-PortableText 'repair-pnpm-store.28' '[PNPM] {0}' @(($($_.Exception.Message))))
    exit 1
} finally {
    if ($PreviousNetwork.Count) { Restore-PortableNetworkEnvironment $PreviousNetwork }
}
