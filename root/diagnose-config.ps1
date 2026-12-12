[CmdletBinding()]
param(
    [ValidateSet('Check', 'Backup', 'List', 'Restore')][string]$Action,
    [ValidateSet('user', 'user-dot', 'web')][string]$Scope,
    [string]$BackupPath,
    [switch]$NonInteractive
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'portable-i18n.ps1')
. (Join-Path $PSScriptRoot 'portable-integrity.ps1')
$Root = Get-PortableInstallRoot $PSScriptRoot
try {
    if ($Scope) { $Scope = $Scope.ToLowerInvariant() }
    if (!$Action) {
        if ($NonInteractive) { $Action = 'Check' }
        else {
            Write-Host (Get-PortableText 'integrity.menu.check' '  1. Check configuration')
            Write-Host (Get-PortableText 'integrity.menu.backup' '  2. Back up both patch layers')
            Write-Host (Get-PortableText 'integrity.menu.restore' '  3. Restore a patch from a verified backup')
            Write-Host (Get-PortableText 'integrity.menu.exit' '  0. Return')
            $Action = switch (Read-Host (Get-PortableText 'integrity.menu.choice' 'Choose an option [1]')) {
                { $_ -in '', '1' } { 'Check' }
                '2' { 'Backup' }
                '3' { 'Restore' }
                default { return }
            }
            if (!$Action) { return }
        }
    }
    if ($Action -in 'Check', 'Backup', 'List') {
        $Arguments = if ($Action -eq 'List' -and $Scope) { @($Scope) } else { @() }
        $Result = Invoke-PortableIntegrity $Root $Action.ToLowerInvariant() $Arguments
        Show-PortableIntegrity $Result
        if ($Action -eq 'Check') {
            & (Join-Path $Root 'runtime\node\node.exe') (Join-Path $PSScriptRoot 'portable-extensions.cjs') doctor $Root
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        }
        if ($Action -eq 'List' -and $Result.ok -and !$Result.files.Count) {
            Write-Host (Get-PortableText 'integrity.no-backups' 'No verified patch backups were found.')
        }
    } else {
        if (!$Scope -or !$BackupPath) {
            if ($NonInteractive) {
                throw (Get-PortableText 'integrity.restore-args' 'Restore requires -Scope and -BackupPath.')
            }
            $Candidates = Invoke-PortableIntegrity $Root 'list' @($Scope | Where-Object { $_ })
            if (!$Candidates.ok) { Show-PortableIntegrity $Candidates; exit 1 }
            $Files = @($Candidates.files)
            if (!$Files.Count) {
                Write-Warning (Get-PortableText 'integrity.no-backups' 'No verified patch backups were found.')
                exit 1
            }
            for ($Index = 0; $Index -lt $Files.Count; $Index++) {
                Write-Host ('  {0}. [{1}] {2}' -f ($Index + 1), $Files[$Index].scope, $Files[$Index].path)
            }
            $Answer = Read-Host (Get-PortableText 'integrity.restore-pick' 'Backup number (Enter to cancel)')
            if (!$Answer) { return }
            $Number = 0
            if (![int]::TryParse($Answer, [ref]$Number) -or $Number -lt 1 -or $Number -gt $Files.Count) {
                throw (Get-PortableText 'integrity.restore-invalid' 'Choose a listed backup number.')
            }
            $Scope = $Files[$Number - 1].scope
            $BackupPath = $Files[$Number - 1].path
        }
        $BackupPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BackupPath)
        if (!$NonInteractive -and (Read-Host (Get-PortableText 'integrity.restore-confirm' 'Restore the {0} patch from {1}? [y/N]' @($Scope, $BackupPath))) -notin 'y','yes') { return }
        $Result = Invoke-PortableIntegrity $Root 'restore' @($Scope, $BackupPath)
        Show-PortableIntegrity $Result
    }
    if (!$Result.ok) { exit 1 }
    exit 0
} catch {
    Write-Warning $_.Exception.Message
    exit 1
}
