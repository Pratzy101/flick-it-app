namespace Flickit.Core;

public enum NetworkCategory { Unknown, Public, Private, Domain }

/// <summary>What the tray reads when its menu opens (Round 2 A3). Null firewall means it couldn't be read.</summary>
public sealed record HealthInput(
    string? NetworkName,
    NetworkCategory Category,
    FirewallState? Firewall,
    int? ListeningPort);

/// <summary>
/// Turns <see cref="HealthInput"/> into the tray's status lines and, when something is wrong, one
/// warning and whether the firewall fix applies. Network names come from Windows and may be set by
/// whoever runs the router: they are shown as text only, trimmed and length-capped.
/// </summary>
public sealed record ReceiverHealth(IReadOnlyList<string> Lines, string? Warning, bool CanFixFirewall)
{
    public const int MaxNameLength = 40;

    public bool Healthy => Warning is null;

    public static ReceiverHealth From(HealthInput input)
    {
        var lines = new List<string>
        {
            input.NetworkName is { } name
                ? $"Network: {Display(name)} ({Describe(input.Category)})"
                : "Network: not connected",
            input.ListeningPort is { } port ? $"Listening on port {port}" : "Not listening",
            input.Firewall switch
            {
                null => "Firewall: couldn't read the rules",
                { Healthy: true } => "Firewall: Flick-it allowed",
                { AppBlocked: true } => "Firewall: Flick-it blocked",
                { AppAllowed: false, DiscoveryAllowed: false } => "Firewall: no Flick-it rules",
                { AppAllowed: false } => "Firewall: connections blocked",
                _ => "Firewall: discovery blocked",
            },
        };

        string? warning = null;
        var canFix = false;
        if (input.ListeningPort is null)
        {
            warning = "Flick-it isn't receiving. Quit it and start it again.";
        }
        else if (input.NetworkName is null)
        {
            warning = "Not on a network: join the same Wi-Fi as your iPhone.";
        }
        else if (input.Firewall is { Healthy: false } firewall)
        {
            canFix = true;
            warning = firewall.DiscoveryAllowed
                ? "Your iPhone can find this PC but can't connect. Choose Fix Firewall."
                : "Your iPhone can't find this PC. Choose Fix Firewall.";
        }
        return new ReceiverHealth(lines, warning, canFix);
    }

    static string Describe(NetworkCategory category) => category switch
    {
        NetworkCategory.Public => "Public",
        NetworkCategory.Private => "Private",
        NetworkCategory.Domain => "Domain",
        _ => "unknown type",
    };

    /// <summary>Control characters dropped (a menu item is one line), whitespace trimmed, length capped.</summary>
    public static string Display(string name)
    {
        var clean = new string(name.Where(c => !char.IsControl(c) && c != '&').ToArray()).Trim();
        if (clean.Length == 0) return "unnamed";
        return clean.Length <= MaxNameLength ? clean : clean[..(MaxNameLength - 1)] + "…";
    }
}
