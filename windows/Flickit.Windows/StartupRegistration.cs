using Flickit.Core;
using Microsoft.Win32;

namespace Flickit.Windows;

/// <summary>
/// Start at sign-in (D48): one value, <c>Flick-it</c>, under the current user's Run key. Per user, no
/// admin. Task Manager › Startup apps can switch it off; Windows records that under
/// <c>StartupApproved\Run</c>, which counts here too, and turning the switch on in Flick-it clears it.
/// </summary>
public static class StartupRegistration
{
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string ApprovedKey = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
    public const string ValueName = "Flick-it";

    /// <summary>True when the Run value starts <paramref name="executablePath"/> and Task Manager hasn't disabled it.</summary>
    public static bool IsEnabled(string executablePath)
    {
        using var run = Registry.CurrentUser.OpenSubKey(RunKey);
        if (!StartupCommand.PointsTo(run?.GetValue(ValueName) as string, executablePath)) return false;
        using var approved = Registry.CurrentUser.OpenSubKey(ApprovedKey);
        // Task Manager writes 12 bytes; an even first byte means enabled (02), odd means disabled (03).
        return approved?.GetValue(ValueName) is not byte[] { Length: > 0 } state || (state[0] & 1) == 0;
    }

    /// <summary>True when the Run value starts <paramref name="executablePath"/>, whatever Task Manager says.</summary>
    public static bool IsRegisteredFor(string executablePath)
    {
        using var run = Registry.CurrentUser.OpenSubKey(RunKey);
        return StartupCommand.PointsTo(run?.GetValue(ValueName) as string, executablePath);
    }

    public static void Enable(string executablePath)
    {
        using (var run = Registry.CurrentUser.CreateSubKey(RunKey, writable: true))
        {
            run.SetValue(ValueName, StartupCommand.For(executablePath), RegistryValueKind.String);
        }
        using var approved = Registry.CurrentUser.OpenSubKey(ApprovedKey, writable: true);
        approved?.DeleteValue(ValueName, throwOnMissingValue: false);
    }

    public static void Disable()
    {
        using var run = Registry.CurrentUser.OpenSubKey(RunKey, writable: true);
        run?.DeleteValue(ValueName, throwOnMissingValue: false);
    }
}
