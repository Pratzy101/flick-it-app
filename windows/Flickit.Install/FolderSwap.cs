namespace Flickit.Install;

/// <summary>
/// Puts a fully unpacked new version in place (D49). The old folder is renamed aside first and only
/// deleted once the new one is in; if the rename of the new one fails, the old one goes back. Either
/// way a working version stays installed.
/// </summary>
public static class FolderSwap
{
    public static void Replace(string staged, string installed)
    {
        var aside = installed + ".old";
        DeleteIfPresent(aside);
        var hadOld = Directory.Exists(installed);
        if (hadOld) Retry(() => Directory.Move(installed, aside));
        try
        {
            Retry(() => Directory.Move(staged, installed));
        }
        catch
        {
            if (hadOld && !Directory.Exists(installed)) Retry(() => Directory.Move(aside, installed));
            throw;
        }
        // The new version is in; a leftover old folder is only clutter, tried again on the next run.
        try { DeleteIfPresent(aside); } catch (IOException) { } catch (UnauthorizedAccessException) { }
    }

    public static void DeleteIfPresent(string folder)
    {
        if (Directory.Exists(folder)) Directory.Delete(folder, recursive: true);
    }

    /// <summary>
    /// Antivirus scanners and Explorer briefly hold freshly written files, which makes a rename or a
    /// delete fail with access denied. Up to 5 s of retries, then the error stands.
    /// </summary>
    public static void Retry(Action action, int attempts = 20)
    {
        for (var attempt = 1; ; attempt++)
        {
            try { action(); return; }
            catch (Exception error) when (attempt < attempts && error is IOException or UnauthorizedAccessException)
            {
                Thread.Sleep(250);
            }
        }
    }
}
