using System.Security.Cryptography;

namespace Flickit.Core.Tests;

/// <summary>Partials, resume, digests, saving under unique names, and key stores that fail closed.</summary>
static class StorageTests
{
    sealed class TempFolder : IDisposable
    {
        public string Path { get; } = Directory.CreateTempSubdirectory("flickit-tests-").FullName;
        public string this[string name] => System.IO.Path.Combine(Path, name);
        public void Dispose() => Directory.Delete(Path, recursive: true);
    }

    static string Digest(byte[] data) => Convert.ToHexStringLower(SHA256.HashData(data));

    [Test]
    public static void ChunksAppendInOrderAndVerify()
    {
        using var temp = new TempFolder();
        var content = RandomNumberGenerator.GetBytes(10_000);
        using var file = new IncomingFile(temp["a.part"], content.Length, Digest(content));
        file.Append(0, content.AsSpan(0, 4_000));
        Assert.Throws<ProtocolViolationException>(() => file.Append(0, content.AsSpan(0, 10)), "overlap");
        Assert.Throws<ProtocolViolationException>(() => file.Append(5_000, content.AsSpan(5_000, 10)), "gap");
        Assert.Throws<ProtocolViolationException>(() => file.Append(4_000, []), "empty chunk");
        Assert.Throws<ProtocolViolationException>(() => file.Append(4_000, new byte[6_001]), "past the offered size");
        file.Append(4_000, content.AsSpan(4_000));
        Assert.True(file.Verify(), "digest matches");
        Assert.Bytes(content, File.ReadAllBytes(temp["a.part"]), "bytes on disk");
    }

    [Test]
    public static void AWrongDigestFailsVerification()
    {
        using var temp = new TempFolder();
        var content = RandomNumberGenerator.GetBytes(100);
        using var file = new IncomingFile(temp["a.part"], content.Length, new string('0', 64));
        file.Append(0, content);
        Assert.True(!file.Verify(), "digest mismatch");
        file.Discard();
        Assert.True(!File.Exists(temp["a.part"]), "partial deleted");
    }

    [Test]
    public static void APartialResumesWithItsDigestState()
    {
        using var temp = new TempFolder();
        var content = RandomNumberGenerator.GetBytes(3_000_000);
        using (var first = new IncomingFile(temp["a.part"], content.Length, Digest(content)))
        {
            first.Append(0, content.AsSpan(0, 1_234_567));
        }
        using var second = new IncomingFile(temp["a.part"], content.Length, Digest(content));
        Assert.Equal(1_234_567L, second.Written, "resumes at the partial's length");
        second.Append(1_234_567, content.AsSpan(1_234_567));
        Assert.True(second.Verify(), "digest covers the resumed prefix");
    }

    [Test]
    public static void APartialLongerThanTheOfferStartsOver()
    {
        using var temp = new TempFolder();
        File.WriteAllBytes(temp["a.part"], new byte[500]);
        using var file = new IncomingFile(temp["a.part"], 100, new string('0', 64));
        Assert.Equal(0L, file.Written, "started over");
    }

    [Test]
    public static void SavedFilesGetUniqueSanitizedNames()
    {
        using var temp = new TempFolder();
        var storage = new ReceivedStorage(temp["Received"], temp["Partials"]);
        string Save(string name)
        {
            var partial = storage.PartialPath(new string('a', 64), 1);
            Directory.CreateDirectory(storage.Partials);
            File.WriteAllText(partial, "x");
            return Path.GetFileName(storage.Finalize(partial, name));
        }
        Assert.Equal("photo.heic", Save("photo.heic"), "first");
        Assert.Equal("photo 2.heic", Save("photo.heic"), "second");
        Assert.Equal("passwd", Save("../../etc/passwd"), "traversal");
        Assert.Equal(3, Directory.GetFiles(storage.Folder).Length, "all in the received folder");
        Assert.True(Directory.GetFiles(storage.Partials).Length == 0, "partials moved, not copied");
    }

    [Test]
    public static void TrustedPeersPersistPrivately()
    {
        using var temp = new TempFolder();
        var key = RandomNumberGenerator.GetBytes(32);
        new FileTrustStore(temp["peers.json"]).Add(new TrustedPeer("Phone", key, DateTimeOffset.UtcNow));
        var reopened = new FileTrustStore(temp["peers.json"]);
        Assert.Equal("Phone", reopened.Find(key)?.Name, "found after reopening");
        Assert.True(reopened.Find(new byte[32]) is null, "unknown key");
        if (OperatingSystem.IsWindows())
        {
            var raw = File.ReadAllText(temp["peers.json"]);
            Assert.True(!raw.Contains("Phone", StringComparison.Ordinal), "Windows trust file is DPAPI-encrypted");
        }
        else
        {
            Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(temp["peers.json"]), "mode 0600");
        }
        reopened.Add(new TrustedPeer("Phone renamed", key, DateTimeOffset.UtcNow));
        Assert.Equal(1, reopened.Peers().Count, "same key replaces, never adds");
        Assert.True(reopened.Remove(key) && reopened.Peers().Count == 0, "removed");
    }

    [Test]
    public static void AnUnreadableTrustListFailsClosedAndIsKept()
    {
        using var temp = new TempFolder();
        File.WriteAllText(temp["peers.json"], "{ not json");
        var store = new FileTrustStore(temp["peers.json"]);
        Assert.Throws<InvalidDataException>(() => store.Find(new byte[32]), "lookup");
        Assert.Throws<InvalidDataException>(() => store.Add(new TrustedPeer("x", new byte[32], DateTimeOffset.UtcNow)), "add");
        Assert.Equal("{ not json", File.ReadAllText(temp["peers.json"]), "left as it was");
    }

    [Test]
    public static void TheIdentityKeyIsStableAndNeverSilentlyReplaced()
    {
        using var temp = new TempFolder();
        using var first = new FileIdentityStore(temp["identity.key"]).LoadOrCreate();
        using var again = new FileIdentityStore(temp["identity.key"]).LoadOrCreate();
        Assert.Bytes(first.ExportPublicKey(), again.ExportPublicKey(), "same key");
        if (OperatingSystem.IsWindows())
        {
            Assert.True(new FileInfo(temp["identity.key"]).Length > HandshakeCrypto.KeyLength, "Windows identity key is DPAPI-wrapped");
        }
        File.WriteAllBytes(temp["identity.key"], new byte[31]);
        Assert.Throws<InvalidDataException>(() => new FileIdentityStore(temp["identity.key"]).LoadOrCreate().Dispose(), "corrupt key");
        Assert.Equal(31L, new FileInfo(temp["identity.key"]).Length, "corrupt key left as it was");
    }
}
