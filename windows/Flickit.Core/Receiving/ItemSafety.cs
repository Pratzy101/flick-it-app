namespace Flickit.Core;

/// <summary>
/// What a desk card may do when opened (D43), matching the Mac's rules: links open only if they are
/// http or https and pass <see cref="LinkPolicy"/> again; a file that can run code (executable,
/// script, installer, shortcut, disk image, Office add-in and the like) is revealed in the file
/// manager, never launched. Received files also carry Mark of the Web (<see cref="ReceivedStorage"/>),
/// so whatever does open is treated as a download.
/// </summary>
public static class ItemSafety
{
    // A deny list, as on the Mac: received kinds are photos, videos, documents and text, and opening
    // those with their default app is the point of the desk. Anything here is revealed instead.
    static readonly HashSet<string> CodeRunningExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        // Windows programs and installers
        "exe", "com", "scr", "pif", "cpl", "msc", "msi", "msp", "mst", "msix", "msixbundle", "appx",
        "appxbundle", "appinstaller", "application", "appref-ms", "gadget", "diagcab", "xbap",
        // Windows scripts and script hosts
        "bat", "cmd", "ps1", "psm1", "psd1", "ps1xml", "psc1", "pssc", "vb", "vbs", "vbe", "js", "jse",
        "ws", "wsf", "wsc", "wsh", "sct", "hta", "msh", "msh1", "msh2", "mshxml", "msh1xml",
        "msh2xml", "reg", "inf", "ins", "isp", "its", "chm", "hlp", "jnlp",
        // Shortcuts and shell files that point somewhere else
        "lnk", "url", "scf", "website", "settingcontent-ms", "library-ms", "search-ms", "searchconnector-ms",
        // Containers that mount and can hide files from Mark of the Web
        "iso", "img", "vhd", "vhdx",
        // Office add-ins and macro-capable add-in formats
        "xll", "xla", "xlam", "ppa", "ppam", "wll",
        // Cross-platform and Unix scripts and packages (matching the Mac list)
        "jar", "py", "pyw", "pyc", "rb", "pl", "sh", "zsh", "bash", "csh", "ksh", "fish", "command",
        "tool", "app", "pkg", "mpkg", "dmg", "desktop", "appimage", "deb", "rpm", "run", "apk",
    };

    /// <summary>
    /// True when <paramref name="filePath"/> must be revealed in Explorer rather than opened. Fails
    /// safe: no file name, an alternate data stream, or trailing dots and spaces (which Windows drops,
    /// so "setup.exe." would launch as "setup.exe") all count as code-running.
    /// </summary>
    public static bool ShouldRevealInsteadOfOpen(string filePath)
    {
        var name = Path.GetFileName(filePath);
        if (string.IsNullOrEmpty(name)) return true;
        if (name.Contains(':')) return true;
        if (name != name.TrimEnd('.', ' ')) return true;
        var dot = name.LastIndexOf('.');
        if (dot < 0) return false;
        return CodeRunningExtensions.Contains(name[(dot + 1)..]);
    }

    /// <summary>
    /// True only for an absolute http or https link that still passes <see cref="LinkPolicy"/>: a second
    /// check right before the system browser sees it, as the Mac does before <c>NSWorkspace</c>.
    /// </summary>
    public static bool IsSafeWebLink(Uri? uri)
        => uri is { IsAbsoluteUri: true }
        && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps)
        && LinkPolicy.Validate(uri.AbsoluteUri) is not null;
}
