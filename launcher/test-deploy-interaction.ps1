param(
    [string]$NodePath = $env:DSH_NODE_EXECUTABLE,
    [string]$DshInstallDir = $env:DSH_INSTALL_DIR
)
$ErrorActionPreference = 'Stop'
$Source = Join-Path (Split-Path -Parent $PSScriptRoot) 'root'
$Run = Join-Path $PSScriptRoot ('dist\deployment-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($Run)
$OriginalLanguage = $env:DSH_PORTABLE_LANG
$OriginalSplash = $env:DSH_PORTABLE_NO_SPLASH
$OriginalTestNode = $env:PORTABLE_TEST_NODE
$OriginalTestYaml = $env:PORTABLE_TEST_YAML
$env:DSH_PORTABLE_LANG = 'en'
$env:DSH_PORTABLE_NO_SPLASH = '1'
. (Join-Path $Source 'portable-i18n.ps1')
. (Join-Path $Source 'portable-deployment.ps1')
. (Join-Path $Source 'portable-deploy-prompt.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function New-TestZip([string]$Path, [string[]]$Members) {
    $Archive = [IO.Compression.ZipFile]::Open($Path, 'Create')
    try {
        foreach ($Member in $Members) {
            $Stream = $Archive.CreateEntry($Member).Open()
            try { $Stream.WriteByte(65) } finally { $Stream.Dispose() }
        }
    } finally { $Archive.Dispose() }
}

function Assert-Test([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

try {
    $ZipRoot = Join-Path $Run 'ZIP setup & fixture'
    Install-PortableToolFiles $Source $ZipRoot
    $Zip = Join-Path $ZipRoot 'DSH-clean.zip'
    $Credentials = Join-Path $ZipRoot 'DSH-clean.credentials.zip'
    $Manifest = Join-Path $ZipRoot 'example.json'
    [IO.File]::WriteAllText($Manifest, '{"schemaVersion":1,"dshVersion":"0.2.2-rc.5","nodeVersion":"24.22.1","profiles":[]}')
    New-TestZip $Credentials '.env'
    New-TestZip $Zip @('package.json','runtime/node/node.exe','node_modules/.bin/dsh.cmd','node_modules/@deepseek-ai/dsh/package.json',
        'portable.cmd','portable-tools/portable-menu.ps1','portable-tools/portable.cmd','DSH Portable Setup.lnk',
        'data/profiles/web/pnpm-lock.yaml','data/profiles/web/node_modules/.modules.yaml',
        'data/profiles/web/node_modules/.pnpm/lock.yaml','data/profiles/web/node_modules/.pnpm-workspace-state-v1.json')
    $cmd = Join-Path $ZipRoot 'portable-tools\portable.cmd'
    $before = (Get-FileHash -LiteralPath $cmd).Hash
    $output = @('1','1','1','','','') | & $cmd 2>&1 | Out-String
    Assert-Test ($LASTEXITCODE -eq 0 -and $output -match 'Deployed:' -and $output -match '1\. DSH-clean\.credentials\.zip') $output
    Assert-Test ((Get-FileHash -LiteralPath $cmd).Hash -eq $before) 'Deployment replaced the tool CMD alongside the running menu.'
    Assert-Test ((Test-Path -LiteralPath (Join-Path $ZipRoot '.env')) -and (Test-Path -LiteralPath $Manifest)) 'Credentials were not restored or the source manifest was removed.'
    Assert-Test (Test-Path -LiteralPath (Join-Path $ZipRoot 'data/profiles/web/pnpm-lock.yaml')) 'ZIP deployment omitted the portable Profile lockfile.'
    Assert-Test (!(Test-Path -LiteralPath (Join-Path $ZipRoot 'data/profiles/web/node_modules'))) 'ZIP deployment copied machine-specific pnpm state.'
    try { $null = Get-PortableDeploymentTarget $ZipRoot; $OccupiedRejected = $false }
    catch { $OccupiedRejected = $_.Exception.Message -match 'already contains an installation' }
    Assert-Test $OccupiedRejected 'An existing installation should be rejected.'

    $OnlineRoot = Join-Path $Run 'manifest setup'
    Install-PortableToolFiles $Source $OnlineRoot
    [IO.File]::Copy($Manifest, (Join-Path $OnlineRoot 'example.json'))
    $OnlineCredentials = Join-Path $OnlineRoot 'DSH-clean.credentials.zip'
    [IO.File]::Copy($Credentials, $OnlineCredentials)
    $SettingsEntry = 'data/profiles/web/cordis.patch.yml'
    if ($NodePath -and $DshInstallDir) {
        $env:PORTABLE_TEST_NODE = (Resolve-Path -LiteralPath $NodePath).ProviderPath
        $Yaml = & $env:PORTABLE_TEST_NODE -p 'require.resolve(`yaml/package.json`, { paths: [process.argv[1]] })' $DshInstallDir
        if ($LASTEXITCODE) { throw 'Could not locate the YAML parser for the manifest restore test.' }
        $env:PORTABLE_TEST_YAML = [IO.Path]::GetDirectoryName($Yaml)
        $Settings = '[{"id":"llm-pi-ai","config":{"providers":{"custom":{"baseURL":"https://api.example.invalid/v1","apiKeyEnv":"DEMO_KEY","api":"openai-responses","models":[{"id":"demo"}]}}}},{"id":"mcp-manager","config":{"servers":{"custom":{"enabled":false,"transport":"streamable-http","url":"https://mcp.example.invalid/mcp"}}}},{"id":"agent-default-model","config":{"provider":"custom","model":"demo"}},{"insert":[{"name":"@deepseek-ai/dsh-mcp-client","id":"saved-stdio","config":{"transport":"stdio","serverName":"saved-stdio","command":"fixture-command","env":{"DEMO_TOKEN":"fixture-credential"}}}]}]'
        $Archive = [IO.Compression.ZipFile]::Open($OnlineCredentials, 'Update')
        try {
            $Writer = [IO.StreamWriter]::new($Archive.CreateEntry($SettingsEntry).Open())
            try { $Writer.Write($Settings) } finally { $Writer.Dispose() }
        } finally { $Archive.Dispose() }
    }
    $Online = Join-Path $OnlineRoot 'portable-tools\deploy-online.ps1'
    # Replace only network installation steps in this fixture. The real menu,
    # manifest validation, target checks, credential extraction, and commit still run.
    $Tokens = $null; $Errors = $null
    $Ast = [Management.Automation.Language.Parser]::ParseFile($Online, [ref]$Tokens, [ref]$Errors)
    if ($Errors) { throw ($Errors -join "`n") }
    $Text = $Ast.Extent.Text
    $Stubs = @{
        'Install-OnlineNode' = 'function Install-OnlineNode($Root,$Scratch,$Version) { if ($PortableProxy.Mode -ne "Direct") { throw "Node download did not receive the selected proxy mode." }; $dir = Join-Path $Root "runtime\node"; [void][IO.Directory]::CreateDirectory($dir); if ($env:PORTABLE_TEST_NODE) { [IO.File]::Copy($env:PORTABLE_TEST_NODE, (Join-Path $dir "node.exe")) } else { [IO.File]::WriteAllText((Join-Path $dir "node.exe"), $Version) }; return $dir }'
        'Initialize-OnlinePackageEnvironment' = 'function Initialize-OnlinePackageEnvironment {}'
        'Install-OnlineCore' = 'function Install-OnlineCore($Root,$Scratch,$NodeDir,$Version) { if ($env:NO_PROXY -ne "*" -or $env:HTTPS_PROXY) { throw "npm did not receive direct-network settings." }; [IO.File]::WriteAllText((Join-Path $Root "package.json"), (ConvertTo-Json -Compress -InputObject @{version=$Version})); if ($env:PORTABLE_TEST_YAML) { [void][IO.Directory]::CreateDirectory((Join-Path $Root "node_modules")); Copy-Item -LiteralPath $env:PORTABLE_TEST_YAML -Destination (Join-Path $Root "node_modules\yaml") -Recurse } }'
    }
    foreach ($Name in $Stubs.Keys) {
        $Definition = $Ast.Find({param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name}, $false)
        if (!$Definition) { throw "Missing online installation step: $Name" }
        $Text = $Text.Replace($Definition.Extent.Text, $Stubs[$Name])
    }
    [IO.File]::WriteAllText($Online, $Text)
    $output = @('3','n','1','1','','') | & (Join-Path $OnlineRoot 'portable-tools\portable.cmd') 2>&1 | Out-String
    Assert-Test ($LASTEXITCODE -eq 0 -and $output -match '1\. example\.json' -and $output -match 'Deployed DSH') $output
    Assert-Test (([IO.File]::ReadAllText((Join-Path $OnlineRoot 'package.json')) | ConvertFrom-Json).version -eq '0.2.2-rc.5') 'Default manifest deployment did not use the extracted directory.'
    Assert-Test (Test-Path -LiteralPath (Join-Path $OnlineRoot '.env')) 'Manifest deployment did not restore the selected credential ZIP.'
    if ($NodePath -and $DshInstallDir) {
        Assert-Test ([IO.File]::ReadAllText((Join-Path $OnlineRoot $SettingsEntry)) -ceq $Settings) 'Manifest deployment did not restore the model and MCP patch.'
        $LegacyRow = '{"insert":[{"name":"@deepseek-ai/dsh-mcp-client","id":"mcp-openalex","config":{"transport":"stdio","serverName":"openalex","command":"node","args":["-e","pathToFileURL(node_modules/openalex-mcp-server)"]}}]}'
        $LegacyArchive = Join-Path $Run 'legacy-openalex.credentials.zip'
        $ZipFile = [IO.Compression.ZipFile]::Open($LegacyArchive, 'Create')
        try {
            $Writer = [IO.StreamWriter]::new($ZipFile.CreateEntry($SettingsEntry).Open())
            try { $Writer.Write($Settings.Substring(0, $Settings.Length - 1) + ',' + $LegacyRow + ']') } finally { $Writer.Dispose() }
        } finally { $ZipFile.Dispose() }
        $LegacyTarget = Join-Path $Run 'legacy-openalex-target'
        $LegacyLog = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Online -ManifestPath $Manifest -CredentialPath $LegacyArchive -Destination $LegacyTarget -ProxyMode Direct -NonInteractive 2>&1 | Out-String
        Assert-Test ($LASTEXITCODE -eq 0 -and $LegacyLog -match 'OpenAlex MCP configuration as disabled') $LegacyLog
        $Restored = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $LegacyTarget $SettingsEntry)))
        Assert-Test ($Restored[-1].insert[0].disabled -and !$Restored[-2].insert[0].disabled) 'Only the dangling legacy OpenAlex row should be disabled.'

        $Modules = Join-Path $LegacyTarget 'data/profiles/web/node_modules'
        [void][IO.Directory]::CreateDirectory($Modules)
        $Script = @'
const path = require(`node:path`);
const fs = require(`node:fs`);
const assert = require(`node:assert/strict`);
const [stage, destination] = process.argv.slice(1);
const helper = require(path.join(stage, `portable-tools/portable-locks.cjs`));
const yaml = require(path.join(stage, `node_modules/yaml`));
const profile = path.join(stage, `data/profiles/web`);
const file = path.join(profile, `node_modules/.modules.yaml`);
for (const relative of [false, true]) {
  fs.writeFileSync(file, yaml.stringify({
    storeDir: path.join(stage, `cache/pnpm-store/v11`),
    virtualStoreDir: relative ? `.pnpm` : path.join(profile, `node_modules/.pnpm`),
  }));
  helper.relocateProfileMetadata(stage, profile, destination);
  const metadata = yaml.parse(fs.readFileSync(file, `utf8`));
  assert.equal(metadata.storeDir, path.join(destination, `cache/pnpm-store/v11`));
  assert.equal(metadata.virtualStoreDir, relative ? `.pnpm` : path.join(destination, `data/profiles/web/node_modules/.pnpm`));
}
fs.writeFileSync(file, yaml.stringify({ virtualStoreDir: path.join(destination, `.pnpm`) }));
assert.throws(() => helper.relocateProfileMetadata(stage, profile, destination), /outside deployment staging/);
'@
        & $env:PORTABLE_TEST_NODE -e $Script $LegacyTarget (Join-Path $Run 'published relocation')
        Assert-Test ($LASTEXITCODE -eq 0) 'pnpm metadata relocation regression failed.'

        $BadArchive = Join-Path $Run 'invalid.credentials.zip'
        $ZipFile = [IO.Compression.ZipFile]::Open($BadArchive, 'Create')
        try {
            $Writer = [IO.StreamWriter]::new($ZipFile.CreateEntry($SettingsEntry).Open())
            try { $Writer.Write('[{"insert":[{"name":"unrelated-plugin","config":{}}]}]') } finally { $Writer.Dispose() }
        } finally { $ZipFile.Dispose() }
        $BadTarget = Join-Path $Run 'invalid-settings-target'
        $BadLog = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Online -ManifestPath $Manifest -CredentialPath $BadArchive -Destination $BadTarget -ProxyMode Direct -NonInteractive 2>&1 | Out-String
        Assert-Test ($LASTEXITCODE -ne 0 -and !(Test-Path -LiteralPath $BadTarget) -and $BadLog -match 'Could not process.*settings') 'Manifest deployment accepted an unsupported loader directive.'
    }

    $Empty = Join-Path $Run 'empty destination'
    $Stage = Join-Path $Run 'rollback fixture'
    [void][IO.Directory]::CreateDirectory($Empty)
    [void][IO.Directory]::CreateDirectory($Stage)
    $First = Join-Path $Stage 'a-first.txt'
    $Locked = Join-Path $Stage 'z-locked.txt'
    [IO.File]::WriteAllText($First, 'first')
    $Stream = [IO.File]::Open($Locked, 'CreateNew', 'ReadWrite', 'None')
    try {
        try { Publish-PortableDeployment $Stage (Get-PortableDeploymentTarget $Empty); $Failed = $false }
        catch { $Failed = $true }
        Assert-Test ($Failed -and [IO.File]::Exists($First) -and @(Get-ChildItem -LiteralPath $Empty -Force).Count -eq 0) 'A failed commit left files in the destination.'
    } finally { $Stream.Dispose() }
    Publish-PortableDeployment $Stage (Get-PortableDeploymentTarget $Empty)
    Assert-Test ([IO.File]::Exists((Join-Path $Empty 'a-first.txt'))) 'An existing empty directory should accept deployment.'

    # Exercise B routing and cancellation without opening a modal window in CI.
    $BrowseFile = Join-Path $OnlineRoot 'example.json'
    $BrowseRoot = $OnlineRoot
    $BrowseTarget = Join-Path $Run 'new target'
    $script:Calls = @()
    function Read-Host { 'b' }
    function Select-PortableDeploymentPath($Kind, $Root, $Title) {
        Assert-Test ($Root -eq $BrowseRoot) 'The picker was not started in the extracted directory.'
        $script:Calls += $Kind
        switch ($Kind) {
            'Manifest' { if ($script:Calls.Count -gt 1) { return $BrowseFile } }
            'Credentials' { return (Join-Path $Root 'DSH-clean.credentials.zip') }
            'Folder' { return $BrowseTarget }
        }
    }
    Assert-Test ((Read-PortableDeploymentFile 'Manifest' $BrowseRoot) -eq $BrowseFile) 'B did not select the JSON file after cancellation.'
    Assert-Test ((Read-PortableDeploymentFile 'Credentials' $BrowseRoot) -like '*.credentials.zip') 'B did not select the credential ZIP.'
    Assert-Test ((Read-PortableDeploymentTarget $BrowseRoot) -eq $BrowseTarget) 'B did not select the destination.'
    Assert-Test (($script:Calls -join ',') -eq 'Manifest,Manifest,Credentials,Folder') 'Unexpected picker routing.'

    Write-Host 'Deployment interaction, in-place ZIP and manifest staging, existing-install protection, and rollback passed.'
} finally {
    $env:DSH_PORTABLE_LANG = $OriginalLanguage
    $env:DSH_PORTABLE_NO_SPLASH = $OriginalSplash
    $env:PORTABLE_TEST_NODE = $OriginalTestNode
    $env:PORTABLE_TEST_YAML = $OriginalTestYaml
    if ((Resolve-Path -LiteralPath $Run).ProviderPath -ceq $Run) { Remove-Item -LiteralPath $Run -Force -Recurse }
}
