# Read only valid UTF-8, with an optional UTF-8 BOM.
function Read-PortableUtf8([string]$Path) {
    $Bytes = [IO.File]::ReadAllBytes($Path)
    $Bom = $Bytes.Length -ge 3 -and $Bytes[0] -eq 239 -and $Bytes[1] -eq 187 -and $Bytes[2] -eq 191
    $Offset = if ($Bom) { 3 } else { 0 }
    try { $Text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes, $Offset, $Bytes.Length - $Offset) }
    catch {
        if (Get-Command Get-PortableText -ErrorAction SilentlyContinue) { throw (Get-PortableText 'integrity.utf8-read' 'Cannot read valid UTF-8 from {0}.' @($Path)) }
        throw ('Cannot read valid UTF-8 from {0}.' -f $Path)
    }
    [pscustomobject]@{ Text = $Text; Bom = $Bom }
}

function Write-PortableUtf8Replacement([string]$Node, [string]$Path, [string]$Content, [bool]$Bom) {
    $Folder = [IO.Path]::GetDirectoryName($Path)
    $Temporary = Join-Path $Folder ('.portable-utf8-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $Stream = [IO.File]::Open($Temporary, 'CreateNew', 'Write', 'None')
    try {
        try {
            $Encoding = [Text.UTF8Encoding]::new($Bom, $true)
            $Preamble = $Encoding.GetPreamble()
            $Bytes = $Encoding.GetBytes($Content)
            $Stream.Write($Preamble, 0, $Preamble.Length)
            $Stream.Write($Bytes, 0, $Bytes.Length)
            $Stream.Flush($true)
        } finally { $Stream.Dispose() }
        & $Node -e "require('node:fs').renameSync(process.argv[1], process.argv[2])" $Temporary $Path
        if ($LASTEXITCODE -ne 0) { throw (Get-PortableText 'integrity.replace-failed' 'Could not replace UTF-8 configuration {0}.' @($Path)) }
    } finally { if ([IO.File]::Exists($Temporary)) { [IO.File]::Delete($Temporary) } }
}
