using System.Diagnostics;
using Flickit.Core;

namespace Flickit.Windows;

/// <summary>
/// Standard Windows folders and the only ways a desk card reaches the shell (D43). Every received
/// item goes through <see cref="ItemSafety"/> first: links must be http or https, and a file that can
/// run code is revealed in Explorer, never launched. A file is opened only while it carries Mark of
/// the Web, so Windows (SmartScreen, Office Protected View) treats it as a download.
/// </summary>
public static class WindowsShell
{
    const string ZoneIdentifier = ":Zone.Identifier";
    const string InternetZone = "[ZoneTransfer]\r\nZoneId=3\r\n";

    public static string DefaultReceivedFolder
        => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads", "Flick-it");

    public static string DefaultAppDataFolder
        => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Flick-it");

    /// <summary>
    /// Explorer by its full path, so nothing named explorer.exe on the search path or in the working
    /// folder can stand in for it.
    /// </summary>
    static string Explorer => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");

    /// <summary>
    /// Opens <paramref name="uri"/> in the default browser if it passes <see cref="ItemSafety.IsSafeWebLink"/>.
    /// Each call opens a new tab; the Mac reuses one tab (D42), which is a later W-step here.
    /// </summary>
    public static bool OpenLink(Uri? uri, Action<Exception>? onError = null)
    {
        if (!ItemSafety.IsSafeWebLink(uri)) return false;
        return Start(new ProcessStartInfo(uri!.AbsoluteUri) { UseShellExecute = true, Verb = "open" }, onError);
    }

    /// <summary>
    /// Opens a received file with its default app, or reveals it in Explorer when it can run code,
    /// isn't a plain existing file, or can't be given Mark of the Web.
    /// </summary>
    public static void OpenOrRevealFile(string path)
    {
        if (!TryFullPath(path, out var full)) return;
        if (ItemSafety.ShouldRevealInsteadOfOpen(full) || !File.Exists(full) || !HasMarkOfTheWeb(full))
        {
            RevealInExplorer(full);
            return;
        }
        Start(new ProcessStartInfo(full) { UseShellExecute = true, Verb = "open" });
    }

    /// <summary>Opens File Explorer with <paramref name="path"/> selected. Never runs the file.</summary>
    public static void RevealInExplorer(string path)
    {
        if (!TryFullPath(path, out var full)) return;
        // Explorer parses /select itself, so the path goes in quotes; Windows paths can't contain '"'.
        Start(new ProcessStartInfo(Explorer, $"/select,\"{full}\"") { UseShellExecute = false });
    }

    /// <summary>Opens <paramref name="folderPath"/> in File Explorer, creating it if needed.</summary>
    public static void OpenFolder(string folderPath)
    {
        if (!TryFullPath(folderPath, out var full)) return;
        Directory.CreateDirectory(full);
        var start = new ProcessStartInfo(Explorer) { UseShellExecute = false };
        start.ArgumentList.Add(full);
        Start(start);
    }

    /// <summary>
    /// True when the file has a Zone.Identifier stream, adding the Internet zone if it is missing.
    /// False on a volume without streams (FAT32, exFAT): such a file is revealed, not opened.
    /// </summary>
    static bool HasMarkOfTheWeb(string full)
    {
        try
        {
            if (File.Exists(full + ZoneIdentifier)) return true;
            File.WriteAllText(full + ZoneIdentifier, InternetZone);
            return File.Exists(full + ZoneIdentifier);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or NotSupportedException or ArgumentException)
        {
            return false;
        }
    }

    static bool TryFullPath(string path, out string full)
    {
        full = string.Empty;
        if (string.IsNullOrWhiteSpace(path) || path.Contains('"')) return false;
        try
        {
            full = Path.GetFullPath(path);
            return true;
        }
        catch (Exception error) when (error is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }
    }

    /// <summary>False when Windows refused to start it; <paramref name="onError"/> gets the reason.</summary>
    static bool Start(ProcessStartInfo start, Action<Exception>? onError = null)
    {
        try
        {
            using var _ = Process.Start(start);
            return true;
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException or PlatformNotSupportedException)
        {
            // No handler for the type, or the user cancelled a prompt: nothing to do but record it.
            onError?.Invoke(error);
            return false;
        }
    }
}
