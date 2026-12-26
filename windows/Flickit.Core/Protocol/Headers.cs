using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;

namespace Flickit.Core;

/// <summary>A JSON message header with its source-generated serializer.</summary>
public interface IHeader<TSelf> where TSelf : IHeader<TSelf>
{
    static abstract JsonTypeInfo<TSelf> JsonInfo { get; }
}

/// <summary>Enums travel as their wire names only; numbers are refused, as Swift's decoder does.</summary>
public sealed class WireEnumConverter<T>() : JsonStringEnumConverter<T>(namingPolicy: null, allowIntegerValues: false)
    where T : struct, Enum;

[JsonConverter(typeof(WireEnumConverter<HandshakeMode>))]
public enum HandshakeMode
{
    [JsonStringEnumMemberName("pair")] Pair,
    [JsonStringEnumMemberName("session")] Session,
}

[JsonConverter(typeof(WireEnumConverter<ItemKind>))]
public enum ItemKind
{
    [JsonStringEnumMemberName("photo")] Photo,
    [JsonStringEnumMemberName("video")] Video,
    [JsonStringEnumMemberName("document")] Document,
    [JsonStringEnumMemberName("link")] Link,
    /// <summary>Plain text, sent as a UTF-8 .txt file.</summary>
    [JsonStringEnumMemberName("text")] Text,
}

public sealed record HelloHeader : IHeader<HelloHeader>
{
    public required int V { get; init; }
    public required HandshakeMode Mode { get; init; }
    public required string Name { get; init; }
    /// <summary>Static public key, 32 bytes (base64 on the wire).</summary>
    public required byte[] S { get; init; }
    /// <summary>Ephemeral public key, 32 bytes.</summary>
    public required byte[] E { get; init; }
    /// <summary>The responder's commitment in pair mode, 32 bytes.</summary>
    public byte[]? Commit { get; init; }

    public static JsonTypeInfo<HelloHeader> JsonInfo => HeaderJson.Default.HelloHeader;
}

public sealed record NonceHeader : IHeader<NonceHeader>
{
    public required byte[] N { get; init; }
    public static JsonTypeInfo<NonceHeader> JsonInfo => HeaderJson.Default.NonceHeader;
}

public sealed record ConfirmHeader : IHeader<ConfirmHeader>
{
    public required bool Ok { get; init; }
    public static JsonTypeInfo<ConfirmHeader> JsonInfo => HeaderJson.Default.ConfirmHeader;
}

/// <summary>A point on the screen, origin top-left, x and y from 0 to 1.</summary>
public sealed record NormalizedPoint
{
    public required double X { get; init; }
    public required double Y { get; init; }

    /// <summary>Both coordinates clamped to 0 to 1; a non-finite one becomes 0.5.</summary>
    public NormalizedPoint Clamped() => new() { X = Clamp(X), Y = Clamp(Y) };

    static double Clamp(double value) => double.IsFinite(value) ? Math.Clamp(value, 0, 1) : 0.5;
}

/// <summary>Flick velocity in screen-heights per second, y pointing down.</summary>
public sealed record Vector2
{
    public required double Dx { get; init; }
    public required double Dy { get; init; }

    /// <summary>Non-finite becomes zero; longer than <paramref name="maxLength"/> is scaled down to it.</summary>
    public Vector2 Sanitized(double maxLength = 20)
    {
        if (!double.IsFinite(Dx) || !double.IsFinite(Dy)) return new() { Dx = 0, Dy = 0 };
        var length = Math.Sqrt(Dx * Dx + Dy * Dy);
        if (length <= maxLength || length <= 0) return this;
        var scale = maxLength / length;
        return new() { Dx = Dx * scale, Dy = Dy * scale };
    }
}

public sealed record OfferHeader : IHeader<OfferHeader>
{
    public required Guid Id { get; init; }
    public required ItemKind Kind { get; init; }
    public required string Name { get; init; }
    public required string Uti { get; init; }
    public required long Size { get; init; }
    /// <summary>64 lowercase hex characters.</summary>
    public required string Sha256 { get; init; }
    public required NormalizedPoint Landing { get; init; }
    public required Vector2 Velocity { get; init; }
    /// <summary>Links only.</summary>
    public string? Url { get; init; }

    public static JsonTypeInfo<OfferHeader> JsonInfo => HeaderJson.Default.OfferHeader;
}

public sealed record AcceptHeader : IHeader<AcceptHeader>
{
    public required Guid Id { get; init; }
    public required long ResumeOffset { get; init; }
    public static JsonTypeInfo<AcceptHeader> JsonInfo => HeaderJson.Default.AcceptHeader;
}

public sealed record ChunkHeader : IHeader<ChunkHeader>
{
    public required Guid Id { get; init; }
    public required long Offset { get; init; }
    public static JsonTypeInfo<ChunkHeader> JsonInfo => HeaderJson.Default.ChunkHeader;
}

/// <summary>The header of <c>complete</c> and <c>cancel</c>.</summary>
public sealed record IdHeader : IHeader<IdHeader>
{
    public required Guid Id { get; init; }
    public static JsonTypeInfo<IdHeader> JsonInfo => HeaderJson.Default.IdHeader;
}

public sealed record AckHeader : IHeader<AckHeader>
{
    public required Guid Id { get; init; }
    public required long Offset { get; init; }
    public required bool Complete { get; init; }
    public static JsonTypeInfo<AckHeader> JsonInfo => HeaderJson.Default.AckHeader;
}

/// <summary>Receivers map <see cref="Code"/> to their own text and never show <see cref="Message"/>.</summary>
public sealed record ErrorHeader : IHeader<ErrorHeader>
{
    public required string Code { get; init; }
    public required string Message { get; init; }
    public long? Limit { get; init; }
    public static JsonTypeInfo<ErrorHeader> JsonInfo => HeaderJson.Default.ErrorHeader;
}

/// <summary>Error codes on the wire.</summary>
public static class WireErrorCodes
{
    public const string NotPaired = "notPaired";
    public const string PairingClosed = "pairingClosed";
    public const string PairingRejected = "pairingRejected";
    public const string Declined = "declined";
    public const string TooLarge = "tooLarge";
    public const string NoSpace = "noSpace";
    public const string BadOffer = "badOffer";
    public const string HashMismatch = "hashMismatch";
    public const string Busy = "busy";
    public const string Cancelled = "cancelled";
    public const string ProtocolError = "protocolError";
    public const string InternalError = "internalError";
}

/// <summary>
/// Strict header JSON: camelCase names, absent optionals, required fields and non-null values enforced.
/// Unknown fields are ignored, as Swift's decoder does.
/// </summary>
[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    RespectNullableAnnotations = true,
    MaxDepth = 64)]
[JsonSerializable(typeof(HelloHeader))]
[JsonSerializable(typeof(NonceHeader))]
[JsonSerializable(typeof(ConfirmHeader))]
[JsonSerializable(typeof(OfferHeader))]
[JsonSerializable(typeof(AcceptHeader))]
[JsonSerializable(typeof(ChunkHeader))]
[JsonSerializable(typeof(IdHeader))]
[JsonSerializable(typeof(AckHeader))]
[JsonSerializable(typeof(ErrorHeader))]
internal sealed partial class HeaderJson : JsonSerializerContext
{
}
