function Write-PortableIcon([string]$Source, [string]$Destination) {
    Add-Type -AssemblyName System.Drawing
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

function Write-PortablePresentation([string]$Destination) {
    $ToolsRoot = Join-Path $Destination 'portable-tools'
    Write-PortableIcon (Join-Path $ToolsRoot 'assets\project.png') (Join-Path $ToolsRoot 'assets\project.ico')
    Write-PortableIcon (Join-Path $ToolsRoot 'assets\setup.png') (Join-Path $ToolsRoot 'assets\setup.ico')
    # desktop.ini is consumed by Explorer after extraction; ordinary ZIP files cannot carry their own Windows icon.
    $DesktopIni = Join-Path $Destination 'desktop.ini'
    [IO.File]::WriteAllText($DesktopIni, "[.ShellClassInfo]`r`nIconResource=portable-tools\assets\project.ico,0`r`n", [Text.Encoding]::Unicode)
    (Get-Item -LiteralPath $DesktopIni -Force).Attributes = [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System
    (Get-Item -LiteralPath $Destination -Force).Attributes = [IO.FileAttributes]::ReadOnly -bor [IO.FileAttributes]::System
}
