function Invoke-PortableIntegrity([string]$Root, [string]$Operation, [string[]]$Arguments = @()) {
    $Node = Join-Path $Root 'runtime\node\node.exe'
    $Helper = Join-Path $PSScriptRoot 'portable-profile-integrity.cjs'
    if (!(Test-Path -LiteralPath $Node -PathType Leaf)) {
        throw (Get-PortableText 'integrity.node' 'Portable Node.js is required for configuration diagnostics.')
    }
    $Raw = & $Node $Helper $Operation $Root @Arguments
    $Exit = $LASTEXITCODE
    if (!$Raw) { throw (Get-PortableText 'integrity.tool' 'The configuration checker returned no result.') }
    $Result = ($Raw -join "`n") | ConvertFrom-Json -ErrorAction Stop
    if ($Exit -ne 0 -and $Result.ok) { throw (Get-PortableText 'integrity.tool' 'The configuration checker returned no result.') }
    return $Result
}

function Show-PortableIntegrity($Result) {
    $Issues = @{
        INVALID_UTF8 = 'The file is not valid UTF-8.'
        SUSPECT_MOJIBAKE = 'Common signs of misdecoded text were found.'
        YAML_SYNTAX = 'Invalid YAML syntax. Check indentation and line breaks.'
        PATCH_SHAPE = 'A patch must be a top-level sequence of mappings.'
        JSON_BOM = 'DSH requires the Profile JSON manifest without a BOM.'
        JSON_SYNTAX = 'Invalid JSON syntax.'
        JSON_SHAPE = 'Invalid Profile manifest structure.'
        WORKSPACE_SHAPE = 'Invalid pnpm workspace configuration structure.'
        READ_FAILED = 'Could not read the configuration.'
        WRITE_FAILED = 'Could not write the configuration or backup.'
        VERIFY_FAILED = 'The restored patch did not pass verification.'
        FILE_CHANGED = 'The file changed during validation. Run the check again.'
        PARSER_UNAVAILABLE = 'This DSH installation could not load the required parser or restoration module.'
        UNSAFE_PATH = 'The path is not a supported regular file or directory.'
        BACKUP_MISSING = 'The backup file does not exist.'
        BACKUP_SCOPE = 'The backup belongs to a different patch layer.'
        INVALID_ARGUMENTS = 'Invalid configuration diagnostic arguments.'
        INVALID_ROOT = 'Invalid Portable root directory.'
    }
    foreach ($File in @($Result.files)) {
        if (!$File) { continue }
        if ($File.state -eq 'missing' -and $File.scope -in 'user','user-dot') { continue }
        $Scope = switch ($File.scope) {
            'user' { Get-PortableText 'integrity.user' 'User patch' }
            'user-dot' { Get-PortableText 'integrity.user-dot' 'User patch (dotfile)' }
            'web' { Get-PortableText 'integrity.web' 'Web Profile patch' }
            'profile-manifest' { Get-PortableText 'integrity.profile-manifest' 'Web Profile manifest' }
            'profile-workspace' { Get-PortableText 'integrity.profile-workspace' 'Web Profile workspace' }
            'system' { Get-PortableText 'integrity.system' 'Configuration diagnostics' }
            default { $File.scope }
        }
        $State = switch ($File.state) {
            'ok' { Get-PortableText 'integrity.ok' 'Valid' }
            'missing' { Get-PortableText 'integrity.missing' 'Absent' }
            'suspect' { Get-PortableText 'integrity.suspect' 'Possible encoding damage' }
            'invalid' { Get-PortableText 'integrity.invalid' 'Invalid' }
            default { $File.state }
        }
        $Line = '[CONFIG] {0} | {1} | {2}' -f $Scope, $State, $File.path
        if ($File.issue) {
            $English = if ($Issues.ContainsKey($File.issue)) { $Issues[$File.issue] } else { $File.issue }
            $Detail = Get-PortableText ('integrity.issue.' + $File.issue) $English
            $Line += ' | {0} ({1})' -f $Detail, $File.issue
        }
        if ($File.line -and $File.column) { $Line += ' | {0}:{1}' -f $File.line, $File.column }
        if ($File.state -in 'invalid', 'suspect') { Write-Warning $Line } else { Write-Host $Line }
    }
    if ($Result.savedCurrent) {
        Write-Host (Get-PortableText 'integrity.saved' 'Previous bytes saved at {0}.' @($Result.savedCurrent))
    }
}

function Assert-PortableIntegrity([string]$Root, [switch]$PassThru) {
    $Result = Invoke-PortableIntegrity $Root 'check'
    Show-PortableIntegrity $Result
    if (!$Result.ok) {
        throw (Get-PortableText 'integrity.blocked' 'Configuration validation failed. Run diagnose-config.cmd to inspect the files or restore a verified patch.')
    }
    if ($PassThru) { return $Result }
}

function Backup-PortableIntegrity([string]$Root) {
    $Result = Invoke-PortableIntegrity $Root 'backup'
    Show-PortableIntegrity $Result
    if (!$Result.ok) { throw (Get-PortableText 'integrity.backup-failed' 'Could not save the patch backups.') }
}
