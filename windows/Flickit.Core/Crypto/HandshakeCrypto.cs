using System.Buffers.Binary;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace Flickit.Core;

/// <summary>
/// The pure cryptographic pieces of the handshake (Docs/ARCHITECTURE.md, "Handshake").
/// Platform crypto only (X25519, SHA-256, HKDF); no primitive is implemented here.
/// </summary>
public static class HandshakeCrypto
{
    public const int NonceLength = 32;
    public const int KeyLength = 32;

    public const string CommitLabel = "flickit/v1/commit";
    public const string PairLabel = "flickit/v1/pair";
    public const string SessionLabel = "flickit/v1/session";
    public const string KeysInfo = "flickit/v1 keys";
    public const string VerificationCodeInfo = "flickit/v1 sas";

    /// <summary>
    /// The responder's commitment, sent before it learns the initiator's nonce:
    /// SHA-256(label || lp(sR) || lp(eR) || lp(sI) || lp(eI) || lp(nR)).
    /// </summary>
    public static byte[] Commitment(
        ReadOnlySpan<byte> responderStatic, ReadOnlySpan<byte> responderEphemeral,
        ReadOnlySpan<byte> initiatorStatic, ReadOnlySpan<byte> initiatorEphemeral,
        ReadOnlySpan<byte> responderNonce)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        hash.AppendData(Encoding.ASCII.GetBytes(CommitLabel));
        AppendPrefixed(hash, responderStatic);
        AppendPrefixed(hash, responderEphemeral);
        AppendPrefixed(hash, initiatorStatic);
        AppendPrefixed(hash, initiatorEphemeral);
        AppendPrefixed(hash, responderNonce);
        return hash.GetHashAndReset();
    }

    /// <summary>SHA-256 over a label and the exact encoded handshake messages, each length-prefixed.</summary>
    public static byte[] TranscriptHash(string label, params ReadOnlySpan<byte[]> messages)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        hash.AppendData(Encoding.ASCII.GetBytes(label));
        foreach (var message in messages)
        {
            AppendPrefixed(hash, message);
        }
        return hash.GetHashAndReset();
    }

    /// <summary>The six-digit code both screens show during pairing.</summary>
    public static string VerificationCode(ReadOnlySpan<byte> transcript)
    {
        Span<byte> output = stackalloc byte[4];
        // No salt: RFC 5869 then uses 32 zero bytes, as CryptoKit does.
        HKDF.DeriveKey(HashAlgorithmName.SHA256, transcript, output, salt: [], Encoding.ASCII.GetBytes(VerificationCodeInfo));
        var value = BinaryPrimitives.ReadUInt32BigEndian(output);
        return (value % 1_000_000).ToString("D6", CultureInfo.InvariantCulture);
    }

    /// <summary>Initiator side: DH(eI,eR) || DH(sI,eR) || DH(eI,sR) through HKDF, salted with the transcript.</summary>
    public static SessionKeys InitiatorKeys(
        X25519DiffieHellman staticKey, X25519DiffieHellman ephemeralKey,
        X25519DiffieHellman responderStatic, X25519DiffieHellman responderEphemeral,
        ReadOnlySpan<byte> transcript)
        => Derive(
            (ephemeralKey, responderEphemeral), (staticKey, responderEphemeral), (ephemeralKey, responderStatic),
            transcript);

    /// <summary>Responder side of the same three DH operations, in the same order.</summary>
    public static SessionKeys ResponderKeys(
        X25519DiffieHellman staticKey, X25519DiffieHellman ephemeralKey,
        X25519DiffieHellman initiatorStatic, X25519DiffieHellman initiatorEphemeral,
        ReadOnlySpan<byte> transcript)
        => Derive(
            (ephemeralKey, initiatorEphemeral), (ephemeralKey, initiatorStatic), (staticKey, initiatorEphemeral),
            transcript);

    /// <summary>A peer's raw 32-byte public key. Wrong lengths, the all-zero key and refused points throw.</summary>
    public static X25519DiffieHellman ImportPeerKey(ReadOnlySpan<byte> raw)
    {
        if (raw.Length != KeyLength || !raw.ContainsAnyExcept((byte)0))
        {
            throw new ProtocolViolationException("bad public key");
        }
        try
        {
            return X25519DiffieHellman.ImportPublicKey(raw);
        }
        catch (Exception error) when (error is CryptographicException or ArgumentException)
        {
            throw new ProtocolViolationException("bad public key");
        }
    }

    static SessionKeys Derive(
        (X25519DiffieHellman Own, X25519DiffieHellman Peer) first,
        (X25519DiffieHellman Own, X25519DiffieHellman Peer) second,
        (X25519DiffieHellman Own, X25519DiffieHellman Peer) third,
        ReadOnlySpan<byte> transcript)
    {
        var ikm = new byte[3 * KeyLength];
        try
        {
            Agree(first.Own, first.Peer, ikm.AsSpan(0, KeyLength));
            Agree(second.Own, second.Peer, ikm.AsSpan(KeyLength, KeyLength));
            Agree(third.Own, third.Peer, ikm.AsSpan(2 * KeyLength, KeyLength));
            var okm = new byte[2 * KeyLength];
            HKDF.DeriveKey(HashAlgorithmName.SHA256, ikm, okm, transcript, Encoding.ASCII.GetBytes(KeysInfo));
            return new SessionKeys(okm);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(ikm);
        }
    }

    /// <summary>One DH result, refusing an all-zero output (a low-order public key) whatever the library does.</summary>
    static void Agree(X25519DiffieHellman own, X25519DiffieHellman peer, Span<byte> destination)
    {
        try
        {
            own.DeriveRawSecretAgreement(peer, destination);
        }
        catch (CryptographicException)
        {
            throw new VerificationFailedException();
        }
        if (!destination.ContainsAnyExcept((byte)0))
        {
            throw new VerificationFailedException();
        }
    }

    static void AppendPrefixed(IncrementalHash hash, ReadOnlySpan<byte> part)
    {
        Span<byte> length = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(length, (uint)part.Length);
        hash.AppendData(length);
        hash.AppendData(part);
    }
}

/// <summary>Directional keys for one connection: okm[0..32) and okm[32..64). Disposing wipes them.</summary>
public sealed class SessionKeys(byte[] okm) : IDisposable
{
    public ReadOnlySpan<byte> InitiatorToResponder => okm.AsSpan(0, HandshakeCrypto.KeyLength);
    public ReadOnlySpan<byte> ResponderToInitiator => okm.AsSpan(HandshakeCrypto.KeyLength, HandshakeCrypto.KeyLength);

    public void Dispose() => CryptographicOperations.ZeroMemory(okm);
}
