[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$NodePath,
    [Parameter(Mandatory)][string]$SevenZipPath
)
$ErrorActionPreference = 'Stop'
$ToolSource = Join-Path (Split-Path -Parent $PSScriptRoot) 'root'
. (Join-Path $ToolSource 'portable-i18n.ps1')
. (Join-Path $ToolSource 'portable-presentation.ps1')
$RealNode = (Resolve-Path -LiteralPath $NodePath).ProviderPath
$SevenZip = (Resolve-Path -LiteralPath $SevenZipPath).ProviderPath
$Run = Join-Path $PSScriptRoot ('dist\package-tools-' + [guid]::NewGuid().ToString('N').Substring(0,8))
[void][IO.Directory]::CreateDirectory($Run)
$Fixture = Join-Path $Run 'DeepSeekHarness'
$Tools = Join-Path $Fixture 'portable-tools'
function Write-SmokeFile([string]$Base, [string]$Relative, [string]$Content) {
    $Path = Join-Path $Base $Relative
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}
function Invoke-SmokePack([string]$Variant, [string]$Output, [string]$PackageTools = $Tools, [string]$InstallRoot) {
    $Command = @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PackageTools 'package-portable.ps1'),
        '-Variant',$Variant,'-NonInteractive','-OutputPath',$Output)
    if ($Variant -ne 'Manifest') { $Command += @('-SevenZipPath',$SevenZip) }
    if ($InstallRoot) { $Command += @('-Root',$InstallRoot) }
    $OutputText = & (Join-Path $PSHOME 'powershell.exe') @Command 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "$Variant package failed (exit $LASTEXITCODE): $OutputText" }
    return $OutputText
}
try {
    Install-PortableToolFiles $ToolSource $Fixture
    Write-SmokeFile $Tools 'tools\local-cache-test.exe' 'do not redistribute'
    Write-SmokeFile $Tools 'assets\unlisted-test.png' 'do not redistribute'
    Write-SmokeFile $Fixture 'package.json' "{`"name`":`"smoke`",`"version`":`"1.0.0`"}`n"
    [void][IO.Directory]::CreateDirectory((Join-Path $Fixture 'runtime\node'))
    [IO.File]::Copy($RealNode, (Join-Path $Fixture 'runtime\node\node.exe'))
    Write-SmokeFile $Fixture 'runtime\node\npm.cmd' "@echo off`r`n"
    Write-SmokeFile $Fixture 'runtime\node\node_modules\npm\bin\npm-cli.js' "process.exit(0);`n"
    Write-SmokeFile $Fixture 'node_modules\.bin\dsh.cmd' "@echo off`r`n"
    Write-SmokeFile $Fixture 'node_modules\.bin\pnpm.cmd' "@echo off`r`n"
    Write-SmokeFile $Fixture 'node_modules\@deepseek-ai\dsh\package.json' "{`"name`":`"@deepseek-ai/dsh`",`"version`":`"1.2.3`"}`n"
    Write-SmokeFile $Fixture 'node_modules\@deepseek-ai\dsh\lib\bin.js' "process.exit(0);`n"
    Write-SmokeFile $Fixture 'data\profiles\web\package.json' '{"name":"dsh-profile-web","dependencies":{"demo-addon":"1.0.0"},"dsh":{"profile":{"bundles":["demo-addon"]}}}'
    Write-SmokeFile $Fixture 'data\profiles\lab\package.json' '{"name":"dsh-profile-lab","dependencies":{},"dsh":{"profile":{"bundles":[]}}}'
    Write-SmokeFile $Fixture 'data\profiles\web\node_modules\demo-addon\package.json' '{"name":"demo-addon","version":"1.0.0"}'
    Write-SmokeFile $Fixture 'data\profiles\web\node_modules\demo-addon\index.js' 'module.exports = true;'
    $Yaml = & $RealNode -p 'require.resolve(`yaml/package.json`, { paths: [process.env.DSH_INSTALL_DIR] })'
    if ($LASTEXITCODE) { throw 'Could not resolve the installed DSH YAML dependency for this test.' }
    Copy-Item -LiteralPath ([IO.Path]::GetDirectoryName($Yaml)) -Destination (Join-Path $Fixture 'node_modules\yaml') -Recurse
    Write-SmokeFile $Fixture 'data\.credentials.yaml' "keys:`n  TEST_GATEWAY_KEY: fixture-only-key`n"
    Write-SmokeFile $Fixture 'data\profiles\web\cordis.patch.yml' @'
- id: llm-pi-ai
  config:
    providers:
      test-gateway:
        baseURL: https://gateway.example.invalid/v1
        api: openai-responses
        apiKeyEnv: TEST_GATEWAY_KEY
        models:
          - id: test-model
- id: mcp-manager
  config:
    servers:
      demo:
        enabled: false
        transport: streamable-http
        url: https://mcp.example.invalid/mcp
        headers:
          Authorization: 'Bearer ${credential:TEST_GATEWAY_KEY}'
- id: mcp-manager
  disabled: true
- id: agent-default-model
  config:
    provider: test-gateway
    model: test-model
    reasoningEffort: high
- insert:
    - id: demo-stdio
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: demo-stdio
        transport: stdio
        command: fixture-command
        args: ['--stdio']
        env:
          FIXTURE_TOKEN: fixture-only-key
    - id: other-stdio
      name: unrelated-addon
      config: {}
- id: unrelated-plugin
  config: !!js 'doNotCopy()'
'@
    Write-SmokeFile $Fixture 'data\cordis.patch.yml' @'
- id: llm-deepseek
  config: { baseURL: 'https://deepseek.example.invalid/anthropic', apiKeyEnv: TEST_GATEWAY_KEY }
'@

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    foreach ($Variant in 'Clean','Plugins') {
        $Output = Join-Path $Run "DSH-1.2.3-$($Variant.ToLowerInvariant()).zip"
        $Log = Invoke-SmokePack $Variant $Output
        $Archive = [IO.Compression.ZipFile]::OpenRead($Output)
        try {
            $Names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($Entry in $Archive.Entries) { [void]$Names.Add($Entry.FullName.Replace('\','/')) }
            if ($Names.Contains('DSH Portable Setup.lnk')) { throw 'The runtime ZIP must create the shortcut after extraction.' }
            foreach ($Required in @('portable.cmd','desktop.ini','portable-tools/.dsh-portable-managed',
                'portable-tools/portable.cmd','portable-tools/package-portable.ps1','portable-tools/deploy-portable.ps1',
                'portable-tools/deploy-online.ps1','portable-tools/portable-shortcut.ps1','portable-tools/portable-presentation.ps1',
                'portable-tools/locales/zh-CN.json','portable-tools/assets/project.ico','portable-tools/assets/setup.ico')) {
                if (!$Names.Contains($Required)) { throw "$Variant archive is missing required deployment tool: $Required`n$Log" }
            }
            foreach ($Relative in Get-PortableToolFiles) {
                $Name = 'portable-tools/' + $Relative.Replace('\','/')
                if (!$Names.Contains($Name)) { throw "$Variant archive omitted listed deployment tool: $Name" }
            }
            if ($Names.Contains('portable-tools/tools/local-cache-test.exe') -or $Names.Contains('portable-tools/assets/unlisted-test.png')) { throw 'Unlisted tool files were included.' }
            foreach ($PrivatePath in 'data/.credentials.yaml','data/cordis.patch.yml','data/profiles/web/cordis.patch.yml') {
                if ($Names.Contains($PrivatePath)) { throw 'Private configuration was included in the main package.' }
            }
            if ($Variant -eq 'Clean' -and $Names.Contains('data/profiles/web/node_modules/demo-addon/index.js')) { throw 'Clean package unexpectedly contains installed profile code.' }
            if ($Variant -eq 'Plugins' -and !$Names.Contains('data/profiles/web/node_modules/demo-addon/index.js')) { throw 'Plugins package omitted installed profile code.' }
        } finally { $Archive.Dispose() }
        $Extract = Join-Path $Run "extracted-$Variant"
        [void][IO.Directory]::CreateDirectory($Extract)
        [IO.Compression.ZipFile]::ExtractToDirectory($Output, $Extract)
        & (Join-Path $Extract 'portable-tools\portable-shortcut.ps1')
        if (!(Test-Path -LiteralPath (Join-Path $Extract 'DSH Portable Setup.lnk') -PathType Leaf)) { throw "$Variant archive did not create its deployment shortcut." }
    }

    $PrivateZip = Join-Path $Run 'migration.credentials.zip'
    $CompatPowerShell = Join-Path $PSHOME 'powershell.exe'
    $PrivateLog = @('4','y','INCLUDE') | & $CompatPowerShell -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Tools 'package-portable.ps1') -OutputPath $PrivateZip 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or ![IO.File]::Exists($PrivateZip)) { throw "Could not export a standalone credential ZIP: $PrivateLog" }
    if ($PrivateLog -match 'fixture-only-key|gateway\.example\.invalid|mcp\.example\.invalid') { throw 'A private setting was printed during export.' }

    $ExtractedTools = Join-Path $Run 'extracted-Clean\portable-tools'
    $Deployed = Join-Path $Run 'deployed-from-bundle'
    $DeployLog = & $CompatPowerShell -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ExtractedTools 'deploy-portable.ps1') -NonInteractive -PackagePath (Join-Path $Run 'DSH-1.2.3-clean.zip') -CredentialPath $PrivateZip -Destination $Deployed 2>&1 | Out-String
    if ($LASTEXITCODE -or !(Test-Path -LiteralPath (Join-Path $Deployed 'portable-tools\package-portable.ps1') -PathType Leaf)) {
        throw "The bundled deployment tool failed to deploy its ZIP: $DeployLog"
    }
    $Settings = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $Deployed 'data\profiles\web\cordis.patch.yml')))
    $Gateway = $Settings[0].config.providers.'test-gateway'
    $Mcp = $Settings[1].config.servers.demo
    if ($Settings.Count -ne 5 -or $Settings[2].id -ne 'mcp-manager' -or $Settings[2].disabled -ne $true -or $Gateway.baseURL -ne 'https://gateway.example.invalid/v1' -or $Gateway.api -ne 'openai-responses' -or
        $Gateway.apiKeyEnv -ne 'TEST_GATEWAY_KEY' -or $Gateway.models[0].id -ne 'test-model' -or
        $Mcp.enabled -ne $false -or $Mcp.url -ne 'https://mcp.example.invalid/mcp' -or $Mcp.headers.Authorization -cne 'Bearer ${credential:TEST_GATEWAY_KEY}') {
        throw 'The restored Web patch did not preserve model and MCP settings.'
    }
    $DefaultModel = $Settings[3].config
    if ($Settings[3].id -ne 'agent-default-model' -or $DefaultModel.provider -ne 'test-gateway' -or
        $DefaultModel.model -ne 'test-model' -or $DefaultModel.reasoningEffort -ne 'high') { throw 'The default model was not restored.' }
    $Clients = @($Settings[4].insert)
    if ($Clients.Count -ne 1 -or $Clients[0].name -ne '@deepseek-ai/dsh-mcp-client' -or
        $Clients[0].config.command -ne 'fixture-command' -or $Clients[0].config.env.FIXTURE_TOKEN -ne 'fixture-only-key') {
        throw 'The approved manual MCP client shape was not restored or another plugin was copied.'
    }
    $GlobalSettings = [IO.File]::ReadAllText((Join-Path $Deployed 'data\cordis.patch.yml')) | ConvertFrom-Json
    if ($GlobalSettings.config.baseURL -ne 'https://deepseek.example.invalid/anthropic' -or
        (Get-FileHash (Join-Path $Fixture 'data\.credentials.yaml')).Hash -ne (Get-FileHash (Join-Path $Deployed 'data\.credentials.yaml')).Hash) {
        throw 'The restored user patch or credential store did not match the fixture.'
    }
    $Repack = Join-Path $Run 'repacked-1.2.3-clean.zip'
    $null = Invoke-SmokePack 'Clean' $Repack (Join-Path $Deployed 'portable-tools')
    $Archive = [IO.Compression.ZipFile]::OpenRead($Repack)
    try {
        if (!$Archive.GetEntry('portable-tools/deploy-portable.ps1') -or !$Archive.GetEntry('portable.cmd') -or $Archive.GetEntry('DSH Portable Setup.lnk')) {
            throw 'Repacking from the extracted ZIP did not preserve the deployment tools.'
        }
    } finally { $Archive.Dispose() }

    $ManifestDirectory = Join-Path $Run 'manifest-only'
    $ManifestPath = Join-Path $ManifestDirectory 'DSH-1.2.3-deploy.json'
    $ManifestLog = Invoke-SmokePack 'Manifest' $ManifestPath
    if (!(Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { throw "Manifest-only mode did not write JSON: $ManifestLog" }
    if (@(Get-ChildItem -LiteralPath $ManifestDirectory -Force).Count -ne 1) { throw 'Manifest-only mode unexpectedly wrote another file or directory.' }
    $Manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    if ($Manifest.dshVersion -ne '1.2.3' -or 'lab' -notin $Manifest.profiles.name) { throw 'Manifest-only output omitted the DSH version or the Profile with no packages.' }
    if ([IO.File]::ReadAllText($ManifestPath) -match 'fixture-only-key|gateway\.example\.invalid|mcp\.example\.invalid') { throw 'Private configuration was written into the public JSON manifest.' }

    $Release = Join-Path $Run 'separate official tools'
    Install-PortableToolFiles $ToolSource $Release
    Write-SmokeFile $Release 'node_modules\yaml\package.json' '{"name":"yaml","main":"index.js"}'
    Write-SmokeFile $Release 'node_modules\yaml\index.js' 'throw Error("YAML was loaded from the tools tree");'
    Write-SmokeFile $Fixture 'data\profiles\git\package.json' '{"dependencies":{"demo-git":"github:example/demo#main"}}'
    $Commit = 'a' * 40
    Write-SmokeFile $Fixture 'data\profiles\git\pnpm-lock.yaml' @"
lockfileVersion: '9.0'
importers:
  .:
    dependencies:
      demo-git:
        specifier: github:example/demo#main
        version: https://codeload.github.com/example/demo/tar.gz/$Commit
"@
    $ExplicitManifest = Join-Path $Run 'explicit-root.json'
    $ReleaseTools = Join-Path $Release 'portable-tools'
    $null = Invoke-SmokePack 'Manifest' $ExplicitManifest $ReleaseTools $Fixture
    $Manifest = Get-Content -LiteralPath $ExplicitManifest -Raw | ConvertFrom-Json
    $GitProfile = $Manifest.profiles | Where-Object name -eq 'git'
    if ($Manifest.dshVersion -ne '1.2.3' -or $GitProfile.dependencies.'demo-git' -ne "https://codeload.github.com/example/demo/tar.gz/$Commit") {
        throw 'Manifest with an explicit root did not use the installed DSH version and YAML parser.'
    }
    $InvalidOutput = Join-Path $Run 'invalid-root.json'
    try {
        $ErrorActionPreference = 'Continue'
        $InvalidLog = & $CompatPowerShell -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ReleaseTools 'package-portable.ps1') -Variant Manifest -NonInteractive -Root $Release -OutputPath $InvalidOutput 2>&1 | Out-String -Width 4096
        $InvalidStatus = $LASTEXITCODE
    } finally { $ErrorActionPreference = 'Stop' }
    if ($InvalidStatus -eq 0 -or (Test-Path -LiteralPath $InvalidOutput) -or !$InvalidLog.Contains($Release)) {
        throw "Manifest did not reject the tools-only path as an explicit installation root: $InvalidLog"
    }
    Write-Host 'Packaging smoke test passed, including a manifest exported from separate tools with an explicit installation root.'
} finally {
    if (Test-Path -LiteralPath $Run) { Remove-Item -LiteralPath $Run -Recurse -Force }
}
