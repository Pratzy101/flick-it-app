namespace Flickit.Install;

/// <summary>Where a per-user install puts things (D49). No admin rights: everything is under the user's profile.</summary>
public sealed record InstallLayout
{
    public string LocalAppData { get; }
    public string RoamingAppData { get; }

    /// <summary>Both roots must be absolute: a relative one would make every path below relative to
    /// wherever Setup runs (Downloads, say), and uninstall would delete the wrong folder.</summary>
    public InstallLayout(string localAppData, string roamingAppData)
    {
        if (!IsAbsolute(localAppData) || !IsAbsolute(roamingAppData))
        {
            throw new InstallException("Windows didn't report your AppData folders, so Setup can't tell where to install.");
        }
        LocalAppData = localAppData;
        RoamingAppData = roamingAppData;
    }

    static bool IsAbsolute(string path)
        => !string.IsNullOrWhiteSpace(path) && Path.IsPathFullyQualified(path)
           || (path.Length > 3 && char.IsAsciiLetter(path[0]) && path[1] == ':' && path[2] == '\\');

    public const string AppName = "Flick-it";
    public const string AppExe = "Flickit.App.exe";
    /// <summary>Setup's own copy in the install folder: what Settings › Apps › Uninstall runs.</summary>
    public const string SetupCopy = "Flick-it Setup.exe";

    public string InstallFolder => Path.Combine(LocalAppData, "Programs", AppName);
    /// <summary>Next to the install folder, so the final rename stays on one volume.</summary>
    public string StagingFolder => InstallFolder + ".new";
    public string AppPath => Path.Combine(InstallFolder, AppExe);
    public string SetupCopyPath => Path.Combine(InstallFolder, SetupCopy);
    public string StartMenuShortcut => Path.Combine(RoamingAppData, "Microsoft", "Windows", "Start Menu", "Programs", AppName + ".lnk");
    /// <summary>Keys, pairings, settings and the log. Kept on uninstall unless the owner asks.</summary>
    public string DataFolder => Path.Combine(LocalAppData, AppName);

    /// <summary>The command Windows runs for Uninstall; the path is quoted because it has a space.</summary>
    public string UninstallCommand => $"\"{SetupCopyPath}\" --uninstall";
}
