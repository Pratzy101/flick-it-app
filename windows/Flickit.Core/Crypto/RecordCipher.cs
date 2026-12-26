using System.Buffers.Binary;
using System.Security.Cryptography;

namespace Flickit.Core;

/// <summary>
/// ChaCha20-Poly1305 for one direction. The nonce is an implicit counter
/// (<c>00000000 || UInt64 BE counter</c>), so a replayed, dropped or reordered record fails to open.
/// The span overloads allocate nothing, for the chunk path.
/// </summary>
public sealed class RecordCipher(ReadOnlySpan<byte> key) : IDisposable
{
    public const int TagLength = 16;
    public const int NonceLength = 12;
    public const string AssociatedDataText = "flickit/v1";
    static ReadOnlySpan<byte> AssociatedData => "flickit/v1"u8;

    readonly ChaCha20Poly1305 aead = new(key);

    /// <summary>The counter of the next record in this direction.</summary>
    public ulong Counter { get; private set; }

    /// <summary>The nonce for <paramref name="counter"/>.</summary>
    public static byte[] Nonce(ulong counter)
    {
        var nonce = new byte[NonceLength];
        BinaryPrimitives.WriteUInt64BigEndian(nonce.AsSpan(4), counter);
        return nonce;
    }

    public byte[] Seal(ReadOnlySpan<byte> plaintext)
    {
        var record = new byte[plaintext.Length + TagLength];
        Seal(plaintext, record);
        return record;
    }

    /// <summary>Seals into <paramref name="record"/> (plaintext length + 16) and returns the record length.</summary>
    public int Seal(ReadOnlySpan<byte> plaintext, Span<byte> record)
    {
        Span<byte> nonce = stackalloc byte[NonceLength];
        WriteNonce(nonce);
        aead.Encrypt(nonce, plaintext, record[..plaintext.Length], record.Slice(plaintext.Length, TagLength), AssociatedData);
        Counter++;
        return plaintext.Length + TagLength;
    }

    public byte[] Open(ReadOnlySpan<byte> record)
    {
        if (record.Length < TagLength) throw new ProtocolViolationException("record too short");
        var plaintext = new byte[record.Length - TagLength];
        Open(record, plaintext);
        return plaintext;
    }

    /// <summary>Opens into <paramref name="plaintext"/> (record length - 16) and returns the plaintext length.</summary>
    public int Open(ReadOnlySpan<byte> record, Span<byte> plaintext)
    {
        if (record.Length < TagLength) throw new ProtocolViolationException("record too short");
        var length = record.Length - TagLength;
        Span<byte> nonce = stackalloc byte[NonceLength];
        WriteNonce(nonce);
        try
        {
            aead.Decrypt(nonce, record[..length], record[length..], plaintext[..length], AssociatedData);
        }
        catch (CryptographicException)
        {
            CryptographicOperations.ZeroMemory(plaintext[..length]);
            throw new ProtocolViolationException("record failed authentication");
        }
        Counter++;
        return length;
    }

    public void Dispose() => aead.Dispose();

    void WriteNonce(Span<byte> nonce)
    {
        if (Counter == ulong.MaxValue) throw new ProtocolViolationException("nonce exhausted");
        nonce[..4].Clear();
        BinaryPrimitives.WriteUInt64BigEndian(nonce[4..], Counter);
    }
}
