# The dialogs open at the same portable root used to list local deployment files.
function Select-PortableDeploymentPath([string]$Kind, [string]$Root, [string]$Title) {
    Add-Type -AssemblyName System.Windows.Forms
    if ($Kind -eq 'Folder') {
        $Dialog = [Windows.Forms.FolderBrowserDialog]::new()
        $Dialog.Description = $Title
        $Dialog.SelectedPath = $Root
    } else {
        $Dialog = [Windows.Forms.OpenFileDialog]::new()
        $Dialog.Title = $Title
        $Dialog.InitialDirectory = $Root
        $Dialog.RestoreDirectory = $true
        $Dialog.CheckFileExists = $true
        $Dialog.Filter = if ($Kind -eq 'Manifest') { 'JSON (*.json)|*.json' } else { 'ZIP (*.zip)|*.zip' }
    }
    try {
        if ($Dialog.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) {
            if ($Kind -eq 'Folder') { return $Dialog.SelectedPath }
            return $Dialog.FileName
        }
    } finally { $Dialog.Dispose() }
}

function Read-PortableDeploymentFile([string]$Kind, [string]$Root) {
    $Title = switch ($Kind) {
        'Manifest' { Get-PortableText 'deploy.file-manifest' 'Deployment JSON manifest' }
        'Credentials' { Get-PortableText 'deploy.file-credentials' 'Credential ZIP' }
        'Package' { Get-PortableText 'deploy.file-package' 'Clean or Plugins ZIP' }
    }
    $Extension = if ($Kind -eq 'Manifest') { '.json' } else { '.zip' }
    if ($Kind -eq 'Manifest') { . (Join-Path $PSScriptRoot 'portable-manifest.ps1') }
    $Candidates = @(foreach ($File in Get-ChildItem -LiteralPath $Root -File -Filter ('*' + $Extension) | Sort-Object Name) {
        if ($File.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if ($Kind -eq 'Credentials' -and $File.Name -notlike '*.credentials.zip') { continue }
        if ($Kind -eq 'Package' -and $File.Name -like '*.credentials.zip') { continue }
        if ($Kind -eq 'Manifest') {
            try { $null = Read-PortableDeploymentManifest $File.FullName }
            catch { continue }
        }
        $File
    })
    Write-Host ''
    Write-Host $Title
    for ($Index = 0; $Index -lt $Candidates.Count; $Index++) {
        Write-Host ('  {0}. {1}' -f ($Index + 1), $Candidates[$Index].Name)
    }
    $Prompt = if ($Kind -eq 'Credentials') {
        Get-PortableText 'deploy.file-optional' 'Enter a number or path, B to browse, Enter to skip'
    } else {
        Get-PortableText 'deploy.file-required' 'Enter a number or path, B to browse, Enter to return'
    }
    while ($true) {
        $Answer = ([string](Read-Host $Prompt)).Trim().Trim('"')
        if (!$Answer) { return }
        if ($Answer -ieq 'b') {
            try { $Answer = Select-PortableDeploymentPath $Kind $Root $Title }
            catch { Write-Warning (Get-PortableText 'deploy.browse-failed' 'Could not open the Windows picker. You can type a path: {0}' @($_.Exception.Message)); continue }
            if (!$Answer) { continue }
        } else {
            $Number = 0
            if ([int]::TryParse($Answer, [ref]$Number)) {
                if ($Number -ge 1 -and $Number -le $Candidates.Count) { return $Candidates[$Number - 1].FullName }
                Write-Warning (Get-PortableText 'deploy.file-number' 'Choose one of the listed file numbers.')
                continue
            }
        }
        if (![IO.Path]::IsPathRooted($Answer)) { $Answer = Join-Path $Root $Answer }
        if ([IO.Path]::GetExtension($Answer) -ieq $Extension -and (Test-Path -LiteralPath $Answer -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $Answer).ProviderPath
        }
        Write-Warning (Get-PortableText 'deploy.file-missing' 'Choose an existing {0} file: {1}' @($Extension, $Answer))
    }
}

function Read-PortableDeploymentTarget([string]$Root) {
    $Title = Get-PortableText 'deploy.target-title' 'Deployment destination'
    $Default = $null
    try { $Default = (Get-PortableDeploymentTarget $Root).Path } catch { }
    $Prompt = if ($Default) {
        Get-PortableText 'deploy.target-default' 'Enter a path or B to browse, Enter to use [{0}]' @($Default)
    } else {
        Get-PortableText 'deploy.target-input' 'Enter a path or B to browse, Enter to return'
    }
    Write-Host ''
    Write-Host $Title
    while ($true) {
        $Answer = ([string](Read-Host $Prompt)).Trim().Trim('"')
        if (!$Answer) { return $Default }
        if ($Answer -ieq 'b') {
            try { $Answer = Select-PortableDeploymentPath 'Folder' $Root $Title }
            catch { Write-Warning (Get-PortableText 'deploy.browse-failed' 'Could not open the Windows picker. You can type a path: {0}' @($_.Exception.Message)); continue }
            if (!$Answer) { continue }
        }
        try {
            $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Answer)
            return (Get-PortableDeploymentTarget $Path).Path
        } catch { Write-Warning $_.Exception.Message }
    }
}
