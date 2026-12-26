namespace Flickit.Core.Tests;

static class StartupCommandTests
{
    const string Exe = @"C:\Users\A B\AppData\Local\Programs\Flick-it\Flickit.App.exe";

    [Test]
    public static void RoundTrips()
    {
        var command = StartupCommand.For(Exe);
        Assert.Equal($"\"{Exe}\" --startup", command, "command");
        Assert.Equal(Exe, StartupCommand.ExecutableOf(command), "executable");
        Assert.True(StartupCommand.PointsTo(command, Exe.ToUpperInvariant()), "case-insensitive match");
    }

    [Test]
    public static void RejectsOtherShapes()
    {
        string?[] bad =
        [
            null, "", "   ", "\"\" --startup", $"{Exe} --startup", $"\"{Exe}\"", $"\"{Exe}\" --startup --other",
            $"\"{Exe}\" --startup & calc.exe", $"\"{Exe}", "\"x\" --STARTUPX",
        ];
        foreach (var command in bad)
        {
            Assert.True(StartupCommand.ExecutableOf(command) is null, $"rejected: {command ?? "null"}");
        }
    }

    [Test]
    public static void DoesNotPointElsewhere()
    {
        var other = StartupCommand.For(@"D:\Old\Flickit.App.exe");
        Assert.True(!StartupCommand.PointsTo(other, Exe), "another copy's entry is not ours");
    }

    [Test]
    public static void RefusesUnusablePaths()
    {
        foreach (var path in new[] { "", " ", "C:\\a\"b.exe" })
        {
            var threw = false;
            try { StartupCommand.For(path); } catch (ArgumentException) { threw = true; }
            Assert.True(threw, $"refused: {path}");
        }
    }

    [Test]
    public static void SpotsTheFlag()
    {
        Assert.True(StartupCommand.IsStartupLaunch(["app.exe", "--startup"]), "flag present");
        Assert.True(!StartupCommand.IsStartupLaunch(["app.exe"]), "no flag");
    }
}
