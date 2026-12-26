using System.IO.Compression;
using System.Security.Cryptography;
using Flickit.Install;

namespace Flickit.Core.Tests;

static class InstallTests
{
    static MemoryStream Zip(params (string Name, string Content)[] entries)
    {
        var stream = new MemoryStream();
        using (var archive = new ZipArchive(stream, ZipArchiveMode.Create, leaveOpen: true))
        {
            foreach (var (name, content) in entries)
            {
                using var writer = new StreamWriter(archive.CreateEntry(name).Open());
                writer.Write(content);
            }
        }
        stream.Position = 0;
        return stream;
    }

    static string TempFolder() => Path.Combine(Path.GetTempPath(), "flickit-install-" + Guid.NewGuid().ToString("N"));

    static void Throws(Action action, string what)
    {
        try { action(); }
        catch (InstallException) { return; }
        throw new AssertionException($"{what}: expected InstallException");
    }

    [Test]
    public static void UnpacksAGoodPayload()
    {
        var target = TempFolder();
        try
        {
            var bytes = Payload.ExtractTo(Zip(("Flickit.App.exe", "app"), ("Assets/Flickit.ico", "icon"), ("Assets/", "")), target);
            Assert.Equal(7L, bytes, "bytes written");
            Assert.Equal("app", File.ReadAllText(Path.Combine(target, "Flickit.App.exe")), "exe");
            Assert.Equal("icon", File.ReadAllText(Path.Combine(target, "Assets", "Flickit.ico")), "icon");
        }
        finally { FolderSwap.DeleteIfPresent(target); }
    }

    [Test]
    public static void RefusesUnsafeEntryNames()
    {
        string[] bad =
        [
            "../evil.exe", "a/../../evil.exe", "/abs.exe", "\\abs.exe", "C:/x.exe", "C:\\x.exe", "a/./b", "a//b",
            "file.txt:stream", "CON", "aux.txt", "com1.log", "LPT9", "trail.", "trail ", "a\u0001b", "q?.txt", "",
        ];
        foreach (var name in bad)
        {
            Assert.True(Payload.SafeRelativePath(name) is null, $"refused: {name}");
        }
        Assert.True(Payload.SafeRelativePath("Assets/Flickit.ico") is not null, "plain path accepted");
        Assert.True(Payload.SafeRelativePath("console.dll") is not null, "CON prefix in a longer name is fine");
    }

    [Test]
    public static void TraversalPayloadWritesNothing()
    {
        var parent = TempFolder();
        var target = Path.Combine(parent, "app");
        Directory.CreateDirectory(parent);
        try
        {
            Throws(() => Payload.ExtractTo(Zip(("ok.txt", "1"), ("../outside.txt", "2")), target), "traversal");
            Assert.True(!File.Exists(Path.Combine(parent, "outside.txt")), "nothing outside");
            Assert.True(!Directory.Exists(target), "half-unpacked folder removed");
        }
        finally { FolderSwap.DeleteIfPresent(parent); }
    }

    [Test]
    public static void RefusesDuplicatesAndExistingTarget()
    {
        var target = TempFolder();
        try
        {
            Throws(() => Payload.ExtractTo(Zip(("a.txt", "1"), ("A.TXT", "2")), target), "case-insensitive duplicate");
            Directory.CreateDirectory(target);
            Throws(() => Payload.ExtractTo(Zip(("a.txt", "1")), target), "existing target");
        }
        finally { FolderSwap.DeleteIfPresent(target); }
    }

    [Test]
    public static void RefusesDamagedPayloads()
    {
        var target = TempFolder();
        var good = Zip(("a.txt", "hello"));
        var truncated = new MemoryStream(good.ToArray()[..(int)(good.Length / 2)]);
        Throws(() => Payload.ExtractTo(truncated, target), "truncated zip");
        Throws(() => Payload.ExtractTo(new MemoryStream([1, 2, 3, 4]), target), "not a zip");
        Throws(() => Payload.ExtractTo(Zip(), target), "empty zip");
        Assert.True(!Directory.Exists(target), "nothing left behind");
    }

    [Test]
    public static void ChecksTheSha256()
    {
        var payload = Zip(("a.txt", "hello"));
        var hash = Convert.ToHexStringLower(SHA256.HashData(payload.ToArray()));
        Payload.VerifySha256(payload, hash);
        Payload.VerifySha256(payload, hash.ToUpperInvariant());
        Assert.Equal(0L, payload.Position, "rewound for the unzip");
        Throws(() => Payload.VerifySha256(payload, new string('0', 64)), "wrong hash");
        Throws(() => Payload.VerifySha256(payload, "abc"), "short hash");
        Throws(() => Payload.VerifySha256(payload, new string('z', 64)), "not hex");
    }

    [Test]
    public static void SwapReplacesAndKeepsTheOldOnFailure()
    {
        var parent = TempFolder();
        var installed = Path.Combine(parent, "Flick-it");
        var staged = installed + ".new";
        try
        {
            Directory.CreateDirectory(installed);
            File.WriteAllText(Path.Combine(installed, "v"), "1");
            Directory.CreateDirectory(staged);
            File.WriteAllText(Path.Combine(staged, "v"), "2");
            FolderSwap.Replace(staged, installed);
            Assert.Equal("2", File.ReadAllText(Path.Combine(installed, "v")), "new version in place");
            Assert.True(!Directory.Exists(staged) && !Directory.Exists(installed + ".old"), "no leftovers");

            var threw = false;
            try { FolderSwap.Replace(Path.Combine(parent, "missing"), installed); }
            catch (DirectoryNotFoundException) { threw = true; }
            Assert.True(threw, "missing staged folder fails");
            Assert.Equal("2", File.ReadAllText(Path.Combine(installed, "v")), "old version restored");
        }
        finally { FolderSwap.DeleteIfPresent(parent); }
    }

    [Test]
    public static void ExtractRefusesTrickyNames()
    {
        foreach (var name in new[] { "..\\evil.exe", "a\\..\\..\\evil.exe", "C:\\evil.exe", "/etc/evil", "ok.txt:hidden", "CON .txt", "COM\u00b9" })
        {
            var parent = TempFolder();
            var target = Path.Combine(parent, "app");
            Directory.CreateDirectory(parent);
            try
            {
                Throws(() => Payload.ExtractTo(Zip(("fine.txt", "1"), (name, "2")), target), $"entry {name}");
                Assert.True(!Directory.Exists(target), $"nothing left for {name}");
                Assert.Equal(0, Directory.GetFileSystemEntries(parent, "*", SearchOption.AllDirectories).Length, $"nothing written for {name}");
            }
            finally { FolderSwap.DeleteIfPresent(parent); }
        }
    }

    [Test]
    public static void EnforcesTheCaps()
    {
        var target = TempFolder();
        Throws(() => Payload.ExtractTo(Zip(("a", "1"), ("b", "2"), ("c", "3")), target, maxEntries: 2), "too many entries");
        // Counted from inflated bytes: 1,000 zeros compress to a few bytes.
        Throws(() => Payload.ExtractTo(Zip(("big", new string('0', 1000))), target, maxTotalBytes: 999), "too large once inflated");
        Assert.True(!Directory.Exists(target), "nothing left behind");
        try
        {
            Assert.Equal(1000L, Payload.ExtractTo(Zip(("big", new string('0', 1000))), target, maxTotalBytes: 1000), "exactly at the cap");
        }
        finally { FolderSwap.DeleteIfPresent(target); }
    }

    [Test]
    public static void SwapClearsAStaleOldFolder()
    {
        var parent = TempFolder();
        var installed = Path.Combine(parent, "Flick-it");
        try
        {
            Directory.CreateDirectory(installed + ".old");
            File.WriteAllText(Path.Combine(installed + ".old", "stale"), "x");
            Directory.CreateDirectory(installed);
            Directory.CreateDirectory(installed + ".new");
            File.WriteAllText(Path.Combine(installed + ".new", "v"), "2");
            FolderSwap.Replace(installed + ".new", installed);
            Assert.Equal("2", File.ReadAllText(Path.Combine(installed, "v")), "new version in place");
            Assert.True(!Directory.Exists(installed + ".old"), "stale folder gone");
        }
        finally { FolderSwap.DeleteIfPresent(parent); }
    }

    [Test]
    public static void LayoutRefusesRelativeRoots()
    {
        foreach (var (local, roaming) in new[] { ("", @"C:\R"), (@"C:\L", ""), ("AppData", @"C:\R"), (@"C:\L", @"..\R") })
        {
            Throws(() => _ = new InstallLayout(local, roaming), $"refused: '{local}', '{roaming}'");
        }
    }

    [Test]
    public static void LayoutIsPerUser()
    {
        var layout = new InstallLayout(@"C:\Users\A\AppData\Local", @"C:\Users\A\AppData\Roaming");
        Assert.True(layout.InstallFolder.StartsWith(layout.LocalAppData), "install under LocalAppData");
        Assert.True(layout.UninstallCommand.StartsWith('"') && layout.UninstallCommand.EndsWith("\" --uninstall"), "quoted uninstall command");
    }
}
