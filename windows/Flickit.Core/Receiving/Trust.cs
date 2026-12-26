using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Flickit.Core;

/// <summary>A device this one has paired with: pinned on pairing, required for every session.</summary>
public sealed record TrustedPeer(string Name, byte[] PublicKey, DateTimeOffset PairedAt)
{
    [JsonIgnore]
    public string Fingerprint => Core.Fingerprint.Of(PublicKey);
}

public interface ITrustStore
{
    IReadOnlyList<TrustedPeer> Peers();
    TrustedPeer? Find(ReadOnlySpan<byte> publicKey);
    /// <summary>Adds a peer, replacing any entry with the same key.</summary>
    void Add(TrustedPeer peer);
    bool Remove(ReadOnlySpan<byte> publicKey);
}

/// <summary>The long-term static X25519 key of this device.</summary>
public interface IIdentityStore
{
    X25519DiffieHellman LoadOrCreate();
}

public sealed class InMemoryTrustStore : ITrustStore
{
    readonly Lock gate = new();
    readonly List<TrustedPeer> peers = [];

    public IReadOnlyList<TrustedPeer> Peers()
    {
        lock (gate) return [.. peers];
    }

    public TrustedPeer? Find(ReadOnlySpan<byte> publicKey)
    {
        lock (gate)
        {
            foreach (var peer in peers)
            {
                if (CryptographicOperations.FixedTimeEquals(peer.PublicKey, publicKey)) return peer;
            }
            return null;
        }
    }

    public void Add(TrustedPeer peer)
    {
        lock (gate)
        {
            peers.RemoveAll(p => p.PublicKey.AsSpan().SequenceEqual(peer.PublicKey));
            peers.Add(peer);
        }
    }

    public bool Remove(ReadOnlySpan<byte> publicKey)
    {
        var key = publicKey.ToArray();
        lock (gate) return peers.RemoveAll(p => p.PublicKey.AsSpan().SequenceEqual(key)) > 0;
    }
}

/// <summary>
/// Trusted peers in a JSON file, readable by the current user only (Unix mode 0600, Windows DPAPI
/// current-user encryption). A file that exists but can't be read, decrypted, or parsed is an error,
/// never an empty list, and is never overwritten: lookups fail closed.
/// </summary>
public sealed class FileTrustStore : ITrustStore
{
    readonly string path;
    readonly Lock gate = new();

    public FileTrustStore(string path)
    {
        this.path = Path.GetFullPath(path);
    }

    public IReadOnlyList<TrustedPeer> Peers()
    {
        lock (gate) return Load();
    }

    public TrustedPeer? Find(ReadOnlySpan<byte> publicKey)
    {
        List<TrustedPeer> peers;
        lock (gate) peers = Load();
        foreach (var peer in peers)
        {
            if (CryptographicOperations.FixedTimeEquals(peer.PublicKey, publicKey)) return peer;
        }
        return null;
    }

    public void Add(TrustedPeer peer)
    {
        lock (gate)
        {
            var peers = Load();
            peers.RemoveAll(p => p.PublicKey.AsSpan().SequenceEqual(peer.PublicKey));
            peers.Add(peer);
            Save(peers);
        }
    }

    public bool Remove(ReadOnlySpan<byte> publicKey)
    {
        var key = publicKey.ToArray();
        lock (gate)
        {
            var peers = Load();
            var removed = peers.RemoveAll(p => p.PublicKey.AsSpan().SequenceEqual(key)) > 0;
            if (removed) Save(peers);
            return removed;
        }
    }

    List<TrustedPeer> Load()
    {
        if (!File.Exists(path)) return [];
        try
        {
            var raw = File.ReadAllBytes(path);
            var json = OperatingSystem.IsWindows() ? FileProtection.Unprotect(raw) : raw;
            var peers = JsonSerializer.Deserialize(json, StoreJson.Default.ListTrustedPeer)
                ?? throw new InvalidDataException("empty trust list");
            if (peers.Any(p => p.PublicKey is not { Length: HandshakeCrypto.KeyLength } || p.Name is null))
            {
                throw new InvalidDataException("malformed trust list");
            }
            return peers;
        }
        catch (Exception error) when (error is JsonException or IOException or UnauthorizedAccessException or InvalidDataException or CryptographicException)
        {
            throw new InvalidDataException($"The trust list at {path} can't be read; it was left as it is.", error);
        }
    }

    void Save(List<TrustedPeer> peers)
    {
        var json = JsonSerializer.SerializeToUtf8Bytes(peers, StoreJson.Default.ListTrustedPeer);
        var payload = OperatingSystem.IsWindows() ? FileProtection.Protect(json) : json;
        FileProtection.WriteAtomically(path, payload);
    }
}

/// <summary>
/// The identity key as its raw 32 private bytes in a file readable by the current user only.
/// A file that exists but is unreadable or the wrong size is an error, never a reason to make a new key.
/// </summary>
public sealed class FileIdentityStore : IIdentityStore
{
    readonly string path;
    readonly Lock gate = new();

    public FileIdentityStore(string path)
    {
        this.path = Path.GetFullPath(path);
    }

    public X25519DiffieHellman LoadOrCreate()
    {
        lock (gate)
        {
            if (File.Exists(path))
            {
                byte[] stored;
                try
                {
                    stored = File.ReadAllBytes(path);
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                {
                    throw new InvalidDataException($"The identity key at {path} can't be read.", error);
                }
                byte[]? raw = null;
                try
                {
                    raw = OperatingSystem.IsWindows() ? FileProtection.Unprotect(stored) : stored;
                    if (raw.Length != HandshakeCrypto.KeyLength) throw new InvalidDataException($"The identity key at {path} is malformed.");
                    return X25519DiffieHellman.ImportPrivateKey(raw);
                }
                catch (CryptographicException error)
                {
                    throw new InvalidDataException($"The identity key at {path} can't be decrypted.", error);
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(stored);
                    if (raw is not null && !ReferenceEquals(raw, stored)) CryptographicOperations.ZeroMemory(raw);
                }
            }
            var key = X25519DiffieHellman.GenerateKey();
            var bytes = key.ExportPrivateKey();
            try
            {
                var payload = OperatingSystem.IsWindows() ? FileProtection.Protect(bytes) : bytes;
                FileProtection.WriteAtomically(path, payload);
            }
            finally
            {
                CryptographicOperations.ZeroMemory(bytes);
            }
            return key;
        }
    }
}

static class FileProtection
{
    const int CryptProtectUiForbidden = 0x01;

    /// <summary>Encrypts <paramref name="data"/> for the current Windows user via DPAPI (crypt32.dll).</summary>
    public static byte[] Protect(ReadOnlySpan<byte> data)
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        var inputPtr = Marshal.AllocHGlobal(data.Length);
        try
        {
            Marshal.Copy(data.ToArray(), 0, inputPtr, data.Length);
            var inputBlob = new DataBlob { Size = data.Length, Data = inputPtr };
            var outputBlob = new DataBlob();
            if (!CryptProtectData(ref inputBlob, null, nint.Zero, nint.Zero, nint.Zero, CryptProtectUiForbidden, out outputBlob))
            {
                throw new CryptographicException(Marshal.GetLastWin32Error());
            }
            try
            {
                var result = new byte[outputBlob.Size];
                Marshal.Copy(outputBlob.Data, result, 0, outputBlob.Size);
                return result;
            }
            finally
            {
                if (outputBlob.Data != nint.Zero) LocalFree(outputBlob.Data);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(inputPtr);
        }
    }

    /// <summary>Decrypts <paramref name="encrypted"/> for the current Windows user via DPAPI (crypt32.dll).</summary>
    public static byte[] Unprotect(ReadOnlySpan<byte> encrypted)
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        var inputPtr = Marshal.AllocHGlobal(encrypted.Length);
        try
        {
            Marshal.Copy(encrypted.ToArray(), 0, inputPtr, encrypted.Length);
            var inputBlob = new DataBlob { Size = encrypted.Length, Data = inputPtr };
            var outputBlob = new DataBlob();
            if (!CryptUnprotectData(ref inputBlob, nint.Zero, nint.Zero, nint.Zero, nint.Zero, CryptProtectUiForbidden, out outputBlob))
            {
                throw new CryptographicException(Marshal.GetLastWin32Error());
            }
            try
            {
                var result = new byte[outputBlob.Size];
                Marshal.Copy(outputBlob.Data, result, 0, outputBlob.Size);
                return result;
            }
            finally
            {
                if (outputBlob.Data != nint.Zero)
                {
                    ZeroMemory(outputBlob.Data, (nuint)outputBlob.Size);
                    LocalFree(outputBlob.Data);
                }
            }
        }
        finally
        {
            Marshal.FreeHGlobal(inputPtr);
        }
    }

    static void ZeroMemory(nint ptr, nuint length)
    {
        for (nuint i = 0; i < length; i++) Marshal.WriteByte(ptr, (int)i, 0);
    }

    [StructLayout(LayoutKind.Sequential)]
    struct DataBlob
    {
        public int Size;
        public nint Data;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool CryptProtectData(
        ref DataBlob dataIn,
        string? description,
        nint optionalEntropy,
        nint reserved,
        nint promptStruct,
        int flags,
        out DataBlob dataOut);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool CryptUnprotectData(
        ref DataBlob dataIn,
        nint descriptionOut,
        nint optionalEntropy,
        nint reserved,
        nint promptStruct,
        int flags,
        out DataBlob dataOut);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern nint LocalFree(nint handle);

    /// <summary>Writes a temporary file (mode 0600) next to <paramref name="path"/> and moves it into place.</summary>
    public static void WriteAtomically(string path, ReadOnlySpan<byte> bytes)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None };
        if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        try
        {
            using (var stream = new FileStream(temporary, options))
            {
                stream.Write(bytes);
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, path, overwrite: true);
        }
        catch
        {
            File.Delete(temporary);
            throw;
        }
    }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = true, RespectNullableAnnotations = true)]
[JsonSerializable(typeof(List<TrustedPeer>))]
internal sealed partial class StoreJson : JsonSerializerContext
{
}
