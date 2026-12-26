using System.Security.Cryptography;
using System.Text.RegularExpressions;

namespace Flickit.Core.Tests;

/// <summary>Framing: exact length bounds, streams that trickle, truncation, and the fingerprint.</summary>
static class FramingTests
{
    /// <summary>A stream that hands out one byte per read, as a slow network might.</summary>
    sealed class TrickleStream(byte[] data) : Stream
    {
        int position;

        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => data.Length;
        public override long Position { get => position; set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

        public override int Read(Span<byte> buffer)
        {
            if (position >= data.Length || buffer.IsEmpty) return 0;
            buffer[0] = data[position++];
            return 1;
        }

        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
            => ValueTask.FromResult(Read(buffer.Span));
    }

    static async Task<ReadOnlyMemory<byte>?> ReadOne(byte[] bytes) => await new RecordReader(new MemoryStream(bytes)).ReadAsync();

    [Test]
    public static void FramePrefixIsTheBigEndianLength()
    {
        Assert.Bytes(Convert.FromHexString("00000003010203"), Framing.Frame([1, 2, 3]));
        Assert.Bytes(Convert.FromHexString("000493e0"), Framing.Frame(new byte[ProtocolLimits.MaxRecordLength]).AsSpan(0, 4), "limit");
    }

    [Test]
    public static void LengthBoundsAreExact()
    {
        var prefix = new byte[4];
        Framing.WritePrefix(prefix, 1);
        Framing.WritePrefix(prefix, ProtocolLimits.MaxRecordLength);
        foreach (var length in new[] { 0, -1, ProtocolLimits.MaxRecordLength + 1, int.MaxValue })
        {
            Assert.Throws<ProtocolViolationException>(() => Framing.WritePrefix(prefix, length), $"write {length}");
        }
        foreach (var hex in new[] { "00000000", "000493e1", "ffffffff", "80000000" })
        {
            Assert.Throws<ProtocolViolationException>(() => Framing.ReadPrefix(Convert.FromHexString(hex)), $"read {hex}");
        }
        Assert.Equal(ProtocolLimits.MaxRecordLength, Framing.ReadPrefix(Convert.FromHexString("000493e0")), "read the limit");
    }

    [Test]
    public static async Task ReaderReassemblesRecordsThatArriveOneByteAtATime()
    {
        byte[][] records = [[1], RandomNumberGenerator.GetBytes(1000), RandomNumberGenerator.GetBytes(70_000)];
        var reader = new RecordReader(new TrickleStream([.. records.SelectMany(record => Framing.Frame(record))]));
        foreach (var record in records)
        {
            var read = await reader.ReadAsync();
            Assert.True(read is not null, "a record");
            Assert.Bytes(record, read!.Value.Span, $"{record.Length}-byte record");
        }
        Assert.True(await reader.ReadAsync() is null, "clean end");
    }

    [Test]
    public static async Task ReaderReadsARecordAtTheLimit()
    {
        var record = RandomNumberGenerator.GetBytes(ProtocolLimits.MaxRecordLength);
        var read = await ReadOne(Framing.Frame(record));
        Assert.Bytes(record, read!.Value.Span, "300,000-byte record");
    }

    [Test]
    public static async Task ReaderRefusesBadLengths()
    {
        foreach (var hex in new[] { "00000000", "000493e1", "ffffffff" })
        {
            await Assert.ThrowsAsync<ProtocolViolationException>(() => ReadOne(Convert.FromHexString(hex + "01")), hex);
        }
    }

    [Test]
    public static async Task ReaderReportsTruncation()
    {
        foreach (var hex in new[] { "00", "0000", "000000", "0000000a", "0000000a0102" })
        {
            await Assert.ThrowsAsync<ProtocolViolationException>(() => ReadOne(Convert.FromHexString(hex)), hex);
        }
        Assert.True(await ReadOne([]) is null, "empty stream is a clean end");
    }

    [Test]
    public static void FingerprintIsTheFirstEightBytesOfSha256AsLowercaseHex()
    {
        var key = RandomNumberGenerator.GetBytes(32);
        var fingerprint = Fingerprint.Of(key);
        Assert.True(Regex.IsMatch(fingerprint, "^[0-9a-f]{16}$"), "16 lowercase hex: " + fingerprint);
        Assert.Equal(Convert.ToHexStringLower(SHA256.HashData(key).AsSpan(0, 8)), fingerprint, "SHA-256 prefix");
    }
}
