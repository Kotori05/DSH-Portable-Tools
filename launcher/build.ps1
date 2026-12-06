param([string]$Root = (Join-Path (Split-Path -Parent $PSScriptRoot) 'root'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$Assets = Join-Path $Root 'assets'
[void][IO.Directory]::CreateDirectory($Assets)
$Compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
function Write-PortableIcon([string]$Source, [string]$Destination) {
    $Image = [Drawing.Image]::FromFile($Source)
    $Frames = [Collections.Generic.List[object]]::new()
    try {
        foreach ($Size in 16, 24, 32, 48, 64, 128, 256) {
            $Bitmap = [Drawing.Bitmap]::new($Size, $Size, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
            $Graphic = [Drawing.Graphics]::FromImage($Bitmap)
            $Stream = [IO.MemoryStream]::new()
            try {
                $Graphic.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $Graphic.DrawImage($Image, 0, 0, $Size, $Size)
                $Bitmap.Save($Stream, [Drawing.Imaging.ImageFormat]::Png)
                $Frames.Add([pscustomobject]@{ Size = $Size; Data = $Stream.ToArray() })
            } finally { $Graphic.Dispose(); $Bitmap.Dispose(); $Stream.Dispose() }
        }
    } finally { $Image.Dispose() }
    $Writer = [IO.BinaryWriter]::new([IO.File]::Create($Destination))
    try {
        $Writer.Write([uint16]0); $Writer.Write([uint16]1); $Writer.Write([uint16]$Frames.Count)
        $Offset = 6 + 16 * $Frames.Count
        foreach ($Frame in $Frames) {
            $Edge = [byte]($Frame.Size % 256)
            $Writer.Write($Edge); $Writer.Write($Edge); $Writer.Write([uint16]0)
            $Writer.Write([uint16]1); $Writer.Write([uint16]32)
            $Writer.Write([uint32]$Frame.Data.Length); $Writer.Write([uint32]$Offset)
            $Offset += $Frame.Data.Length
        }
        foreach ($Frame in $Frames) { $Writer.Write([byte[]]$Frame.Data) }
    } finally { $Writer.Dispose() }
}
foreach ($Mode in @(@{Name='setup'; Output=(Join-Path $Root 'DSH Portable Setup.exe')}, @{Name='project'; Output=(Join-Path $Assets 'DSH Portable.exe')})) {
    $Icon = Join-Path $Assets ($Mode.Name + '.ico')
    Write-PortableIcon (Join-Path $Assets ($Mode.Name + '.png')) $Icon
    & $Compiler /nologo /target:winexe /platform:anycpu /codepage:65001 /reference:System.Windows.Forms.dll "/win32icon:$Icon" "/out:$($Mode.Output)" (Join-Path $PSScriptRoot 'PortableLauncher.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Windows launcher compilation failed.' }
}
