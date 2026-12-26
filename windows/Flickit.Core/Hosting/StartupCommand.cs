namespace Flickit.Core;

/// <summary>
/// The command line Flick-it registers to start at sign-in, and how a registered one is read back
/// (D48). Plain strings, so the rules are tested on every platform; the registry itself is in
/// <c>Flickit.Windows.StartupRegistration</c>.
/// </summary>
public static class StartupCommand
{
    /// <summary>Passed by the sign-in entry, so the log can tell a sign-in start from a manual one.</summary>
    public const string Flag = "--startup";

    /// <summary><c>"C:\path\Flickit.App.exe" --startup</c>. The path is always quoted: it may hold spaces.</summary>
    public static string For(string executablePath)
    {
        if (string.IsNullOrWhiteSpace(executablePath) || executablePath.Contains('"'))
        {
            throw new ArgumentException("not a usable executable path", nameof(executablePath));
        }
        return $"\"{executablePath}\" {Flag}";
    }

    /// <summary>
    /// The executable a registered command starts, or null unless it has exactly the shape
    /// <see cref="For"/> writes: a quoted path, then the flag and nothing else.
    /// </summary>
    public static string? ExecutableOf(string? command)
    {
        if (command is null) return null;
        var text = command.Trim();
        if (text.Length < 3 || text[0] != '"') return null;
        var close = text.IndexOf('"', 1);
        if (close <= 1) return null;
        if (text[(close + 1)..].Trim() != Flag) return null;
        return text[1..close];
    }

    /// <summary>True when <paramref name="command"/> starts this very executable (Windows paths ignore case).</summary>
    public static bool PointsTo(string? command, string executablePath)
        => ExecutableOf(command) is { } registered
           && string.Equals(registered, executablePath, StringComparison.OrdinalIgnoreCase);

    /// <summary>True when the process was started by the sign-in entry.</summary>
    public static bool IsStartupLaunch(IEnumerable<string> arguments)
        => arguments.Any(argument => string.Equals(argument, Flag, StringComparison.OrdinalIgnoreCase));
}
