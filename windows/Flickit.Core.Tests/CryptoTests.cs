using System.Security.Cryptography;

namespace Flickit.Core.Tests;

/// <summary>Handshake crypto with random keys: agreement, binding, and refusal of bad keys.</summary>
static class CryptoTests
{
    /// <summary>A peer's key as it arrives on the wire: raw public bytes only.</summary>
    static X25519DiffieHellman Wire(X25519DiffieHellman key) => HandshakeCrypto.ImportPeerKey(key.ExportPublicKey());

    /// <summary>Curve25519 points of small order (libsodium's blocklist), as in the Swift security suite.</summary>
    internal static readonly byte[][] LowOrderPoints =
    [
        new byte[32],
        [1, .. new byte[31]],
        Convert.FromHexString("e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800"),
        Convert.FromHexString("5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157"),
        [0xEC, .. Enumerable.Repeat((byte)0xFF, 30), 0x7F],
        [0xED, .. Enumerable.Repeat((byte)0xFF, 30), 0x7F],
        [0xEE, .. Enumerable.Repeat((byte)0xFF, 30), 0x7F],
    ];

    [Test]
    public static void BothSidesDeriveTheSameDirectionalKeys()
    {
        using X25519DiffieHellman sI = X25519DiffieHellman.GenerateKey(), eI = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman sR = X25519DiffieHellman.GenerateKey(), eR = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman wsI = Wire(sI), weI = Wire(eI), wsR = Wire(sR), weR = Wire(eR);
        var transcript = RandomNumberGenerator.GetBytes(32);
        using var initiator = HandshakeCrypto.InitiatorKeys(sI, eI, wsR, weR, transcript);
        using var responder = HandshakeCrypto.ResponderKeys(sR, eR, wsI, weI, transcript);
        Assert.Bytes(initiator.InitiatorToResponder, responder.InitiatorToResponder, "initiator to responder");
        Assert.Bytes(initiator.ResponderToInitiator, responder.ResponderToInitiator, "responder to initiator");
        Assert.True(!initiator.InitiatorToResponder.SequenceEqual(initiator.ResponderToInitiator), "directions differ");
    }

    /// <summary>Knowing the pinned public key isn't enough: without sI an impostor gets other keys.</summary>
    [Test]
    public static void AnImpostorWithoutTheStaticKeyGetsDifferentKeys()
    {
        using X25519DiffieHellman sI = X25519DiffieHellman.GenerateKey(), impostor = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman eI = X25519DiffieHellman.GenerateKey(), sR = X25519DiffieHellman.GenerateKey(), eR = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman wsI = Wire(sI), weI = Wire(eI), wsR = Wire(sR), weR = Wire(eR);
        var transcript = RandomNumberGenerator.GetBytes(32);
        using var attacker = HandshakeCrypto.InitiatorKeys(impostor, eI, wsR, weR, transcript);
        using var responder = HandshakeCrypto.ResponderKeys(sR, eR, wsI, weI, transcript);
        Assert.True(!attacker.InitiatorToResponder.SequenceEqual(responder.InitiatorToResponder), "keys differ");
    }

    [Test]
    public static void TheTranscriptSaltsTheKeys()
    {
        using X25519DiffieHellman sI = X25519DiffieHellman.GenerateKey(), eI = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman sR = X25519DiffieHellman.GenerateKey(), eR = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman wsR = Wire(sR), weR = Wire(eR);
        using var first = HandshakeCrypto.InitiatorKeys(sI, eI, wsR, weR, new byte[32]);
        using var second = HandshakeCrypto.InitiatorKeys(sI, eI, wsR, weR, [1, .. new byte[31]]);
        Assert.True(!first.InitiatorToResponder.SequenceEqual(second.InitiatorToResponder), "keys differ");
    }

    [Test]
    public static void CodeIsSixDigitsAndDeterministic()
    {
        for (var i = 0; i < 200; i++)
        {
            var transcript = RandomNumberGenerator.GetBytes(32);
            var code = HandshakeCrypto.VerificationCode(transcript);
            Assert.True(code.Length == 6 && code.All(char.IsAsciiDigit), "six digits: " + code);
            Assert.Equal(code, HandshakeCrypto.VerificationCode(transcript), "same transcript, same code");
        }
    }

    [Test]
    public static void CommitmentBindsEveryInput()
    {
        byte[][] inputs = [.. Enumerable.Range(0, 5).Select(_ => RandomNumberGenerator.GetBytes(32))];
        byte[] Commit(byte[][] parts) => HandshakeCrypto.Commitment(parts[0], parts[1], parts[2], parts[3], parts[4]);
        var original = Commit(inputs);
        for (var i = 0; i < inputs.Length; i++)
        {
            var changed = inputs.Select(part => (byte[])part.Clone()).ToArray();
            changed[i][0] ^= 1;
            Assert.True(!Commit(changed).SequenceEqual(original), $"input {i} changes the commitment");
        }
        Assert.True(!Commit([inputs[2], inputs[1], inputs[0], inputs[3], inputs[4]]).SequenceEqual(original), "order matters");
    }

    [Test]
    public static void TranscriptIsUnambiguous()
    {
        var ab = HandshakeCrypto.TranscriptHash("l", [1, 2], [3]);
        var a = HandshakeCrypto.TranscriptHash("l", [1], [2, 3]);
        Assert.True(!ab.SequenceEqual(a), "length prefixes separate messages");
        Assert.True(!ab.SequenceEqual(HandshakeCrypto.TranscriptHash("m", [1, 2], [3])), "label matters");
        Assert.Equal(32, ab.Length, "SHA-256 length");
    }

    [Test]
    public static void BadPublicKeysAreRefused()
    {
        foreach (var raw in new[] { Array.Empty<byte>(), new byte[31], new byte[33], new byte[32] })
        {
            Assert.Throws<ProtocolViolationException>(() => HandshakeCrypto.ImportPeerKey(raw).Dispose(), $"{raw.Length} bytes");
        }
    }

    [Test]
    public static void LowOrderPointsNeverYieldKeys()
    {
        using X25519DiffieHellman sI = X25519DiffieHellman.GenerateKey(), eI = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman sR = X25519DiffieHellman.GenerateKey(), eR = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman wsI = Wire(sI), weI = Wire(eI), wsR = Wire(sR), weR = Wire(eR);
        foreach (var point in LowOrderPoints)
        {
            var name = Convert.ToHexStringLower(point);
            Assert.Throws<FlickProtocolException>(() =>
            {
                using var bad = HandshakeCrypto.ImportPeerKey(point);
                using var keys = HandshakeCrypto.InitiatorKeys(sI, eI, wsR, bad, new byte[32]);
            }, "as the responder's ephemeral " + name);
            Assert.Throws<FlickProtocolException>(() =>
            {
                using var bad = HandshakeCrypto.ImportPeerKey(point);
                using var keys = HandshakeCrypto.ResponderKeys(sR, eR, bad, weI, new byte[32]);
            }, "as the initiator's static " + name);
        }
    }

    [Test]
    public static void SessionKeysAreWipedOnDispose()
    {
        using X25519DiffieHellman sI = X25519DiffieHellman.GenerateKey(), eI = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman sR = X25519DiffieHellman.GenerateKey(), eR = X25519DiffieHellman.GenerateKey();
        using X25519DiffieHellman wsR = Wire(sR), weR = Wire(eR);
        var keys = HandshakeCrypto.InitiatorKeys(sI, eI, wsR, weR, new byte[32]);
        Assert.True(keys.InitiatorToResponder.ContainsAnyExcept((byte)0), "keys before");
        keys.Dispose();
        Assert.True(!keys.InitiatorToResponder.ContainsAnyExcept((byte)0) && !keys.ResponderToInitiator.ContainsAnyExcept((byte)0), "wiped");
    }
}
