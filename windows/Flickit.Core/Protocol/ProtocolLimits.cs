namespace Flickit.Core;

/// <summary>Size limits and constants for protocol v1 (Docs/ARCHITECTURE.md).</summary>
public static class ProtocolLimits
{
    public const int ProtocolVersion = 1;
    public const int MaxHeaderLength = 16 * 1024;
    public const int ChunkSize = 256 * 1024;
    public const int MaxPayloadLength = ChunkSize;

    /// <summary>A frame's length must be 1 to this; anything else closes the connection.</summary>
    public const int MaxRecordLength = 300_000;

    public const long AckInterval = 4L * 1024 * 1024;
    public const long SendWindow = 16L * 1024 * 1024;
    public const int MaxNameLength = 64;
}

/// <summary>DNS-SD constants shared with the Apple apps.</summary>
public static class FlickService
{
    public const string Type = "_flickit._tcp";
    public const ushort PreferredPort = 8765;
}

/// <summary>Any failure that must end the connection.</summary>
public class FlickProtocolException(string message) : Exception(message);

/// <summary>Malformed, oversized or unexpected input from the peer.</summary>
public sealed class ProtocolViolationException(string message) : FlickProtocolException(message);

/// <summary>A handshake check failed: commitment, low-order key or all-zero DH result.</summary>
public sealed class VerificationFailedException() : FlickProtocolException("verification failed");

/// <summary>A refusal or failure the peer should hear about, with its wire code (<see cref="WireErrorCodes"/>).</summary>
public sealed class TransferException(string code, string message, long? limit = null) : FlickProtocolException(message)
{
    public string Code { get; } = code;
    public long? Limit { get; } = limit;
}

/// <summary>The peer closed the connection, or it dropped.</summary>
public sealed class ConnectionClosedException() : FlickProtocolException("connection closed");

/// <summary>The peer stayed silent past a deadline. A silent peer is a dead peer.</summary>
public sealed class PeerTimeoutException() : FlickProtocolException("timed out");

/// <summary>The peer sent an <c>error</c> message. Only the code is kept; its text is never shown.</summary>
public sealed class RemoteErrorException(string code) : FlickProtocolException("the other device reported " + code)
{
    public string Code { get; } = code;
}
