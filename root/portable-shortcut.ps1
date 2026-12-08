# Repair the package shortcut's custom icon after the ZIP has been extracted.
# A ZIP cannot know the extraction directory at build time, and Windows requires
# an absolute icon-resource path in a Shell Link.
$ErrorActionPreference = 'Stop'
$ToolRoot = $PSScriptRoot
$InstallRoot = [IO.Directory]::GetParent($ToolRoot).FullName
$ShortcutPath = Join-Path $InstallRoot 'DSH Portable Setup.lnk'
$MenuCommand = Join-Path $ToolRoot 'portable.cmd'
$IconPath = Join-Path $ToolRoot 'assets\setup.ico'
if (!(Test-Path -LiteralPath $ShortcutPath -PathType Leaf) -or
    !(Test-Path -LiteralPath $MenuCommand -PathType Leaf) -or
    !(Test-Path -LiteralPath $IconPath -PathType Leaf)) { return }
if (-not ('DshPortableShortcut.IShellLinkW' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
namespace DshPortableShortcut {
    [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
    internal class ShellLinkCom { }
    [ComImport, Guid("000214F9-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IShellLinkW {
        void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder file, int maxPath, IntPtr findData, uint flags);
        void GetIDList(out IntPtr itemIdList);
        void SetIDList(IntPtr itemIdList);
        void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, int maxName);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string name);
        void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder directory, int maxPath);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string directory);
        void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder arguments, int maxPath);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string arguments);
        void GetHotkey(out short hotkey);
        void SetHotkey(short hotkey);
        void GetShowCmd(out int showCmd);
        void SetShowCmd(int showCmd);
        void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder iconPath, int maxPath, out int iconIndex);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string iconPath, int iconIndex);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
        void Resolve(IntPtr window, uint flags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string path);
    }
    internal static class NativeMethods {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        internal static extern void SHChangeNotify(uint eventId, uint flags, string path, IntPtr item);
    }
    public static class ShortcutIcon {
        public static void Repair(string shortcut, string target, string icon, string workingDirectory) {
            object instance = new ShellLinkCom();
            try {
                var link = (IShellLinkW)instance;
                ((IPersistFile)instance).Load(shortcut, 0);
                link.SetPath(target);
                link.SetRelativePath(shortcut, 0);
                link.SetWorkingDirectory(workingDirectory);
                link.SetIconLocation(icon, 0);
                ((IPersistFile)instance).Save(shortcut, false);
            } finally { Marshal.FinalReleaseComObject(instance); }
            NativeMethods.SHChangeNotify(0x00002000u, 0x0005u, shortcut, IntPtr.Zero);
        }
    }
}
'@
}
try {
    [DshPortableShortcut.ShortcutIcon]::Repair(
        [IO.Path]::GetFullPath($ShortcutPath),
        [IO.Path]::GetFullPath($MenuCommand),
        [IO.Path]::GetFullPath($IconPath),
        [IO.Path]::GetFullPath($InstallRoot))
} catch {
    # The CMD menu remains usable if shortcut metadata is read-only or locked.
    Write-Verbose "Shortcut icon could not be refreshed: $($_.Exception.Message)"
}
