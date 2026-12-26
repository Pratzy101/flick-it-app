using System.Buffers.Binary;
using System.Security.Cryptography;

namespace Flickit.Core;

/// <summary>Records on the TCP stream: <c>UInt32 BE length (1 to 300,000) || record</c>.</summary>
public static class Framing
{
    public const int PrefixLength = 4;

    public static byte[] Frame(ReadOnlySpan<byte> record)
    {
        var frame = new byte[PrefixLength + record.Length];
        WritePrefix(frame, record.Length);
        record.CopyTo(frame.AsSpan(PrefixLength));
        return frame;
    }

    public static void WritePrefix(Span<byte> destination, int recordLength)
    {
        if (recordLength <= 0 || recordLength > ProtocolLimits.MaxRecordLength)
        {
            throw new ProtocolViolationException("bad record length");
        }
        BinaryPrimitives.WriteUInt32BigEndian(destination, (uint)recordLength);
    }

    /// <summary>The record length a prefix announces. Zero or more than the cap throws.</summary>
    public static int ReadPrefix(ReadOnlySpan<byte> prefix)
    {
        var length = BinaryPrimitives.ReadUInt32BigEndian(prefix);
        if (length == 0 || length > ProtocolLimits.MaxRecordLength)
        {
            throw new ProtocolViolationException("bad record length");
        }
        return (int)length;
    }
}

/// <summary>Reads framed records from a stream into one reusable buffer, so nothing is allocated per record.</summary>
public sealed class RecordReader(Stream stream)
{
    readonly byte[] prefix = new byte[Framing.PrefixLength];
    readonly byte[] buffer = new byte[ProtocolLimits.MaxRecordLength];

    /// <summary>
    /// The next record, valid until the next call, or null at a clean end of stream.
    /// A bad length or a stream that ends inside a frame throws <see cref="ProtocolViolationException"/>.
    /// </summary>
    public async ValueTask<ReadOnlyMemory<byte>?> ReadAsync(CancellationToken cancellationToken = default)
    {
        var read = await stream.ReadAtLeastAsync(prefix, prefix.Length, throwOnEndOfStream: false, cancellationToken)
            .ConfigureAwait(false);
        if (read == 0) return null;
        if (read < prefix.Length) throw new ProtocolViolationException("truncated record");
        var length = Framing.ReadPrefix(prefix);
        try
        {
            await stream.ReadExactlyAsync(buffer.AsMemory(0, length), cancellationToken).ConfigureAwait(false);
        }
        catch (EndOfStreamException)
        {
            throw new ProtocolViolationException("truncated record");
        }
        return buffer.AsMemory(0, length);
    }

    /// <summary>Wipes the buffer once the connection is done with it.</summary>
    public void Clear() => CryptographicOperations.ZeroMemory(buffer);
}

/// <summary>Short, human-checkable identifier for a static public key (the TXT record's <c>fp</c>).</summary>
public static class Fingerprint
{
    /// <summary>Lowercase hex of the first 8 bytes of SHA-256(publicKey).</summary>
    public static string Of(ReadOnlySpan<byte> publicKey)
    {
        Span<byte> digest = stackalloc byte[32];
        SHA256.HashData(publicKey, digest);
        return Convert.ToHexStringLower(digest[..8]);
    }
}
