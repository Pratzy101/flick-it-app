using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace Flickit.Core.Tests;

/// <summary>The message codec: round trips, exact limits, and every malformed shape refused.</summary>
static class MessageTests
{
    /// <summary>Raw message bytes, optionally with a header length that lies.</summary>
    internal static byte[] Raw(byte type, string header, byte[]? payload = null, uint? declaredLength = null)
    {
        var headerBytes = Encoding.UTF8.GetBytes(header);
        payload ??= [];
        var output = new byte[5 + headerBytes.Length + payload.Length];
        output[0] = type;
        BinaryPrimitives.WriteUInt32BigEndian(output.AsSpan(1), declaredLength ?? (uint)headerBytes.Length);
        headerBytes.CopyTo(output, 5);
        payload.CopyTo(output, 5 + headerBytes.Length);
        return output;
    }

    /// <summary>A JSON object header of exactly <paramref name="length"/> bytes.</summary>
    static string ObjectOfLength(int length) => "{\"x\":\"" + new string('a', length - 8) + "\"}";

    [Test]
    public static void RoundTripKeepsTypeHeaderAndPayload()
    {
        var id = Guid.NewGuid();
        var payload = RandomNumberGenerator.GetBytes(1000);
        var message = Message.Create(MessageType.Chunk, new ChunkHeader { Id = id, Offset = 42 }, payload);
        var decoded = Message.Decode(message.Encode());
        Assert.Equal(MessageType.Chunk, decoded.Type, "type");
        Assert.Bytes(message.Header.Span, decoded.Header.Span, "header");
        Assert.Bytes(payload, decoded.Payload.Span, "payload");
        var header = decoded.DecodeHeader<ChunkHeader>();
        Assert.Equal(id, header.Id, "id");
        Assert.Equal(42L, header.Offset, "offset");
    }

    [Test]
    public static void EncodeToWritesTheSameBytes()
    {
        var message = Message.Create(MessageType.Chunk, new ChunkHeader { Id = Guid.NewGuid(), Offset = 0 }, new byte[] { 1, 2, 3 });
        var buffer = new byte[message.EncodedLength + 10];
        var written = message.EncodeTo(buffer);
        Assert.Equal(message.EncodedLength, written, "length");
        Assert.Bytes(message.Encode(), buffer.AsSpan(0, written));
    }

    [Test]
    public static void EveryTypeRoundTrips()
    {
        foreach (var type in Enum.GetValues<MessageType>())
        {
            Assert.Equal(type, Message.Decode(new Message(type, "{}"u8.ToArray()).Encode()).Type, type.ToString());
        }
    }

    [Test]
    public static void UnknownTypesAreRefused()
    {
        foreach (var type in new byte[] { 0, 11, 127, 255 })
        {
            Assert.Throws<ProtocolViolationException>(() => Message.Decode(Raw(type, "{}")), $"type {type}");
        }
    }

    [Test]
    public static void TruncatedAndLyingLengthsAreRefused()
    {
        for (var count = 0; count < 5; count++)
        {
            Assert.Throws<ProtocolViolationException>(() => Message.Decode(new byte[count]), $"{count} bytes");
        }
        foreach (var length in new uint[] { 0, 1, 3, 16, uint.MaxValue })
        {
            Assert.Throws<ProtocolViolationException>(() => Message.Decode(Raw(1, "{}", declaredLength: length)), $"declared {length}");
        }
    }

    [Test]
    public static void HeaderLimitIsExact()
    {
        Message.Decode(Raw(1, ObjectOfLength(ProtocolLimits.MaxHeaderLength)));
        Assert.Throws<ProtocolViolationException>(() => Message.Decode(Raw(1, ObjectOfLength(ProtocolLimits.MaxHeaderLength + 1))), "decode");
        var tooBig = Encoding.UTF8.GetBytes(ObjectOfLength(ProtocolLimits.MaxHeaderLength + 1));
        Assert.Throws<ProtocolViolationException>(() => new Message(MessageType.Hello, tooBig).Encode(), "encode");
    }

    [Test]
    public static void PayloadLimitIsExact()
    {
        Message.Decode(Raw((byte)MessageType.Chunk, "{}", new byte[ProtocolLimits.MaxPayloadLength]));
        Assert.Throws<ProtocolViolationException>(
            () => Message.Decode(Raw((byte)MessageType.Chunk, "{}", new byte[ProtocolLimits.MaxPayloadLength + 1])), "decode");
        Assert.Throws<ProtocolViolationException>(
            () => new Message(MessageType.Chunk, "{}"u8.ToArray(), new byte[ProtocolLimits.MaxPayloadLength + 1]).Encode(), "encode");
    }

    [Test]
    public static void OnlyChunkCarriesAPayload()
    {
        foreach (var type in Enum.GetValues<MessageType>().Where(type => type != MessageType.Chunk))
        {
            Assert.Throws<ProtocolViolationException>(() => Message.Decode(Raw((byte)type, "{}", [1])), type.ToString());
        }
        Message.Decode(Raw((byte)MessageType.Chunk, "{}", [1]));
    }

    [Test]
    public static void HeaderMustBeAJsonObject()
    {
        foreach (var header in new[] { "[]", "\"x\"", "12", "null", "{x}", "{}x", "{\"a\":1", "{\"a\":}", " {}", "{}{}" })
        {
            Assert.Throws<ProtocolViolationException>(() => Message.Decode(Raw(1, header)), header);
        }
    }

    [Test]
    public static void DeepNestingIsRefusedWithoutACrash()
    {
        const int depth = 2_000; // deep, yet inside the 16 KB header limit, so the parser sees it
        var header = string.Concat(Enumerable.Repeat("{\"a\":", depth)) + "1" + new string('}', depth);
        Assert.True(header.Length <= ProtocolLimits.MaxHeaderLength, "fits the limit");
        Assert.Throws<ProtocolViolationException>(() => Message.Decode(Raw(1, header)), "nested header");
    }
}
