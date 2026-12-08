. (Join-Path $PSScriptRoot 'portable-utf8.ps1')
. (Join-Path $PSScriptRoot 'portable-layout.ps1')
# A caller may select a language for this process and its child tools.
$PortableUiCulture = if ($env:DSH_PORTABLE_LANG) { $env:DSH_PORTABLE_LANG } else { (Get-UICulture).Name }
$env:DSH_PORTABLE_LANG = if ($PortableUiCulture -match '^zh(?:-|$)') { 'zh-CN' } else { 'en' }
$PortableMessages = $null
if ($env:DSH_PORTABLE_LANG -eq 'zh-CN') {
    $PortableCatalogPath = Join-Path $PSScriptRoot 'locales\zh-CN.json'
    if (Test-Path -LiteralPath $PortableCatalogPath -PathType Leaf) {
        $PortableMessages = (Read-PortableUtf8 $PortableCatalogPath).Text | ConvertFrom-Json
    }
}
function Get-PortableText([string]$Key, [string]$English, [object[]]$Values) {
    $Message = $English
    if ($PortableMessages) {
        $Translation = $PortableMessages.PSObject.Properties[$Key]
        if ($Translation) { $Message = $Translation.Value }
    }
    if ($null -ne $Values -and $Values.Count) { return ($Message -f $Values) }
    return $Message
}
