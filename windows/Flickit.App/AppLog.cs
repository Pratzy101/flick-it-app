using System.Globalization;
using System.Text;
using Flickit.Windows;

namespace Flickit.App;

/// <summary>
/// A small local diagnostic log: <c>%LOCALAPPDATA%\Flick-it\flickit.log</c>, one timestamped line per
/// startup step, receiver event and unhandled exception. Written through on every line, so after a
/// hard crash the last line shows how far the app got. At 1 MB it moves to <c>flickit.old.log</c>.
/// Never throws: logging must not be what breaks the app.
/// </summary>
public static class AppLog
{
    const long MaxBytes = 1024 * 1024;
    static readonly Lock gate = new();
    static readonly string path = Path.Combine(WindowsShell.DefaultAppDataFolder, "flickit.log");

    public static string FilePath => path;

    public static void Write(string message)
    {
        try
        {
            var line = string.Create(CultureInfo.InvariantCulture,
                $"{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff} [{Environment.CurrentManagedThreadId}] {message}{Environment.NewLine}");
            lock (gate)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                var info = new FileInfo(path);
                if (info.Exists && info.Length > MaxBytes)
                {
                    File.Move(path, Path.Combine(info.DirectoryName!, "flickit.old.log"), overwrite: true);
                }
                using var stream = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite, 4096, FileOptions.WriteThrough);
                stream.Write(Encoding.UTF8.GetBytes(line));
            }
        }
        catch
        {
            // Diagnostics only.
        }
    }

    public static void Error(string context, Exception error) => Write($"ERROR {context}: {error}");

    static readonly string markerPath = Path.Combine(WindowsShell.DefaultAppDataFolder, "running.marker");

    /// <summary>
    /// Call once at startup. A marker file lives for exactly as long as the app runs; finding one at
    /// startup means the previous run ended without a clean quit (a native crash, the process being
    /// killed, or Windows ending the session without notice). Managed exceptions are logged by the
    /// handlers in <c>App</c>; this catches what they can't.
    /// </summary>
    public static void BeginSession()
    {
        try
        {
            if (File.Exists(markerPath))
            {
                var previous = File.ReadAllText(markerPath).Trim();
                Write($"previous run ended without a clean quit ({previous}); see the lines before this start, " +
                      "then Windows' Reliability Monitor or the Application event log for a crash record");
            }
            Directory.CreateDirectory(Path.GetDirectoryName(markerPath)!);
            File.WriteAllText(markerPath, string.Create(CultureInfo.InvariantCulture,
                $"pid {Environment.ProcessId}, started {DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss}"));
        }
        catch
        {
            // Diagnostics only.
        }
    }

    /// <summary>Call on a clean quit, and when Windows ends the session, so the next start knows.</summary>
    public static void EndSession(string reason)
    {
        Write($"---- end: {reason}");
        try { File.Delete(markerPath); } catch { /* Diagnostics only. */ }
    }
}
