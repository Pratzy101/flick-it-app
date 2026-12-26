using System.Buffers.Binary;
using System.Text.Json;

namespace Flickit.Core;

/// <summary>Message types on the wire. Values are part of protocol v1.</summary>
public enum MessageType : byte
{
    Hello = 1,
    PairRequest = 2,
    PairConfirm = 3,
    Offer = 4,
    Accept = 5,
    Chunk = 6,
    Complete = 7,
    Ack = 8,
    Cancel = 9,
    Error = 10,
}

/// <summary>
/// One protocol message: <c>UInt8 type | UInt32 BE header length | JSON header | payload</c>.
/// A decoded message refers to the bytes it was decoded from; copy them if the buffer is reused.
/// </summary>
public sealed class Message
{
    const int HeaderOffset = 5;

    public MessageType Type { get; }
    public ReadOnlyMemory<byte> Header { get; }
    public ReadOnlyMemory<byte> Payload { get; }

    public Message(MessageType type, ReadOnlyMemory<byte> header, ReadOnlyMemory<byte> payload = default)
    {
        Type = type;
        Header = header;
        Payload = payload;
    }

    /// <summary>A message whose header is <paramref name="header"/> as JSON.</summary>
    public static Message Create<T>(MessageType type, T header, ReadOnlyMemory<byte> payload = default)
        where T : IHeader<T>
        => new(type, JsonSerializer.SerializeToUtf8Bytes(header, T.JsonInfo), payload);

    /// <summary>An <c>error</c> message with a wire code from <see cref="WireErrorCodes"/>.</summary>
    public static Message Error(string code, long? limit = null)
        => Create(MessageType.Error, new ErrorHeader { Code = code, Message = "", Limit = limit });

    public int EncodedLength => HeaderOffset + Header.Length + Payload.Length;

    public byte[] Encode()
    {
        var output = new byte[EncodedLength];
        EncodeTo(output);
        return output;
    }

    /// <summary>Writes the message into <paramref name="destination"/> and returns its length.</summary>
    public int EncodeTo(Span<byte> destination)
    {
        if (Header.Length > ProtocolLimits.MaxHeaderLength) throw new ProtocolViolationException("header too large");
        if (Payload.Length > ProtocolLimits.MaxPayloadLength) throw new ProtocolViolationException("payload too large");
        destination[0] = (byte)Type;
        BinaryPrimitives.WriteUInt32BigEndian(destination[1..HeaderOffset], (uint)Header.Length);
        Header.Span.CopyTo(destination[HeaderOffset..]);
        Payload.Span.CopyTo(destination[(HeaderOffset + Header.Length)..]);
        return EncodedLength;
    }

    /// <summary>Parses and validates one message. Anything malformed throws <see cref="ProtocolViolationException"/>.</summary>
    public static Message Decode(ReadOnlyMemory<byte> data)
    {
        var span = data.Span;
        if (span.Length < HeaderOffset) throw new ProtocolViolationException("truncated message");
        var type = (MessageType)span[0];
        if (!Enum.IsDefined(type)) throw new ProtocolViolationException("unknown message type");

        long headerLength = BinaryPrimitives.ReadUInt32BigEndian(span[1..HeaderOffset]);
        if (headerLength < 2 || headerLength > ProtocolLimits.MaxHeaderLength || span.Length < HeaderOffset + headerLength)
        {
            throw new ProtocolViolationException("bad header length");
        }
        var header = data.Slice(HeaderOffset, (int)headerLength);
        var payload = data[(HeaderOffset + (int)headerLength)..];

        if (payload.Length > ProtocolLimits.MaxPayloadLength) throw new ProtocolViolationException("payload too large");
        if (type != MessageType.Chunk && !payload.IsEmpty) throw new ProtocolViolationException("unexpected payload");
        // The header must be a JSON object, nothing else.
        if (header.Span[0] != (byte)'{' || !IsJsonObject(header))
        {
            throw new ProtocolViolationException("header is not a JSON object");
        }
        return new Message(type, header, payload);
    }

    /// <summary>The header as <typeparamref name="T"/>. Missing, null or wrongly typed fields throw.</summary>
    public T DecodeHeader<T>() where T : IHeader<T>
    {
        try
        {
            return JsonSerializer.Deserialize(Header.Span, T.JsonInfo)
                ?? throw new ProtocolViolationException($"malformed {Type} header");
        }
        catch (Exception error) when (error is not ProtocolViolationException and not OutOfMemoryException)
        {
            throw new ProtocolViolationException($"malformed {Type} header");
        }
    }

    static bool IsJsonObject(ReadOnlyMemory<byte> header)
    {
        try
        {
            using var document = JsonDocument.Parse(header, new JsonDocumentOptions { MaxDepth = 64 });
            return document.RootElement.ValueKind == JsonValueKind.Object;
        }
        catch (JsonException)
        {
            return false;
        }
    }
}
