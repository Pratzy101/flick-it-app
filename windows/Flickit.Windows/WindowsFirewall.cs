using System.Collections;
using System.Runtime.Versioning;
using Flickit.Core;

namespace Flickit.Windows;

/// <summary>
/// Windows Firewall through its own COM API (<c>HNetCfg.FwPolicy2</c>, D50): no netsh, no strings
/// passed to a shell. Reading needs no admin; <see cref="Allow"/> and <see cref="RemoveOurs"/> do,
/// and run only in Setup's elevated step.
/// </summary>
[SupportedOSPlatform("windows")]
public static class WindowsFirewall
{
    static dynamic Policy()
    {
        var type = Type.GetTypeFromProgID("HNetCfg.FwPolicy2", throwOnError: true)!;
        return Activator.CreateInstance(type)!;
    }

    /// <summary>Every readable rule, inbound and outbound, in the subset <see cref="FirewallRule"/> holds.</summary>
    public static IReadOnlyList<FirewallRule> ReadRules() => ReadFrom((IEnumerable)Policy().Rules);

    /// <summary>The profiles in force now (a mask of Domain 1, Private 2, Public 4).</summary>
    public static int ActiveProfiles() => (int)Policy().CurrentProfileTypes;

    public static FirewallState Check(string appPath) => FirewallPlan.Evaluate(ReadRules(), appPath, ActiveProfiles());

    public static bool HealthyOnEveryProfile(string appPath) => FirewallPlan.HealthyOnEveryProfile(ReadRules().ToList(), appPath);

    /// <summary>
    /// Admin only. Replaces Flick-it's rules with fresh ones for <paramref name="appPath"/>, and
    /// removes inbound block rules for exactly that program (Windows adds them when its own prompt is
    /// cancelled, and they win over any allow rule). Rules for other programs are never touched.
    /// Throws if the result isn't exactly our two rules.
    /// </summary>
    public static void Allow(string appPath)
    {
        var rules = Policy().Rules;
        foreach (var name in Names((IEnumerable)rules, r => IsOurs(r) || FirewallPlan.IsBlockRuleFor(r, appPath)))
        {
            rules.Remove(name);
        }
        var specs = FirewallPlan.RulesFor(appPath);
        foreach (var spec in specs)
        {
            var type = Type.GetTypeFromProgID("HNetCfg.FWRule", throwOnError: true)!;
            dynamic rule = Activator.CreateInstance(type)!;
            rule.Name = spec.Name;
            rule.Description = "Lets paired phones on your local network reach Flick-it. Added by Flick-it Setup.";
            rule.Grouping = spec.Grouping;
            if (spec.ApplicationName is { } app) rule.ApplicationName = app;
            rule.Protocol = spec.Protocol; // must be set before ports
            if (spec.LocalPorts is { } ports and not "*") rule.LocalPorts = ports;
            rule.RemoteAddresses = spec.RemoteAddresses;
            rule.Direction = spec.Direction;
            rule.Action = spec.Action;
            rule.Profiles = spec.Profiles;
            rule.InterfaceTypes = "All";
            rule.Enabled = spec.Enabled;
            rules.Add(rule);
        }
        var ours = ReadRules().Count(IsOurs);
        if (ours != specs.Count) throw new InvalidOperationException($"expected {specs.Count} Flick-it rules, found {ours}");
    }

    /// <summary>Admin only. Removes every rule in Flick-it's group, and nothing else. Throws if any remain.</summary>
    public static int RemoveOurs()
    {
        var rules = Policy().Rules;
        var names = Names((IEnumerable)rules, IsOurs);
        foreach (var name in names) rules.Remove(name);
        var left = ReadRules().Count(IsOurs);
        if (left > 0) throw new InvalidOperationException($"{left} Flick-it rule(s) share a name with other rules and were left");
        return names.Count;
    }

    static bool IsOurs(FirewallRule rule) => string.Equals(rule.Grouping, FirewallPlan.Group, StringComparison.Ordinal);

    /// <summary>Names of matching rules. <c>Rules.Remove(name)</c> removes every rule with that name, so
    /// a name shared with a rule that doesn't match is left alone.</summary>
    static List<string> Names(IEnumerable rules, Func<FirewallRule, bool> match)
    {
        var all = ReadFrom(rules);
        return all.Where(match).Select(r => r.Name).Distinct(StringComparer.OrdinalIgnoreCase)
            .Where(name => all.Where(r => string.Equals(r.Name, name, StringComparison.OrdinalIgnoreCase)).All(match))
            .ToList();
    }

    /// <summary>A rule that can't be read (a broken third-party rule, say) is skipped, not fatal.</summary>
    static List<FirewallRule> ReadFrom(IEnumerable rules)
    {
        var list = new List<FirewallRule>();
        foreach (dynamic rule in rules)
        {
            try
            {
                list.Add(new FirewallRule((string)(rule.Name ?? ""), (string?)rule.Grouping, (string?)rule.ApplicationName,
                    (int)rule.Protocol, (string?)rule.LocalPorts, (string?)rule.RemoteAddresses, (bool)rule.Enabled,
                    (int)rule.Direction, (int)rule.Action, (int)rule.Profiles));
            }
            catch (Exception)
            {
                // skipped
            }
        }
        return list;
    }
}

/// <summary>The connected network's name and category, from the Network List Manager (COM).</summary>
[SupportedOSPlatform("windows")]
public static class WindowsNetwork
{
    const int ConnectedNetworks = 1; // NLM_ENUM_NETWORK_CONNECTED
    static readonly Guid NetworkListManager = new("DCB00C01-570F-4A9B-8D69-199FDBA5723B");

    /// <summary>The first connected network, or (null, Unknown) when there is none.</summary>
    public static (string? Name, NetworkCategory Category) Current()
    {
        dynamic manager = Activator.CreateInstance(Type.GetTypeFromCLSID(NetworkListManager, throwOnError: true)!)!;
        foreach (dynamic network in (IEnumerable)manager.GetNetworks(ConnectedNetworks))
        {
            var category = (int)network.GetCategory() switch
            {
                0 => NetworkCategory.Public,
                1 => NetworkCategory.Private,
                2 => NetworkCategory.Domain,
                _ => NetworkCategory.Unknown,
            };
            return ((string?)network.GetName(), category);
        }
        return (null, NetworkCategory.Unknown);
    }
}
