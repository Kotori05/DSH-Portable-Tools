[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
$NodeExe = $env:DSH_NODE_EXECUTABLE
if (!$NodeExe) {
    $NodeCommand = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($NodeCommand) { $NodeExe = $NodeCommand.Source }
}
$SemverPath = $env:DSH_PORTABLE_TEST_SEMVER
if (!$SemverPath -and $env:DSH_HOME) {
    $SemverPath = Join-Path (Split-Path -Parent $env:DSH_HOME) 'node_modules\semver'
}
if (!$NodeExe -or !(Test-Path -LiteralPath $NodeExe) -or !$SemverPath -or
    !(Test-Path -LiteralPath (Join-Path $SemverPath 'package.json'))) {
    Write-Host 'SKIP: set DSH_NODE_EXECUTABLE and DSH_PORTABLE_TEST_SEMVER (or DSH_HOME) to test the upgrade fallback.'
    exit 0
}

$env:DSH_PORTABLE_LANG = 'en'
. (Join-Path $Repo 'root\portable-i18n.ps1')
$RootScript = Join-Path $Repo 'root\upgrade-dsh.ps1'
$Source = [IO.File]::ReadAllText($RootScript)
$Tokens = $null
$ParseErrors = $null
$Ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref]$Tokens, [ref]$ParseErrors)
if ($ParseErrors.Count) { throw "Cannot parse upgrade-dsh.ps1: $($ParseErrors[0].Message)" }
$Wanted = @(
    'Write-Utf8NoBom',
    'Get-MinimumReleaseAgeViolations',
    'Invoke-NodeHelper',
    'Get-ProfilePackagePath',
    'Find-PreviousCompatiblePluginVersion',
    'Invoke-PluginUpdateWithFallback'
)
$FunctionAsts = $Ast.FindAll({
    param($NodeNode)
    $NodeNode -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $true)
foreach ($Name in $Wanted) {
    $Definition = @($FunctionAsts | Where-Object Name -eq $Name)[0]
    if (!$Definition) { throw "Function $Name was not found in upgrade-dsh.ps1" }
    Invoke-Expression $Definition.Extent.Text
}
$ActualFindPrevious = (Get-Command Find-PreviousCompatiblePluginVersion -CommandType Function).ScriptBlock

$HelperMatch = [regex]::Match($Source, "(?s)\`$HelperSource = @'\r?\n(.*?)\r?\n'@")
if (!$HelperMatch.Success) { throw 'The embedded Node helper was not found.' }
$Temp = Join-Path $PSScriptRoot ('portable-upgrade-fallback-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Temp | Out-Null
$HelperFile = Join-Path $Temp 'helper.cjs'
[IO.File]::WriteAllText($HelperFile, $HelperMatch.Groups[1].Value, [Text.UTF8Encoding]::new($false))
$Utf8Module = Join-Path $Repo 'root\portable-utf8.cjs'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (!$Condition) { throw "ASSERTION FAILED: $Message" }
}

function Reset-MockState {
    $script:InstallCalls = @()
    $script:FindCalls = @()
    $script:Prompts = @()
    $script:InstallResults = New-Object System.Collections.Queue
    $script:PreviousResults = New-Object System.Collections.Queue
    $script:Answers = New-Object System.Collections.Queue
    $script:ReleaseAgeFallbackAll = $false
    $script:InstalledVersion = '1.0.0'
}

function Invoke-PluginInstall {
    param([string]$PnpmCmd, [string]$ProfileDirectory, [string]$PackageSpec)
    $script:InstallCalls += $PackageSpec
    if ($script:InstallResults.Count -eq 0) { throw "Unexpected install: $PackageSpec" }
    $Result = $script:InstallResults.Dequeue()
    $script:InstalledVersion = [string]$Result.installed
    return [pscustomobject]@{ exitCode = [int]$Result.exitCode; outputText = [string]$Result.outputText }
}

function Get-PackageVersion {
    param([string]$File)
    return [string]$script:InstalledVersion
}

function Find-PreviousCompatiblePluginVersion {
    param(
        [string]$PnpmCmd, [string]$ProfileDirectory, [string]$BundleName,
        [string]$BlockedVersion, [string]$CurrentVersion, [string]$TargetVersion,
        [string]$NodeExe, [string]$HelperFile, [string]$SemverPath, [string]$CacheDir
    )
    $script:FindCalls += "$BundleName@$BlockedVersion"
    if ($script:PreviousResults.Count -eq 0) { throw 'Unexpected previous-version lookup' }
    return $script:PreviousResults.Dequeue()
}

function Read-Host {
    param([Parameter(Position = 0)][string]$Prompt)
    $script:Prompts += $Prompt
    if ($script:Answers.Count -eq 0) { throw "Unexpected prompt: $Prompt" }
    return [string]$script:Answers.Dequeue()
}

# Find-PreviousCompatiblePluginVersion is also exercised against a fake pnpm CLI.
function Invoke-NodeHelper {
    param(
        [string]$NodeExe, [string]$HelperFile, [string]$SemverPath,
        [string]$Mode, [string]$InputFile
    )
    $Output = & $NodeExe $HelperFile $SemverPath $Mode $InputFile $Utf8Module
    if ($LASTEXITCODE -ne 0) { throw "Node helper failed in mode $Mode" }
    return (($Output | Out-String).Trim() | ConvertFrom-Json)
}

function New-BlockedAttempt {
    param([string]$Spec, [string]$Installed = '1.0.0')
    $Now = [DateTime]::UtcNow
    $Published = $Now.AddHours(-1).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $Cutoff = $Now.AddHours(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')
    return [pscustomobject]@{
        exitCode = 1
        installed = $Installed
        outputText = "ERR_PNPM_MINIMUM_RELEASE_AGE $Spec was published at $Published, within the minimumReleaseAge cutoff ($Cutoff)"
    }
}

function New-Attempt {
    param([int]$ExitCode, [string]$Installed)
    return [pscustomobject]@{ exitCode = $ExitCode; installed = $Installed; outputText = 'fixture output' }
}

function New-Previous {
    param([string]$Version)
    return [pscustomobject]@{
        version = $Version
        manifest = if ($Version) { [pscustomobject]@{ version = $Version } } else { $null }
        error = $null
    }
}

$CommonArguments = @{
    PnpmCmd = 'fake-pnpm'; ProfileDirectory = $Temp; TargetVersion = '0.3.0'
    NodeExe = $NodeExe; HelperFile = $HelperFile; SemverPath = $SemverPath; CacheDir = $Temp
    InstallIndex = 1; UpdateCount = 1
}
try {
    # A blocked latest version prompts for the previous compatible version and verifies it.
    Reset-MockState
    $script:InstallResults.Enqueue((New-BlockedAttempt 'demo-plugin@2.0.0'))
    $script:InstallResults.Enqueue((New-Attempt 0 '1.5.0'))
    $script:PreviousResults.Enqueue((New-Previous '1.5.0'))
    $script:Answers.Enqueue('y')
    $Item = [pscustomobject]@{ name = 'demo-plugin'; currentVersion = '1.0.0'; candidateVersion = '2.0.0'; currentCompatible = $true }
    $Outcome = Invoke-PluginUpdateWithFallback -Item $Item @CommonArguments -NonInteractive:$false
    Assert-True ($Outcome.status -eq 'verified') 'yes should verify the fallback install'
    Assert-True ($Outcome.usedFallback -eq $true) 'yes should mark the fallback as used'
    Assert-True ($Item.candidateVersion -eq '1.5.0') 'accepted fallback should update the plan item'
    Assert-True (($script:InstallCalls -join ',') -eq 'demo-plugin@2.0.0,demo-plugin@1.5.0') 'fallback should install the previous exact version'
    Assert-True ($script:Prompts.Count -eq 1) 'one fallback prompt expected'
    Assert-True ($script:Prompts[0].Contains('Yes to all')) 'fallback prompt should offer Yes to all'
    Assert-True ($script:ReleaseAgeFallbackAll -eq $false) 'a single yes must not enable Yes to all'

    # Declining preserves the current version and never calls the exemption path.
    Reset-MockState
    $script:InstallResults.Enqueue((New-BlockedAttempt 'demo-plugin@2.0.0'))
    $script:PreviousResults.Enqueue((New-Previous '1.5.0'))
    $script:Answers.Enqueue('n')
    $Item = [pscustomobject]@{ name = 'demo-plugin'; currentVersion = '1.0.0'; candidateVersion = '2.0.0'; currentCompatible = $true }
    $Outcome = Invoke-PluginUpdateWithFallback -Item $Item @CommonArguments -NonInteractive:$false
    Assert-True ($Outcome.status -eq 'failed') 'no should leave the plugin unresolved'
    Assert-True (($script:InstallCalls -join ',') -eq 'demo-plugin@2.0.0') 'no must not install the fallback'
    Assert-True ($Item.candidateVersion -eq '2.0.0') 'no must not mutate the plan item'

    # Yes to all applies to later blocked plugins without another prompt.
    Reset-MockState
    $script:InstallResults.Enqueue((New-BlockedAttempt 'alpha@3.0.0'))
    $script:InstallResults.Enqueue((New-Attempt 0 '2.0.0'))
    $script:InstallResults.Enqueue((New-BlockedAttempt 'beta@2.0.0'))
    $script:InstallResults.Enqueue((New-Attempt 0 '1.0.0'))
    $script:PreviousResults.Enqueue((New-Previous '2.0.0'))
    $script:PreviousResults.Enqueue((New-Previous '1.0.0'))
    $script:Answers.Enqueue('a')
    $Alpha = [pscustomobject]@{ name = 'alpha'; currentVersion = '1.0.0'; candidateVersion = '3.0.0'; currentCompatible = $true }
    $Beta = [pscustomobject]@{ name = 'beta'; currentVersion = '0.5.0'; candidateVersion = '2.0.0'; currentCompatible = $true }
    $First = Invoke-PluginUpdateWithFallback -Item $Alpha @CommonArguments -NonInteractive:$false
    $Second = Invoke-PluginUpdateWithFallback -Item $Beta @CommonArguments -NonInteractive:$false
    Assert-True ($First.status -eq 'verified' -and $Second.status -eq 'verified') 'Yes to all should verify both fallbacks'
    Assert-True ($script:Prompts.Count -eq 1) 'Yes to all should suppress the second prompt'
    Assert-True ($script:ReleaseAgeFallbackAll -eq $true) 'Yes to all should persist for the run'
    Assert-True (($script:InstallCalls -join ',') -eq 'alpha@3.0.0,alpha@2.0.0,beta@2.0.0,beta@1.0.0') 'both plugins should fall back'

    # Retrying the currently blocked version is available without accepting a fallback.
    Reset-MockState
    $script:InstallResults.Enqueue((New-BlockedAttempt 'demo-plugin@2.0.0'))
    $script:InstallResults.Enqueue((New-Attempt 0 '2.0.0'))
    $script:PreviousResults.Enqueue((New-Previous '1.5.0'))
    $script:Answers.Enqueue('r')
    $Item = [pscustomobject]@{ name = 'demo-plugin'; currentVersion = '1.0.0'; candidateVersion = '2.0.0'; currentCompatible = $true }
    $Outcome = Invoke-PluginUpdateWithFallback -Item $Item @CommonArguments -NonInteractive:$false
    Assert-True ($Outcome.status -eq 'verified' -and $Outcome.usedFallback -eq $false) 'retry should install the original version'
    Assert-True (($script:InstallCalls -join ',') -eq 'demo-plugin@2.0.0,demo-plugin@2.0.0') 'retry should attempt the blocked version again'
    Assert-True ($script:ReleaseAgeFallbackAll -eq $false) 'retry must not enable Yes to all'

    # If the first previous version is blocked too, the next compatible version is offered.
    Reset-MockState
    $script:InstallResults.Enqueue((New-BlockedAttempt 'demo-plugin@2.0.0'))
    $script:InstallResults.Enqueue((New-BlockedAttempt 'demo-plugin@1.8.0' '1.0.0'))
    $script:InstallResults.Enqueue((New-Attempt 0 '1.5.0'))
    $script:PreviousResults.Enqueue((New-Previous '1.8.0'))
    $script:PreviousResults.Enqueue((New-Previous '1.5.0'))
    $script:Answers.Enqueue('y')
    $script:Answers.Enqueue('y')
    $Item = [pscustomobject]@{ name = 'demo-plugin'; currentVersion = '1.0.0'; candidateVersion = '2.0.0'; currentCompatible = $true }
    $Outcome = Invoke-PluginUpdateWithFallback -Item $Item @CommonArguments -NonInteractive:$false
    Assert-True ($Outcome.status -eq 'verified' -and $Item.candidateVersion -eq '1.5.0') 'a blocked fallback should walk to the next previous version'
    Assert-True (($script:InstallCalls -join ',') -eq 'demo-plugin@2.0.0,demo-plugin@1.8.0,demo-plugin@1.5.0') 'walk should try each previous version in order'
    Assert-True ($script:Prompts.Count -eq 2) 'each new previous version needs its own consent unless Yes to all is chosen'

    # Non-interactive runs preserve release-age protection.
    Reset-MockState
    $script:InstallResults.Enqueue((New-BlockedAttempt 'demo-plugin@2.0.0'))
    $script:PreviousResults.Enqueue((New-Previous '1.5.0'))
    $Item = [pscustomobject]@{ name = 'demo-plugin'; currentVersion = '1.0.0'; candidateVersion = '2.0.0'; currentCompatible = $true }
    $Outcome = Invoke-PluginUpdateWithFallback -Item $Item @CommonArguments -NonInteractive:$true
    Assert-True ($Outcome.status -eq 'failed') 'non-interactive mode should not accept fallback'
    Assert-True ($script:Prompts.Count -eq 0) 'non-interactive mode must not prompt'
    Assert-True (($script:InstallCalls -join ',') -eq 'demo-plugin@2.0.0') 'non-interactive mode must not install previous'

    # The real lookup filters to compatible previous versions newer than installed.
    $FakePnpm = Join-Path $Temp 'fake-pnpm.ps1'
    $FakeSource = @'
param([string]$Command, [string]$Spec, [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest)
if ($Command -ne 'view') { exit 2 }
if ($Spec -eq 'demo-plugin' -and ($Rest -contains 'versions')) {
    Write-Output '["1.0.0","1.2.0","1.4.0","1.5.0","1.9.0-beta.1","2.0.0"]'
    exit 0
}
if ($Spec -eq 'demo-plugin@1.5.0') {
    Write-Output '{"version":"1.5.0","engines":{"dsh":"<0.3.0"},"peerDependencies":{},"dsh":{}}'
    exit 0
}
if ($Spec -eq 'demo-plugin@1.4.0') {
    Write-Output '{"version":"1.4.0","engines":{"dsh":">=0.3.0 <0.4.0"},"peerDependencies":{},"dsh":{}}'
    exit 0
}
if ($Spec -eq 'demo-plugin@1.2.0') {
    Write-Output '{"version":"1.2.0","engines":{"dsh":">=0.3.0 <0.4.0"},"peerDependencies":{},"dsh":{}}'
    exit 0
}
exit 1
'@
    [IO.File]::WriteAllText($FakePnpm, $FakeSource, [Text.UTF8Encoding]::new($false))
    $Previous = & $ActualFindPrevious -PnpmCmd $FakePnpm -ProfileDirectory $Temp `
        -BundleName 'demo-plugin' -BlockedVersion '2.0.0' -CurrentVersion '1.0.0' -TargetVersion '0.3.0' `
        -NodeExe $NodeExe -HelperFile $HelperFile -SemverPath $SemverPath -CacheDir $Temp
    Assert-True (!$Previous.error) "previous-version lookup returned an error: $($Previous.error)"
    Assert-True ($Previous.version -eq '1.4.0') "expected 1.4.0 as previous compatible version, got '$($Previous.version)'"
    Assert-True ($Previous.manifest.version -eq '1.4.0') 'previous manifest metadata should be returned'

    Write-Host 'Portable upgrade fallback tests passed.'
} finally {
    if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Recurse -Force }
}
