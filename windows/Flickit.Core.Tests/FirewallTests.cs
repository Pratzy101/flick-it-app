namespace Flickit.Core.Tests;

static class FirewallTests
{
    const string App = @"C:\Users\A B\AppData\Local\Programs\Flick-it\Flickit.App.exe";
    const int Public = FirewallPlan.ProfilePublic;
    const int Private = FirewallPlan.ProfilePrivate;

    static FirewallRule Allow(string? app, int protocol, string ports, int profiles = FirewallPlan.ProfileAll, string remote = "LocalSubnet", bool enabled = true, string? group = null)
        => new("r", group, app, protocol, ports, remote, enabled, FirewallPlan.DirectionInbound, FirewallPlan.ActionAllow, profiles);

    static FirewallRule Block(string app, int profiles = FirewallPlan.ProfilePublic)
        => new("b", null, app, FirewallPlan.ProtocolTcp, "*", "*", true, FirewallPlan.DirectionInbound, FirewallPlan.ActionBlock, profiles);

    [Test]
    public static void OurOwnRulesAreHealthyOnEveryProfile()
    {
        var rules = FirewallPlan.RulesFor(App);
        Assert.Equal(2, rules.Count, "rule count");
        foreach (var profile in new[] { Public, Private, FirewallPlan.ProfileDomain })
        {
            var state = FirewallPlan.Evaluate(rules, App, profile);
            Assert.True(state.Healthy, $"healthy on profile {profile}");
            Assert.Equal(2, state.OurRules, "ours counted");
        }
        Assert.True(rules.All(r => r.RemoteAddresses == "LocalSubnet" && r.Grouping == "Flick-it"), "local subnet, our group");
    }

    [Test]
    public static void NoRulesMeansNotFoundAndNotConnectable()
    {
        var state = FirewallPlan.Evaluate([], App, Public);
        Assert.True(!state.AppAllowed && !state.DiscoveryAllowed && !state.Healthy, "nothing allowed");
    }

    [Test]
    public static void PrivateOnlyRulesFailWhenWindowsSwitchesToPublic()
    {
        var rules = new[] { Allow(App, FirewallPlan.ProtocolTcp, "*", Private), Allow(null, FirewallPlan.ProtocolUdp, "5353", Private) };
        Assert.True(FirewallPlan.Evaluate(rules, App, Private).Healthy, "private");
        Assert.True(!FirewallPlan.Evaluate(rules, App, Public).Healthy, "public (the field failure, PROGRESS 37)");
        Assert.True(!FirewallPlan.HealthyOnEveryProfile(rules, App), "Setup still adds ours");
        Assert.True(FirewallPlan.HealthyOnEveryProfile(FirewallPlan.RulesFor(App).ToList(), App), "ours cover every profile");
    }

    [Test]
    public static void BlockRuleForTheAppWins()
    {
        var rules = FirewallPlan.RulesFor(App).Append(Block(App)).ToArray();
        var state = FirewallPlan.Evaluate(rules, App, Public);
        Assert.True(state.AppBlocked && !state.AppAllowed && !state.Healthy, "blocked");
        Assert.True(FirewallPlan.Evaluate(rules, App, Private).Healthy, "block on Public only");
        Assert.True(FirewallPlan.IsBlockRuleFor(Block(App.ToUpperInvariant()), App), "fix removes it, any case");
        Assert.True(!FirewallPlan.IsBlockRuleFor(Block(@"C:\Other\Flickit.App.exe"), App), "never another program's");
    }

    [Test]
    public static void OwnersHandRulesCount()
    {
        // PROGRESS 37: any protocol, local subnet, every profile, made in PowerShell without our group.
        var rules = new[]
        {
            Allow(App, FirewallPlan.ProtocolAny, "*", group: ""),
            Allow(null, FirewallPlan.ProtocolUdp, "5353", group: ""),
        };
        var state = FirewallPlan.Evaluate(rules, App, Public);
        Assert.True(state.Healthy, "healthy");
        Assert.Equal(0, state.OurRules, "none of ours");
    }

    [Test]
    public static void RulesThatDoNotApplyAreIgnored()
    {
        FirewallRule[] cases =
        [
            Allow(App, FirewallPlan.ProtocolTcp, "*", enabled: false),
            Allow(@"C:\Elsewhere\Flickit.App.exe", FirewallPlan.ProtocolTcp, "*"),
            Allow(App, FirewallPlan.ProtocolUdp, "*"),
            Allow(App, FirewallPlan.ProtocolTcp, "80"),
            Allow(App, FirewallPlan.ProtocolTcp, "*", remote: "192.0.2.7"),
            Allow(App, FirewallPlan.ProtocolTcp, "*") with { Direction = 2 },
        ];
        foreach (var rule in cases)
        {
            Assert.True(!FirewallPlan.Evaluate([rule], App, Public).AppAllowed, $"ignored: {rule}");
        }
    }

    [Test]
    public static void DiscoveryAcceptsSystemRulesAndPortRanges()
    {
        string?[] apps = [null, "", "*", "System", @"%SystemRoot%\system32\svchost.exe"];
        foreach (var app in apps)
        {
            Assert.True(FirewallPlan.Evaluate([Allow(app, FirewallPlan.ProtocolUdp, "5353")], App, Public).DiscoveryAllowed, $"app {app ?? "null"}");
        }
        Assert.True(FirewallPlan.Evaluate([Allow(null, FirewallPlan.ProtocolAny, "5000-6000")], App, Public).DiscoveryAllowed, "range");
        Assert.True(FirewallPlan.Evaluate([Allow(null, FirewallPlan.ProtocolUdp, "53, 5353")], App, Public).DiscoveryAllowed, "list");
        Assert.True(!FirewallPlan.Evaluate([Allow(null, FirewallPlan.ProtocolUdp, "5354")], App, Public).DiscoveryAllowed, "other port");
        Assert.True(!FirewallPlan.Evaluate([Allow(@"C:\x\other.exe", FirewallPlan.ProtocolUdp, "5353")], App, Public).DiscoveryAllowed, "another program");
        Assert.True(!FirewallPlan.Evaluate([Allow(null, FirewallPlan.ProtocolUdp, "abc-")], App, Public).DiscoveryAllowed, "malformed ports");
    }

    [Test]
    public static void CommandLineIsExact()
    {
        Assert.Equal(FirewallCommand.None, FirewallCommandLine.Parse([]), "none");
        Assert.Equal(FirewallCommand.None, FirewallCommandLine.Parse(["--uninstall"]), "other flag");
        Assert.Equal(FirewallCommand.Add, FirewallCommandLine.Parse(["--firewall", "add"]), "add");
        Assert.Equal(FirewallCommand.Remove, FirewallCommandLine.Parse(["--FIREWALL", "Remove"]), "remove");
        string[][] bad =
        [
            ["--firewall"], ["--firewall", "add", @"C:\evil.exe"], ["x", "--firewall", "add"],
            ["--firewall", "delete"], ["--firewall", ""], ["--uninstall", "--firewall"],
        ];
        foreach (var args in bad)
        {
            Assert.Equal(FirewallCommand.Invalid, FirewallCommandLine.Parse(args), string.Join(' ', args));
        }
        Assert.Equal(FirewallCommand.Add, FirewallCommandLine.Parse(FirewallCommandLine.Arguments(FirewallCommand.Add).Split(' ')), "round trip");
    }

    [Test]
    public static void HealthLinesAndWarnings()
    {
        var good = FirewallPlan.Evaluate(FirewallPlan.RulesFor(App), App, Public);
        var healthy = ReceiverHealth.From(new("NIFTY 3", NetworkCategory.Public, good, 8765));
        Assert.True(healthy.Healthy && !healthy.CanFixFirewall, "healthy");
        Assert.Equal("Network: NIFTY 3 (Public)", healthy.Lines[0], "network line");
        Assert.Equal("Listening on port 8765", healthy.Lines[1], "port line");

        var none = ReceiverHealth.From(new("NIFTY 3", NetworkCategory.Public, FirewallPlan.Evaluate([], App, Public), 8765));
        Assert.True(none.CanFixFirewall && none.Warning!.Contains("can't find"), "not found");

        var found = new FirewallState(AppAllowed: false, AppBlocked: true, DiscoveryAllowed: true, OurRules: 2);
        var blocked = ReceiverHealth.From(new("Home", NetworkCategory.Private, found, 8765));
        Assert.True(blocked.CanFixFirewall && blocked.Warning!.Contains("can't connect"), "found, can't connect");
        Assert.Equal("Firewall: Flick-it blocked", blocked.Lines[2], "blocked line");

        Assert.True(!ReceiverHealth.From(new("Home", NetworkCategory.Private, null, 8765)).CanFixFirewall, "unreadable: no fix offered");
        Assert.True(ReceiverHealth.From(new(null, NetworkCategory.Unknown, good, 8765)).Warning!.Contains("Not on a network"), "offline");
        Assert.True(ReceiverHealth.From(new("Home", NetworkCategory.Private, good, null)).Warning!.Contains("isn't receiving"), "not listening");
    }

    [Test]
    public static void NetworkNamesAreSanitized()
    {
        Assert.Equal("ab", ReceiverHealth.Display("a\r\n\tb"), "control characters");
        Assert.Equal("Tom  Jerry", ReceiverHealth.Display("Tom & Jerry"), "menu mnemonic");
        Assert.Equal("unnamed", ReceiverHealth.Display("  \u0007 "), "empty");
        var longName = ReceiverHealth.Display(new string('x', 200));
        Assert.Equal(ReceiverHealth.MaxNameLength, longName.Length, "capped");
        Assert.True(longName.EndsWith('…'), "ellipsis");
    }
}

static class FirewallMoreTests
{
    const string App = @"C:\Users\A B\AppData\Local\Programs\Flick-it\Flickit.App.exe";

    [Test]
    public static void EveryActiveProfileMustPass()
    {
        // A VPN (Domain) plus Public Wi-Fi: Private/Domain-only rules must not read as healthy.
        var rules = FirewallPlan.RulesFor(App).Select(r => r with { Profiles = FirewallPlan.ProfileDomain | FirewallPlan.ProfilePrivate }).ToList();
        var mixed = FirewallPlan.ProfileDomain | FirewallPlan.ProfilePublic;
        Assert.True(!FirewallPlan.Evaluate(rules, App, mixed).Healthy, "public leg fails");
        Assert.True(FirewallPlan.Evaluate(FirewallPlan.RulesFor(App), App, mixed).Healthy, "ours pass both");
    }

    [Test]
    public static void ManualCommandsQuoteThePath()
    {
        var path = @"C:\Users\O'Brien\$(calc)\`x\Flickit.App.exe";
        var text = FirewallPlan.ManualCommands(path);
        Assert.True(text.Contains(@"-Program 'C:\Users\O''Brien\$(calc)\`x\Flickit.App.exe'"), "single-quoted, quote doubled");
        Assert.True(!text.Contains('"'), "no double quotes");
        Assert.True(text.StartsWith("Remove-NetFirewallRule -Group 'Flick-it'"), "removes earlier copies first");
        Assert.Equal(3, text.Split('\n').Length, "three lines");
        Assert.True(FirewallPlan.ManualCommands("C:\\O\u2019Brien\\a.exe").Contains("O\u2019\u2019Brien"), "typographic quote doubled");
    }
}
