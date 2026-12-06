using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Windows.Forms;

internal static class PortableLauncher
{
    [STAThread]
    private static void Main()
    {
        string root = AppDomain.CurrentDomain.BaseDirectory;
        string batch = Path.Combine(root, "portable.cmd");
        string locale = Environment.GetEnvironmentVariable("DSH_PORTABLE_LANG");
        if (String.IsNullOrWhiteSpace(locale)) locale = CultureInfo.CurrentUICulture.Name;
        bool chinese = locale.Equals("zh", StringComparison.OrdinalIgnoreCase) ||
                       locale.StartsWith("zh-", StringComparison.OrdinalIgnoreCase);
        try
        {
            if (!File.Exists(batch)) throw new FileNotFoundException("portable.cmd");
            Process.Start(new ProcessStartInfo(batch) { WorkingDirectory = root, UseShellExecute = true });
        }
        catch (Exception error)
        {
            string message = chinese ? "无法打开 Portable 选单。" : "Could not open the Portable menu.";
            MessageBox.Show(message + "\n" + error.Message, "DSH-Portable-Tools", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }
}
