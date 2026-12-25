using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

namespace CopyQueue
{
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            try
            {
                string srcDir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "CopyQueue",
                    "runtime");
                Directory.CreateDirectory(srcDir);

                ExtractResource("CopyQueue.src.Core.psm1", Path.Combine(srcDir, "Core.psm1"));
                ExtractResource("CopyQueue.src.Gui.psm1", Path.Combine(srcDir, "Gui.psm1"));

                string powershell = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.System),
                    "WindowsPowerShell\\v1.0\\powershell.exe");
                if (!File.Exists(powershell))
                {
                    powershell = "powershell.exe";
                }

                string guiPath = Path.Combine(srcDir, "Gui.psm1").Replace("'", "''");
                string command;
                if (args != null && args.Length > 0 && args[0] == "--check")
                {
                    command =
                        "Import-Module -Name '" + guiPath + "' -Force; " +
                        "Add-Type -AssemblyName System.Windows.Forms; " +
                        "$f = New-CqForm; $f.Show(); " +
                        "[System.Windows.Forms.Application]::DoEvents(); " +
                        "$ok = $f.Visible; $f.Close(); $f.Dispose(); " +
                        "if (-not $ok) { exit 1 }";
                }
                else
                {
                    command =
                        "Import-Module -Name '" + guiPath + "' -Force; " +
                        "Start-CqGui";
                }
                string arguments =
                    "-NoProfile -ExecutionPolicy Bypass -EncodedCommand " +
                    Convert.ToBase64String(Encoding.Unicode.GetBytes(command));

                ProcessStartInfo psi = new ProcessStartInfo
                {
                    FileName = powershell,
                    Arguments = arguments,
                    WorkingDirectory = srcDir,
                    UseShellExecute = false,
                    CreateNoWindow = true
                };

                using (Process process = Process.Start(psi))
                {
                    if (process == null)
                    {
                        return 2;
                    }
                    process.WaitForExit();
                    return process.ExitCode;
                }
            }
            catch (Exception ex)
            {
                try
                {
                    MessageBox.Show(
                        ex.Message,
                        "CopyQueue",
                        MessageBoxButtons.OK,
                        MessageBoxIcon.Error);
                }
                catch
                {
                    Console.Error.WriteLine(ex.Message);
                }
                return 1;
            }
        }

        private static void ExtractResource(string resourceName, string destination)
        {
            Assembly assembly = Assembly.GetExecutingAssembly();
            using (Stream stream = assembly.GetManifestResourceStream(resourceName))
            using (GZipStream gzip = new GZipStream(stream, CompressionMode.Decompress))
            using (MemoryStream output = new MemoryStream())
            {
                gzip.CopyTo(output);
                File.WriteAllBytes(destination, output.ToArray());
            }
        }
    }
}
