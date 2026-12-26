using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.Versioning;
using Flickit.Core;

namespace Flickit.Windows;

public enum FirewallStepResult { Done, Declined, Failed, Unavailable }

/// <summary>
/// Runs Setup's elevated firewall step (D50): <c>"Flick-it Setup.exe" --firewall add|remove</c>
/// with the UAC prompt, and waits for it. Used by Setup at install and uninstall, and by the tray's
/// Fix Firewall. Setup allows the Flickit.App.exe next to it, never a path it is given.
/// </summary>
[SupportedOSPlatform("windows")]
public static class FirewallStep
{
    public const string SetupFileName = "Flick-it Setup.exe";
    const int ErrorCancelled = 1223; // the owner chose No on the UAC prompt

    public static FirewallStepResult Run(string setupPath, FirewallCommand command, TimeSpan? timeout = null)
    {
        if (!File.Exists(setupPath)) return FirewallStepResult.Unavailable;
        try
        {
            using var process = Process.Start(new ProcessStartInfo(setupPath, FirewallCommandLine.Arguments(command))
            {
                UseShellExecute = true,
                Verb = "runas",
                WorkingDirectory = Path.GetDirectoryName(setupPath)!,
            });
            if (process is null) return FirewallStepResult.Failed;
            if (!process.WaitForExit(timeout ?? TimeSpan.FromMinutes(2))) return FirewallStepResult.Failed;
            return process.ExitCode == 0 ? FirewallStepResult.Done : FirewallStepResult.Failed;
        }
        catch (Win32Exception error) when (error.NativeErrorCode == ErrorCancelled)
        {
            return FirewallStepResult.Declined;
        }
        catch (Exception error) when (error is Win32Exception or InvalidOperationException or IOException or UnauthorizedAccessException)
        {
            // Blocked by policy or antivirus, say: install and uninstall carry on without the rules.
            return FirewallStepResult.Failed;
        }
    }
}
