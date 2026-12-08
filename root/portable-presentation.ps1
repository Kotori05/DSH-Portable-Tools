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

    if (-not ('DshPortableRelease.Shortcut' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
namespace DshPortableRelease {
    [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
    internal class ShellLinkCom { }
    [ComImport, Guid("000214F9-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IShellLinkW {
        void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder file, int maxPath, IntPtr findData, uint flags);
        void GetIDList(out IntPtr itemIdList);
        void SetIDList(IntPtr itemIdList);
        void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder name, int maxName);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string name);
        void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder directory, int maxPath);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string directory);
        void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder arguments, int maxPath);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string arguments);
        void GetHotkey(out short hotkey);
        void SetHotkey(short hotkey);
        void GetShowCmd(out int showCmd);
        void SetShowCmd(int showCmd);
        void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder iconPath, int maxPath, out int iconIndex);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string iconPath, int iconIndex);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
        void Resolve(IntPtr window, uint flags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string path);
    }
    public static class Shortcut {
        public static string ResolveTarget(string shortcut) {
            object instance = new ShellLinkCom();
            try {
                var link = (IShellLinkW)instance;
                ((IPersistFile)instance).Load(shortcut, 0);
                link.Resolve(IntPtr.Zero, (2000u << 16) | 0x71u);
                var target = new System.Text.StringBuilder(32768);
                link.GetPath(target, target.Capacity, IntPtr.Zero, 0);
                return target.ToString();
            } finally { Marshal.FinalReleaseComObject(instance); }
        }
        public static void Create(string shortcut, string target, string relativeTarget, string icon, string description) {
            object instance = new ShellLinkCom();
            try {
                var link = (IShellLinkW)instance;
                link.SetPath(target);
                link.SetRelativePath(relativeTarget, 0);
                link.SetDescription(description);
                link.SetIconLocation(icon, 0);
                ((IPersistFile)instance).Save(shortcut, false);
            } finally { Marshal.FinalReleaseComObject(instance); }
        }
    }
}
'@
    }
    $ShortcutPath = Join-Path $Destination 'DSH Portable Setup.lnk'
    # ZIP extraction paths vary. Start with a stable Windows icon; the shortcut
    # upgrades to the packaged setup icon on first launch when its final path is known.
    $InitialIcon = Join-Path $env:SystemRoot 'System32\shell32.dll'
    [DshPortableRelease.Shortcut]::Create($ShortcutPath, (Join-Path $ToolsRoot 'portable.cmd'),
        $ShortcutPath, $InitialIcon, 'Open the DSH portable tools menu')
}
