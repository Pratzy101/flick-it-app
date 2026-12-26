namespace Flickit.Core;

/// <summary>
/// The Windows Firewall rules Flick-it needs (Round 2 A1, D50), and how rules read back from the
/// firewall are judged. Plain data, so the rules are tested on every platform; the COM calls are in
/// <c>Flickit.Windows.WindowsFirewall</c>.
/// </summary>
public static class FirewallPlan
{
    /// <summary>Every rule Setup adds carries this group, so uninstall removes exactly ours.</summary>
    public const string Group = "Flick-it";
    public const string AppRuleName = "Flick-it (receiver)";
    public const string DiscoveryRuleName = "Flick-it (discovery)";
    /// <summary>Windows' keyword for the addresses on the PC's own subnets.</summary>
    public const string LocalSubnet = "LocalSubnet";
    public const int MdnsPort = 5353;

    public const int ProtocolTcp = 6;
    public const int ProtocolUdp = 17;
    public const int ProtocolAny = 256;
    public const int DirectionInbound = 1;
    public const int ActionBlock = 0;
    public const int ActionAllow = 1;
    public const int ProfileDomain = 1;
    public const int ProfilePrivate = 2;
    public const int ProfilePublic = 4;
    /// <summary>NET_FW_PROFILE2_ALL: what the owner's hand-made rules used (every profile, D50).</summary>
    public const int ProfileAll = 0x7FFFFFFF;

    /// <summary>The two rules, for the app at <paramref name="appPath"/>.</summary>
    public static IReadOnlyList<FirewallRule> RulesFor(string appPath) =>
    [
        new(AppRuleName, Group, appPath, ProtocolTcp, "*", LocalSubnet, Enabled: true, DirectionInbound, ActionAllow, ProfileAll),
        new(DiscoveryRuleName, Group, null, ProtocolUdp, MdnsPort.ToString(), LocalSubnet, Enabled: true, DirectionInbound, ActionAllow, ProfileAll),
    ];

    /// <summary>
    /// Judges the rules on this PC for the app at <paramref name="appPath"/> under the active
    /// profiles (a bit mask). Any allow rule counts, ours or the owner's own; an enabled block rule
    /// for the app wins over every allow rule, as it does in Windows Firewall.
    /// </summary>
    public static FirewallState Evaluate(IEnumerable<FirewallRule> rules, string appPath, int activeProfiles)
    {
        // Several profiles can be active at once (a VPN's Domain plus Public Wi-Fi): each must pass on its own.
        var list = rules as IReadOnlyCollection<FirewallRule> ?? rules.ToList();
        var bits = new[] { ProfileDomain, ProfilePrivate, ProfilePublic }.Where(p => (activeProfiles & p) != 0).ToArray();
        if (bits.Length <= 1) return EvaluateOne(list, appPath, activeProfiles);
        var each = bits.Select(p => EvaluateOne(list, appPath, p)).ToArray();
        return new FirewallState(each.All(s => s.AppAllowed), each.Any(s => s.AppBlocked), each.All(s => s.DiscoveryAllowed), each[0].OurRules);
    }

    static FirewallState EvaluateOne(IEnumerable<FirewallRule> rules, string appPath, int activeProfiles)
    {
        var appAllowed = false;
        var appBlocked = false;
        var discoveryAllowed = false;
        var ours = 0;
        foreach (var rule in rules)
        {
            if (string.Equals(rule.Grouping, Group, StringComparison.Ordinal)) ours++;
            if (!rule.Enabled || rule.Direction != DirectionInbound || (rule.Profiles & activeProfiles) == 0) continue;
            var forApp = SamePath(rule.ApplicationName, appPath);
            if (rule.Action == ActionBlock)
            {
                if (forApp && CoversProtocol(rule.Protocol, ProtocolTcp)) appBlocked = true;
                continue;
            }
            if (rule.Action != ActionAllow || !CoversRemote(rule.RemoteAddresses)) continue;
            if (forApp && CoversProtocol(rule.Protocol, ProtocolTcp) && IsAnyPort(rule.LocalPorts)) appAllowed = true;
            if (IsSystemWide(rule.ApplicationName)
                && CoversProtocol(rule.Protocol, ProtocolUdp) && CoversPort(rule.LocalPorts, MdnsPort))
            {
                discoveryAllowed = true;
            }
        }
        return new FirewallState(appAllowed && !appBlocked, appBlocked, discoveryAllowed, ours);
    }

    /// <summary>
    /// Healthy under Domain, Private and Public separately: what Setup wants, so a later switch to
    /// Public (PROGRESS 37) doesn't break discovery again.
    /// </summary>
    public static bool HealthyOnEveryProfile(IReadOnlyCollection<FirewallRule> rules, string appPath)
        => new[] { ProfileDomain, ProfilePrivate, ProfilePublic }.All(p => Evaluate(rules, appPath, p).Healthy);

    /// <summary>
    /// The rules as PowerShell lines for an admin prompt (the portable copy has no Setup). Single
    /// quotes, with any quote in the path doubled, so nothing in a folder name expands. The first
    /// line removes earlier copies, so pasting twice doesn't duplicate them.
    /// </summary>
    public static string ManualCommands(string appPath)
    {
        // PowerShell also treats the typographic single quotes as quote marks.
        static string Quote(string value)
        {
            foreach (var mark in new[] { "'", "\u2018", "\u2019", "\u201A", "\u201B" }) value = value.Replace(mark, mark + mark);
            return "'" + value + "'";
        }
        return $"Remove-NetFirewallRule -Group {Quote(Group)} -ErrorAction SilentlyContinue\n" +
               $"New-NetFirewallRule -DisplayName {Quote(AppRuleName)} -Group {Quote(Group)} -Direction Inbound " +
               $"-Program {Quote(appPath)} -Protocol TCP -RemoteAddress LocalSubnet -Action Allow -Profile Any\n" +
               $"New-NetFirewallRule -DisplayName {Quote(DiscoveryRuleName)} -Group {Quote(Group)} -Direction Inbound " +
               $"-Protocol UDP -LocalPort {MdnsPort} -RemoteAddress LocalSubnet -Action Allow -Profile Any";
    }

    /// <summary>Block rules for this app that the elevated fix removes (Windows makes them when its prompt is cancelled).</summary>
    public static bool IsBlockRuleFor(FirewallRule rule, string appPath)
        => rule.Direction == DirectionInbound && rule.Action == ActionBlock && SamePath(rule.ApplicationName, appPath);

    public static bool SamePath(string? a, string? b)
        => !string.IsNullOrWhiteSpace(a) && !string.IsNullOrWhiteSpace(b)
           && string.Equals(Normalize(a), Normalize(b), StringComparison.OrdinalIgnoreCase);

    static string Normalize(string path) => path.Trim().Replace('/', '\\');

    /// <summary>mDNS is answered by Windows' DNS Client service (svchost), not by the app.</summary>
    static bool IsSystemWide(string? application)
        => string.IsNullOrWhiteSpace(application) || application.Trim() is "*" or "System"
           || Normalize(application).EndsWith("\\svchost.exe", StringComparison.OrdinalIgnoreCase);

    static bool CoversProtocol(int ruleProtocol, int wanted) => ruleProtocol == ProtocolAny || ruleProtocol == wanted;

    static bool IsAnyPort(string? ports) => string.IsNullOrWhiteSpace(ports) || ports.Trim() == "*";

    static bool CoversPort(string? ports, int port)
    {
        if (IsAnyPort(ports)) return true;
        foreach (var part in ports!.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
        {
            var range = part.Split('-', StringSplitOptions.TrimEntries);
            if (range.Length == 1 && int.TryParse(range[0], out var single) && single == port) return true;
            if (range.Length == 2 && int.TryParse(range[0], out var low) && int.TryParse(range[1], out var high)
                && low <= port && port <= high)
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>Only "any" or the local subnet are known to reach the phone; a narrower list is not trusted to.</summary>
    static bool CoversRemote(string? addresses)
    {
        if (string.IsNullOrWhiteSpace(addresses) || addresses.Trim() == "*") return true;
        return addresses.Split(',', StringSplitOptions.TrimEntries)
            .Any(a => string.Equals(a, LocalSubnet, StringComparison.OrdinalIgnoreCase));
    }
}

/// <summary>One rule as Windows Firewall reports it (the subset Flick-it reads).</summary>
public sealed record FirewallRule(
    string Name,
    string? Grouping,
    string? ApplicationName,
    int Protocol,
    string? LocalPorts,
    string? RemoteAddresses,
    bool Enabled,
    int Direction,
    int Action,
    int Profiles);

/// <param name="AppAllowed">Connections to the app's TCP port get through under the active profiles.</param>
/// <param name="AppBlocked">An enabled block rule for the app applies (it wins over every allow rule).</param>
/// <param name="DiscoveryAllowed">Inbound mDNS (UDP 5353) gets through, so the phone can find the PC.</param>
/// <param name="OurRules">How many rules in Flick-it's group exist, on any profile.</param>
public sealed record FirewallState(bool AppAllowed, bool AppBlocked, bool DiscoveryAllowed, int OurRules)
{
    public bool Healthy => AppAllowed && DiscoveryAllowed;
}

/// <summary>
/// The elevated step's command line: exactly <c>--firewall add</c> or <c>--firewall remove</c>.
/// It never takes a path: <c>add</c> allows the Flickit.App.exe next to the running Setup, so an
/// elevated Setup can't be pointed at another program.
/// </summary>
public enum FirewallCommand { None, Add, Remove, Invalid }

public static class FirewallCommandLine
{
    public const string Flag = "--firewall";

    public static FirewallCommand Parse(IReadOnlyList<string> args)
    {
        var at = -1;
        for (var i = 0; i < args.Count; i++)
        {
            if (string.Equals(args[i], Flag, StringComparison.OrdinalIgnoreCase)) { at = i; break; }
        }
        if (at < 0) return FirewallCommand.None;
        if (args.Count != 2 || at != 0) return FirewallCommand.Invalid;
        return args[1].ToLowerInvariant() switch
        {
            "add" => FirewallCommand.Add,
            "remove" => FirewallCommand.Remove,
            _ => FirewallCommand.Invalid,
        };
    }

    public static string Arguments(FirewallCommand command) => command switch
    {
        FirewallCommand.Add => $"{Flag} add",
        FirewallCommand.Remove => $"{Flag} remove",
        _ => throw new ArgumentOutOfRangeException(nameof(command)),
    };
}
