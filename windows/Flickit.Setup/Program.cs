using System.Diagnostics;
using System.Reflection;
using Flickit.Core;
using Flickit.Install;
using Flickit.Windows;
using Microsoft.Win32;

namespace Flickit.Setup;

/// <summary>
/// Flick-it Setup (D49). No arguments: install, or update an installed copy in place. <c>--uninstall</c>:
/// what Settings › Apps › Uninstall runs. Everything is per user. The one exception is the firewall
/// step (D50): <c>--firewall add|remove</c>, which Setup runs as a second, elevated copy of itself.
/// </summary>
static class Program
{
    const string UninstallKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\Flick-it";
    const string PayloadResource = "Flickit.Setup.app.zip";
    /// <summary>Passed to the temporary uninstaller, which deletes itself when it ends.</summary>
    const string TempCopyFlag = "--temp-copy";

    [STAThread]
    static int Main(string[] args)
    {
        // Before the one-Setup lock: the Setup that holds it is the one waiting for this step.
        var firewall = FirewallCommandLine.Parse(args);
        if (firewall != FirewallCommand.None) return RunFirewallStep(firewall);

        var isTempCopy = HasFlag(args, TempCopyFlag);
        // One Setup at a time: a second one would delete the first one's staging folder mid-unpack.
        // The temporary uninstaller waits for the installed copy that started it to exit.
        using var oneSetup = new Mutex(initiallyOwned: false, @"Local\Flickit.Setup");
        var onlySetup = TryAcquire(oneSetup, isTempCopy ? TimeSpan.FromSeconds(10) : TimeSpan.Zero);
        try
        {
            if (!onlySetup)
            {
                Dialog.Info("Flick-it Setup is already running. Finish or close it first.");
                return 1;
            }
            var layout = new InstallLayout(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData));
            return HasFlag(args, "--uninstall") ? Uninstall(layout, isTempCopy) : Install(layout);
        }
        catch (InstallException error)
        {
            Dialog.Error(error.Message);
            return 1;
        }
        catch (Exception error)
        {
            Dialog.Error($"Setup couldn't finish: {error.Message}\n\nIf Flick-it doesn't start from the Start menu, run Setup again.");
            return 1;
        }
        finally
        {
            if (isTempCopy && Environment.ProcessPath is { } self) DeleteSelfLater(self);
        }
    }

    static bool TryAcquire(Mutex mutex, TimeSpan wait)
    {
        try { return mutex.WaitOne(wait); }
        catch (AbandonedMutexException) { return true; } // its owner exited without releasing: ours now
    }

    static bool HasFlag(string[] args, string flag)
        => args.Any(a => string.Equals(a, flag, StringComparison.OrdinalIgnoreCase));

    static int Install(InstallLayout layout)
    {
        var self = Environment.ProcessPath ?? throw new InstallException("Setup can't find its own file.");
        if (IsInside(self, layout.InstallFolder))
        {
            throw new InstallException("This is the installed copy of Setup. To update, run the Setup you downloaded.");
        }

        var version = SetupVersion();
        var installed = InstalledVersion();
        var question = installed is null
            ? $"Install Flick-it {version} for {Environment.UserName}?\n\n" +
              $"It goes to {layout.InstallFolder} and starts when you sign in (you can switch that off in Flick-it's Settings). No admin rights needed."
            : $"Flick-it {installed} is installed. Replace it with {version}?\n\nYour pairings, settings and received files are kept.";
        if (!Dialog.Confirm(question)) return 1;

        using var payload = Assembly.GetExecutingAssembly().GetManifestResourceStream(PayloadResource)
            ?? throw new InstallException("This Setup has no app inside. Build it with windows\\build-setup.ps1.");
        Payload.VerifySha256(payload, ExpectedSha256());

        // Unpack while the old version keeps running: a bad payload stops here and changes nothing.
        FolderSwap.Retry(() => FolderSwap.DeleteIfPresent(layout.StagingFolder));
        var bytes = Payload.ExtractTo(payload, layout.StagingFolder);
        if (!File.Exists(Path.Combine(layout.StagingFolder, InstallLayout.AppExe)))
        {
            FolderSwap.DeleteIfPresent(layout.StagingFolder);
            throw new InstallException($"This Setup is damaged: the app inside has no {InstallLayout.AppExe}.");
        }
        File.Copy(self, Path.Combine(layout.StagingFolder, InstallLayout.SetupCopy));
        bytes += new FileInfo(self).Length;

        if (!StopRunningApp())
        {
            FolderSwap.DeleteIfPresent(layout.StagingFolder);
            return 1;
        }
        try
        {
            FolderSwap.Replace(layout.StagingFolder, layout.InstallFolder);
        }
        catch
        {
            // The old version is back in place (FolderSwap restores it); start it again before reporting.
            if (File.Exists(layout.AppPath)) StartApp(layout);
            throw;
        }

        Shortcut.Create(layout.StartMenuShortcut, layout.AppPath, layout.InstallFolder, "Receive flicks from your iPhone");
        // A fresh install turns start-at-sign-in on (owner's choice, D48); an update keeps what the owner set.
        if (installed is null) StartupRegistration.Enable(layout.AppPath);
        WriteUninstallEntry(layout, version, bytes);

        var firewallNote = AllowThroughFirewall(layout);
        StartApp(layout);
        Dialog.Info((installed is null
            ? "Flick-it is installed and running: its icon is by the clock. Pair your iPhone from the icon's menu."
            : $"Flick-it is updated to {version} and running.") + firewallNote);
        return 0;
    }

    /// <summary>
    /// Adds the two firewall rules through the elevated step unless rules for this path already
    /// work on every profile (an update keeps the same path). Declining leaves the install working; the tray offers it again.
    /// Returns a line for the final message.
    /// </summary>
    static string AllowThroughFirewall(InstallLayout layout)
    {
        try
        {
            if (WindowsFirewall.HealthyOnEveryProfile(layout.AppPath)) return "";
        }
        catch (Exception)
        {
            // Unreadable: offer the step anyway; it replaces only Flick-it's own rules.
        }
        if (!Dialog.Confirm(
                "Let Flick-it through Windows Firewall?\n\n" +
                "Windows asks for permission once. Flick-it gets two rules that allow devices on your local network only, " +
                "on any network type: Windows often marks home Wi-Fi as Public, and without them your iPhone may not find this PC.\n\n" +
                "Choose Cancel to skip. You can do it later from Flick-it's icon › Fix Firewall."))
        {
            return "\n\nFirewall rules skipped. If your iPhone can't find this PC, choose Fix Firewall from Flick-it's icon.";
        }
        return FirewallStep.Run(layout.SetupCopyPath, FirewallCommand.Add) switch
        {
            FirewallStepResult.Done => "\n\nWindows Firewall now lets devices on your local network reach Flick-it.",
            FirewallStepResult.Declined => "\n\nFirewall rules not added. If your iPhone can't find this PC, choose Fix Firewall from Flick-it's icon.",
            _ => "\n\nFirewall rules couldn't be added. Choose Fix Firewall from Flick-it's icon to try again.",
        };
    }

    /// <summary>
    /// The elevated step (D50), started by <see cref="FirewallStep.Run"/> with the UAC prompt. No UI:
    /// the caller reports. <c>add</c> allows the Flickit.App.exe next to this file and nothing else.
    /// </summary>
    static int RunFirewallStep(FirewallCommand command)
    {
        try
        {
            switch (command)
            {
                case FirewallCommand.Add:
                    var folder = Path.GetDirectoryName(Environment.ProcessPath) ?? "";
                    var app = Path.Combine(folder, InstallLayout.AppExe);
                    if (folder.Length == 0 || !File.Exists(app)) return 3;
                    WindowsFirewall.Allow(Path.GetFullPath(app));
                    return 0;
                case FirewallCommand.Remove:
                    WindowsFirewall.RemoveOurs();
                    return 0;
                default:
                    return 2;
            }
        }
        catch (UnauthorizedAccessException)
        {
            return 5;
        }
        catch (Exception)
        {
            return 1;
        }
    }

    static void StartApp(InstallLayout layout)
        => Process.Start(new ProcessStartInfo(layout.AppPath) { UseShellExecute = false, WorkingDirectory = layout.InstallFolder });

    static int Uninstall(InstallLayout layout, bool isTempCopy)
    {
        var self = Environment.ProcessPath ?? throw new InstallException("Setup can't find its own file.");
        // Windows can't delete a running exe: the installed copy hands over to a temporary copy and exits.
        if (!isTempCopy && IsInside(self, layout.InstallFolder))
        {
            var temp = Path.Combine(Path.GetTempPath(), $"Flick-it Uninstall {Guid.NewGuid():N}.exe");
            File.Copy(self, temp);
            Process.Start(new ProcessStartInfo(temp, $"--uninstall {TempCopyFlag}") { UseShellExecute = false, WorkingDirectory = Path.GetTempPath() });
            return 0;
        }

        if (!Dialog.Confirm("Remove Flick-it from this PC?\n\nFiles you received stay in Downloads\\Flick-it.")) return 1;
        var removeData = Dialog.YesNo(
            "Also remove your pairings and settings?\n\nChoose No to keep them, so a reinstall stays paired with your iPhone.");
        if (!StopRunningApp()) return 1;
        var firewallNote = RemoveFirewallRules(self);

        // The installed copy of Setup that started this one may still be closing.
        FolderSwap.Retry(() => FolderSwap.DeleteIfPresent(layout.InstallFolder));
        FolderSwap.Retry(() => FolderSwap.DeleteIfPresent(layout.StagingFolder));
        if (File.Exists(layout.StartMenuShortcut)) File.Delete(layout.StartMenuShortcut);
        // Only our own entry: a portable copy elsewhere keeps its sign-in start.
        if (StartupRegistration.IsRegisteredFor(layout.AppPath)) StartupRegistration.Disable();
        Registry.CurrentUser.DeleteSubKeyTree(UninstallKey, throwOnMissingSubKey: false);
        if (removeData) FolderSwap.Retry(() => FolderSwap.DeleteIfPresent(layout.DataFolder));

        Dialog.Info((removeData ? "Flick-it was removed, with its pairings and settings." : "Flick-it was removed. Your pairings and settings are kept.") + firewallNote);
        return 0;
    }

    /// <summary>Removes the rules in Flick-it's group, with the UAC prompt, only if there are any.</summary>
    static string RemoveFirewallRules(string self)
    {
        try
        {
            if (WindowsFirewall.ReadRules().All(r => r.Grouping != FirewallPlan.Group)) return "";
        }
        catch (Exception)
        {
            // Unreadable: try the removal; it touches only Flick-it's group.
        }
        const string Leftover = "\n\nFlick-it's firewall rules are still there. To remove them: Windows Security › Firewall › Advanced settings › Inbound Rules, the \"Flick-it\" group.";
        return FirewallStep.Run(self, FirewallCommand.Remove) == FirewallStepResult.Done ? "" : Leftover;
    }

    /// <summary>
    /// Asks a running Flick-it to quit through the signal from D48 and waits up to 10 s for it to go.
    /// An older app without the signal, or one that doesn't answer, is left to the owner to quit.
    /// </summary>
    static bool StopRunningApp()
    {
        if (!IsAppRunning()) return true;
        // Signalled again on every pass: an app that has only just started may not be listening yet.
        for (var i = 0; i < 100 && IsAppRunning(); i++)
        {
            if (i % 10 == 0 && EventWaitHandle.TryOpenExisting(AppSignals.QuitEvent, out var quit))
            {
                using (quit) quit.Set();
            }
            Thread.Sleep(100);
        }
        while (IsAppRunning())
        {
            if (!Dialog.RetryCancel("Flick-it is still running. Right-click its icon by the clock, choose Quit, then choose Retry.")) return false;
        }
        Thread.Sleep(500); // the process is gone; give Windows a moment to release its files
        return true;
    }

    static bool IsAppRunning()
    {
        if (!Mutex.TryOpenExisting(AppSignals.SingleInstanceMutex, out var mutex)) return false;
        mutex.Dispose();
        return true;
    }

    static void WriteUninstallEntry(InstallLayout layout, string version, long bytes)
    {
        using var key = Registry.CurrentUser.CreateSubKey(UninstallKey, writable: true);
        key.SetValue("DisplayName", "Flick-it");
        key.SetValue("DisplayVersion", version);
        key.SetValue("Publisher", "Flick-it");
        key.SetValue("DisplayIcon", layout.AppPath);
        key.SetValue("InstallLocation", layout.InstallFolder);
        key.SetValue("UninstallString", layout.UninstallCommand);
        key.SetValue("InstallDate", DateTime.Now.ToString("yyyyMMdd"));
        key.SetValue("EstimatedSize", (int)Math.Min(int.MaxValue, bytes / 1024), RegistryValueKind.DWord);
        key.SetValue("NoModify", 1, RegistryValueKind.DWord);
        key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
    }

    static string? InstalledVersion()
    {
        using var key = Registry.CurrentUser.OpenSubKey(UninstallKey);
        return key?.GetValue("DisplayVersion") as string;
    }

    static string SetupVersion()
    {
        var informational = Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "?";
        return informational.Split('+')[0];
    }

    static string ExpectedSha256()
        => Assembly.GetExecutingAssembly().GetCustomAttributes<AssemblyMetadataAttribute>()
               .FirstOrDefault(a => a.Key == "FlickitPayloadSha256")?.Value ?? "";

    static bool IsInside(string path, string folder)
        => Path.GetFullPath(path).StartsWith(Path.GetFullPath(folder).TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase);

    /// <summary>
    /// The temporary uninstaller can't delete itself while it runs, so a hidden cmd removes it a few
    /// seconds after it exits, whether the uninstall finished, failed or was cancelled. Only a file
    /// named as Setup names its temporary copies; cmd runs from System32 so nothing in %TEMP% stands in
    /// for ping.
    /// </summary>
    static void DeleteSelfLater(string self)
    {
        if (self.Contains('"') || !Path.GetFileName(self).StartsWith("Flick-it Uninstall ", StringComparison.OrdinalIgnoreCase)) return;
        var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
        var cmd = Path.Combine(system, "cmd.exe");
        var ping = Path.Combine(system, "PING.EXE");
        Process.Start(new ProcessStartInfo(cmd, $"/d /c \"\"{ping}\" -n 4 127.0.0.1 >nul & del /f /q \"{self}\"\"")
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            WorkingDirectory = system,
        });
    }
}
