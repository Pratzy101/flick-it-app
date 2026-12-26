// Checks Flickit.Core against the protocol v1 test vectors that the Swift implementation exports
// (Docs/test-vectors/protocol-v1.json, Docs/WINDOWS.md W0 and W1). Every output must match byte for
// byte, and every mustReject case must be refused with the core's own exception types.
//   Tools/dotnet.sh run --project windows/Flickit.VectorCheck -- Docs/test-vectors/protocol-v1.json
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Flickit.Core;
using static VectorJson;

var path = args.Length > 0 ? args[0] : Path.Combine("Docs", "test-vectors", "protocol-v1.json");
using var document = JsonDocument.Parse(File.ReadAllBytes(path));
var root = document.RootElement;
var check = new Checker();

// Constants
var constants = root.GetProperty("constants");
check.That(constants.GetProperty("protocolVersion").GetInt32() == ProtocolLimits.ProtocolVersion, "protocolVersion");
check.That(constants.GetProperty("maxRecordLength").GetInt32() == ProtocolLimits.MaxRecordLength, "maxRecordLength");
check.That(constants.GetProperty("maxHeaderLength").GetInt32() == ProtocolLimits.MaxHeaderLength, "maxHeaderLength");
check.That(constants.GetProperty("maxPayloadLength").GetInt32() == ProtocolLimits.MaxPayloadLength, "maxPayloadLength");
check.That(constants.GetProperty("ackInterval").GetInt64() == ProtocolLimits.AckInterval, "ackInterval");
check.That(constants.GetProperty("sendWindow").GetInt64() == ProtocolLimits.SendWindow, "sendWindow");
check.That(constants.GetProperty("handshakeNonceLength").GetInt32() == HandshakeCrypto.NonceLength, "nonce length");
check.That(constants.GetProperty("recordTagLength").GetInt32() == RecordCipher.TagLength, "tag length");
check.That(constants.GetProperty("associatedData").GetString() == RecordCipher.AssociatedDataText, "associated data");
var labels = constants.GetProperty("labels");
check.That(labels.GetProperty("commitment").GetString() == HandshakeCrypto.CommitLabel, "commit label");
check.That(labels.GetProperty("pairTranscript").GetString() == HandshakeCrypto.PairLabel, "pair label");
check.That(labels.GetProperty("sessionTranscript").GetString() == HandshakeCrypto.SessionLabel, "session label");
check.That(labels.GetProperty("sessionKeysInfo").GetString() == HandshakeCrypto.KeysInfo, "keys info");
check.That(labels.GetProperty("verificationCodeInfo").GetString() == HandshakeCrypto.VerificationCodeInfo, "code info");
var types = constants.GetProperty("messageTypes").EnumerateObject().ToArray();
check.That(types.Length == Enum.GetValues<MessageType>().Length, "message type count");
foreach (var type in types)
{
    check.That(Enum.TryParse<MessageType>(type.Name, ignoreCase: true, out var parsed) && (int)parsed == type.Value.GetInt32(),
        $"message type {type.Name}");
}

// Identities and discovery
var identities = root.GetProperty("identities");
using var sI = check.Key(identities.GetProperty("initiatorStatic"), "sI");
using var sR = check.Key(identities.GetProperty("responderStatic"), "sR");
var discovery = root.GetProperty("discovery");
check.That(discovery.GetProperty("serviceType").GetString() == FlickService.Type, "service type");
check.That(discovery.GetProperty("preferredPort").GetInt32() == FlickService.PreferredPort, "preferred port");
check.That(discovery.GetProperty("txt").GetProperty("v").GetString() == ProtocolLimits.ProtocolVersion.ToString(), "txt v");
check.That(discovery.GetProperty("txt").GetProperty("fp").GetString() == Fingerprint.Of(sR.ExportPublicKey()), "txt fp");

// Pairing
var pairing = root.GetProperty("pairing");
var pairingInputs = pairing.GetProperty("inputs");
var initiatorName = pairingInputs.GetProperty("initiatorName").GetString()!;
var responderName = pairingInputs.GetProperty("responderName").GetString()!;
using var pairEI = check.Key(pairingInputs.GetProperty("initiatorEphemeral"), "pairing eI");
using var pairER = check.Key(pairingInputs.GetProperty("responderEphemeral"), "pairing eR");
var nI = Hex(pairingInputs, "initiatorNonce");
var nR = Hex(pairingInputs, "responderNonce");
var commit = HandshakeCrypto.Commitment(sR.ExportPublicKey(), pairER.ExportPublicKey(), sI.ExportPublicKey(), pairEI.ExportPublicKey(), nR);
check.That(commit.SequenceEqual(Hex(pairing.GetProperty("commitment"), "value")), "pairing commitment");

var pairMessages = pairing.GetProperty("messages").EnumerateArray().ToArray();
byte[][] pairWire =
[
    check.Handshake(pairMessages[0], "pairing", Message.Create(MessageType.Hello, new HelloHeader
    {
        V = 1, Mode = HandshakeMode.Pair, Name = initiatorName, S = sI.ExportPublicKey(), E = pairEI.ExportPublicKey(),
    })),
    check.Handshake(pairMessages[1], "pairing", Message.Create(MessageType.Hello, new HelloHeader
    {
        V = 1, Mode = HandshakeMode.Pair, Name = responderName, S = sR.ExportPublicKey(), E = pairER.ExportPublicKey(),
        Commit = commit,
    })),
    check.Handshake(pairMessages[2], "pairing", Message.Create(MessageType.PairRequest, new NonceHeader { N = nI })),
    check.Handshake(pairMessages[3], "pairing", Message.Create(MessageType.PairRequest, new NonceHeader { N = nR })),
];
check.That(pairMessages.Length == pairWire.Length, "pairing message count");
var pairTranscript = HandshakeCrypto.TranscriptHash(HandshakeCrypto.PairLabel, pairWire);
check.That(pairTranscript.SequenceEqual(Hex(pairing.GetProperty("transcriptHash"), "value")), "pairing transcript");
var pairKeys = check.Keys(pairing.GetProperty("sessionKeys"), sI, pairEI, sR, pairER, pairTranscript, "pairing");
check.Code(pairing.GetProperty("verificationCode"), pairTranscript, "pairing code");
var confirm = Message.Create(MessageType.PairConfirm, new ConfirmHeader { Ok = true });
check.Records(pairing.GetProperty("records"), pairKeys, [confirm, confirm], "pairing");

// Session and a one-chunk transfer
var session = root.GetProperty("session");
var sessionInputs = session.GetProperty("inputs");
using var sessionEI = check.Key(sessionInputs.GetProperty("initiatorEphemeral"), "session eI");
using var sessionER = check.Key(sessionInputs.GetProperty("responderEphemeral"), "session eR");
var sessionMessages = session.GetProperty("messages").EnumerateArray().ToArray();
byte[][] sessionWire =
[
    check.Handshake(sessionMessages[0], "session", Message.Create(MessageType.Hello, new HelloHeader
    {
        V = 1, Mode = HandshakeMode.Session, Name = sessionInputs.GetProperty("initiatorName").GetString()!,
        S = sI.ExportPublicKey(), E = sessionEI.ExportPublicKey(),
    })),
    check.Handshake(sessionMessages[1], "session", Message.Create(MessageType.Hello, new HelloHeader
    {
        V = 1, Mode = HandshakeMode.Session, Name = sessionInputs.GetProperty("responderName").GetString()!,
        S = sR.ExportPublicKey(), E = sessionER.ExportPublicKey(),
    })),
];
check.That(sessionMessages.Length == sessionWire.Length, "session message count");
var sessionTranscript = HandshakeCrypto.TranscriptHash(HandshakeCrypto.SessionLabel, sessionWire);
check.That(sessionTranscript.SequenceEqual(Hex(session.GetProperty("transcriptHash"), "value")), "session transcript");
var sessionKeys = check.Keys(session.GetProperty("sessionKeys"), sI, sessionEI, sR, sessionER, sessionTranscript, "session");

var id = Guid.Parse(sessionInputs.GetProperty("itemID").GetString()!);
var content = Hex(sessionInputs, "fileContent");
var offerInputs = sessionInputs.GetProperty("offer");
var offer = new OfferHeader
{
    Id = id,
    Kind = JsonSerializer.Deserialize(offerInputs.GetProperty("kind"), OfferHeader.JsonInfo.Options.GetTypeInfo(typeof(ItemKind))) is ItemKind kind
        ? kind : throw new InvalidDataException("offer kind"),
    Name = offerInputs.GetProperty("name").GetString()!,
    Uti = offerInputs.GetProperty("uti").GetString()!,
    Size = content.Length,
    Sha256 = Convert.ToHexStringLower(SHA256.HashData(content)),
    Landing = new NormalizedPoint
    {
        X = offerInputs.GetProperty("landing").GetProperty("x").GetDouble(),
        Y = offerInputs.GetProperty("landing").GetProperty("y").GetDouble(),
    },
    Velocity = new Vector2
    {
        Dx = offerInputs.GetProperty("velocity").GetProperty("dx").GetDouble(),
        Dy = offerInputs.GetProperty("velocity").GetProperty("dy").GetDouble(),
    },
};
check.Records(session.GetProperty("records"), sessionKeys,
[
    Message.Create(MessageType.Offer, offer),
    Message.Create(MessageType.Accept, new AcceptHeader { Id = id, ResumeOffset = 0 }),
    Message.Create(MessageType.Chunk, new ChunkHeader { Id = id, Offset = 0 }, content),
    Message.Create(MessageType.Complete, new IdHeader { Id = id }),
    Message.Create(MessageType.Ack, new AckHeader { Id = id, Offset = content.Length, Complete = true }),
], "session");

// Plaintext refusals
foreach (var refusal in root.GetProperty("refusals").GetProperty("messages").EnumerateArray())
{
    check.Handshake(refusal, "refusal", Message.Error(refusal.GetProperty("step").GetString()!));
}

// More verification codes
foreach (var code in root.GetProperty("verificationCodes").GetProperty("cases").EnumerateArray())
{
    check.Code(code, Hex(code, "transcriptHash"), "extra code " + code.GetProperty("code").GetString());
}

// Framing: every frame in the file, read back from one stream
var frames = new List<byte[]>();
foreach (var section in new[] { pairing, session })
{
    frames.AddRange(section.GetProperty("messages").EnumerateArray().Select(m => Hex(m, "frame")));
    frames.AddRange(section.GetProperty("records").EnumerateArray().Select(r => Hex(r, "frame")));
}
using (var stream = new MemoryStream(frames.SelectMany(f => f).ToArray()))
{
    var reader = new RecordReader(stream);
    foreach (var frame in frames)
    {
        var record = await reader.ReadAsync();
        check.That(record is { } r && r.Span.SequenceEqual(frame.AsSpan(Framing.PrefixLength)), "framed record read back");
    }
    check.That(await reader.ReadAsync() is null, "clean end of stream");
}
await check.RefusesAsync([0, 0, 0, 0], "frame length 0");
await check.RefusesAsync([0x00, 0x04, 0x93, 0xE1, 1], "frame length 300,001");
await check.RefusesAsync([0xFF, 0xFF, 0xFF, 0xFF, 1], "frame length 2^32 - 1");
await check.RefusesAsync([0, 0, 0, 10, 1, 2, 3], "frame cut short");
await check.RefusesAsync([0, 0], "prefix cut short");

// Must reject: messages
var mustReject = root.GetProperty("mustReject");
foreach (var item in mustReject.GetProperty("messages").GetProperty("cases").EnumerateArray())
{
    var bytes = Hex(item, "message");
    check.Refuses<ProtocolViolationException>(() => Message.Decode(bytes), "message " + item.GetProperty("case").GetString());
}

// Must reject: records, at the given counter after the genuine records before it
var genuine = session.GetProperty("records").EnumerateArray()
    .GroupBy(r => r.GetProperty("direction").GetString()!)
    .ToDictionary(g => g.Key, g => g.Select(r => Hex(r, "record")).ToArray());
foreach (var item in mustReject.GetProperty("records").GetProperty("cases").EnumerateArray())
{
    var direction = item.GetProperty("direction").GetString()!;
    var name = "record " + item.GetProperty("case").GetString();
    using var cipher = new RecordCipher(direction == "initiatorToResponder" ? sessionKeys.InitiatorToResponder : sessionKeys.ResponderToInitiator);
    try
    {
        foreach (var earlier in genuine[direction].Take(item.GetProperty("counter").GetInt32()))
        {
            cipher.Open(earlier);
        }
    }
    catch (FlickProtocolException)
    {
        check.That(false, name + " (a genuine record before it failed to open)");
        continue;
    }
    var record = Hex(item, "record");
    check.Refuses<ProtocolViolationException>(() => cipher.Open(record), name);
}

// Must reject: public keys, as either key from either side
var zeros = new byte[32];
foreach (var item in mustReject.GetProperty("publicKeys").GetProperty("cases").EnumerateArray())
{
    var raw = Hex(item, "publicKey");
    var name = "public key " + item.GetProperty("case").GetString();
    check.Refuses<FlickProtocolException>(() => Responder(peerStatic: raw, peerEphemeral: sessionEI.ExportPublicKey()), name + " as sI");
    check.Refuses<FlickProtocolException>(() => Responder(peerStatic: sI.ExportPublicKey(), peerEphemeral: raw), name + " as eI");
    check.Refuses<FlickProtocolException>(() => Initiator(peerStatic: raw, peerEphemeral: sessionER.ExportPublicKey()), name + " as sR");
    check.Refuses<FlickProtocolException>(() => Initiator(peerStatic: sR.ExportPublicKey(), peerEphemeral: raw), name + " as eR");
}

void Responder(byte[] peerStatic, byte[] peerEphemeral)
{
    using var initiatorStatic = HandshakeCrypto.ImportPeerKey(peerStatic);
    using var initiatorEphemeral = HandshakeCrypto.ImportPeerKey(peerEphemeral);
    using var keys = HandshakeCrypto.ResponderKeys(sR, sessionER, initiatorStatic, initiatorEphemeral, zeros);
}

void Initiator(byte[] peerStatic, byte[] peerEphemeral)
{
    using var responderStatic = HandshakeCrypto.ImportPeerKey(peerStatic);
    using var responderEphemeral = HandshakeCrypto.ImportPeerKey(peerEphemeral);
    using var keys = HandshakeCrypto.InitiatorKeys(sI, sessionEI, responderStatic, responderEphemeral, zeros);
}

pairKeys.Dispose();
sessionKeys.Dispose();
Console.WriteLine($"{Environment.OSVersion.Platform} {System.Runtime.InteropServices.RuntimeInformation.OSDescription}, .NET {Environment.Version}");
Console.WriteLine($"{check.Count} checks, {check.Failures} mismatches");
return check.Failures == 0 ? 0 : 1;

static class VectorJson
{
    /// <summary>A lowercase hex field as bytes.</summary>
    public static byte[] Hex(JsonElement element, string name) => Convert.FromHexString(element.GetProperty(name).GetString()!);
}

/// <summary>Counts checks and reports each mismatch by name.</summary>
sealed class Checker
{
    public int Count { get; private set; }
    public int Failures { get; private set; }

    public void That(bool ok, string what)
    {
        Count++;
        if (!ok)
        {
            Failures++;
            Console.WriteLine($"MISMATCH {what}");
        }
    }

    /// <summary>The action must throw <typeparamref name="T"/> (or a subclass) and nothing else.</summary>
    public void Refuses<T>(Action action, string what) where T : Exception
    {
        Count++;
        try
        {
            action();
            Failures++;
            Console.WriteLine($"NOT REFUSED {what}");
        }
        catch (T)
        {
        }
        catch (Exception error)
        {
            Failures++;
            Console.WriteLine($"WRONG EXCEPTION {what}: {error.GetType().Name}: {error.Message}");
        }
    }

    /// <summary>Reading one record from <paramref name="bytes"/> must throw a protocol violation.</summary>
    public async Task RefusesAsync(byte[] bytes, string what)
    {
        Count++;
        try
        {
            await new RecordReader(new MemoryStream(bytes)).ReadAsync();
            Failures++;
            Console.WriteLine($"NOT REFUSED {what}");
        }
        catch (ProtocolViolationException)
        {
        }
        catch (Exception error)
        {
            Failures++;
            Console.WriteLine($"WRONG EXCEPTION {what}: {error.GetType().Name}: {error.Message}");
        }
    }

    /// <summary>A fixed private key; its public half must match the file.</summary>
    public X25519DiffieHellman Key(JsonElement pair, string name)
    {
        var key = X25519DiffieHellman.ImportPrivateKey(Hex(pair, "private"));
        That(key.ExportPublicKey().AsSpan().SequenceEqual(Hex(pair, "public")), name + " public key");
        return key;
    }

    /// <summary>
    /// A plaintext handshake message: it decodes, re-encodes to the same bytes and frame, and its header
    /// carries exactly the fields of <paramref name="expected"/>. Returns the wire bytes for the transcript.
    /// </summary>
    public byte[] Handshake(JsonElement item, string section, Message expected)
    {
        var step = $"{section} {item.GetProperty("step").GetString()}";
        var bytes = Hex(item, "message");
        Message decoded;
        try
        {
            decoded = Message.Decode(bytes);
        }
        catch (FlickProtocolException error)
        {
            That(false, $"{step} decode ({error.Message})");
            return bytes;
        }
        That((int)decoded.Type == item.GetProperty("type").GetInt32() && decoded.Type == expected.Type, step + " type");
        That(decoded.Header.Span.SequenceEqual(Encoding.UTF8.GetBytes(item.GetProperty("header").GetString()!)), step + " header text");
        That(decoded.Encode().AsSpan().SequenceEqual(bytes), step + " re-encodes");
        That(Framing.Frame(bytes).AsSpan().SequenceEqual(Hex(item, "frame")), step + " frame");
        That(SameMessage(decoded, expected), step + " fields");
        return bytes;
    }

    /// <summary>The three DH results and both sides' directional keys.</summary>
    public SessionKeys Keys(JsonElement keys, X25519DiffieHellman sI, X25519DiffieHellman eI,
        X25519DiffieHellman sR, X25519DiffieHellman eR, byte[] transcript, string section)
    {
        That(eI.DeriveRawSecretAgreement(eR).AsSpan().SequenceEqual(Hex(keys, "eIeR")), section + " eIeR");
        That(sI.DeriveRawSecretAgreement(eR).AsSpan().SequenceEqual(Hex(keys, "sIeR")), section + " sIeR");
        That(eI.DeriveRawSecretAgreement(sR).AsSpan().SequenceEqual(Hex(keys, "eIsR")), section + " eIsR");

        // Peer keys arrive as raw bytes on the wire, so import them as a receiver would.
        using var peerSR = HandshakeCrypto.ImportPeerKey(sR.ExportPublicKey());
        using var peerER = HandshakeCrypto.ImportPeerKey(eR.ExportPublicKey());
        using var peerSI = HandshakeCrypto.ImportPeerKey(sI.ExportPublicKey());
        using var peerEI = HandshakeCrypto.ImportPeerKey(eI.ExportPublicKey());
        using var initiator = HandshakeCrypto.InitiatorKeys(sI, eI, peerSR, peerER, transcript);
        var responder = HandshakeCrypto.ResponderKeys(sR, eR, peerSI, peerEI, transcript);
        var i2r = Hex(keys, "initiatorToResponder");
        var r2i = Hex(keys, "responderToInitiator");
        That(initiator.InitiatorToResponder.SequenceEqual(i2r) && initiator.ResponderToInitiator.SequenceEqual(r2i), section + " initiator's keys");
        That(responder.InitiatorToResponder.SequenceEqual(i2r) && responder.ResponderToInitiator.SequenceEqual(r2i), section + " responder's keys");
        return responder;
    }

    public void Code(JsonElement item, byte[] transcript, string what)
    {
        var output = HKDF.DeriveKey(HashAlgorithmName.SHA256, transcript, 4, salt: [], Encoding.ASCII.GetBytes(HandshakeCrypto.VerificationCodeInfo));
        That(output.AsSpan().SequenceEqual(Hex(item, "hkdfOutput")), what + " HKDF output");
        That(HandshakeCrypto.VerificationCode(transcript) == item.GetProperty("code").GetString(), what);
    }

    /// <summary>
    /// Encrypted records in wire order: counters and nonces, sealing gives the same record, a separate
    /// cipher opens it, and the message inside carries exactly the fields of the expected message.
    /// </summary>
    public void Records(JsonElement records, SessionKeys keys, Message[] expected, string section)
    {
        using var sendToResponder = new RecordCipher(keys.InitiatorToResponder);
        using var sendToInitiator = new RecordCipher(keys.ResponderToInitiator);
        using var openAtResponder = new RecordCipher(keys.InitiatorToResponder);
        using var openAtInitiator = new RecordCipher(keys.ResponderToInitiator);
        var index = 0;
        foreach (var item in records.EnumerateArray())
        {
            var step = $"{section} {item.GetProperty("step").GetString()}";
            var toResponder = item.GetProperty("direction").GetString() == "initiatorToResponder";
            var sender = toResponder ? sendToResponder : sendToInitiator;
            var receiver = toResponder ? openAtResponder : openAtInitiator;

            That((ulong)item.GetProperty("counter").GetInt64() == sender.Counter, step + " counter");
            That(RecordCipher.Nonce(sender.Counter).AsSpan().SequenceEqual(Hex(item, "nonce")), step + " nonce");
            var plaintext = Hex(item, "plaintext");
            var record = Hex(item, "record");
            That(sender.Seal(plaintext).AsSpan().SequenceEqual(record), step + " seal");
            byte[] opened;
            try
            {
                opened = receiver.Open(record);
            }
            catch (FlickProtocolException error)
            {
                // The receiving counter stays put, so later records this way fail too.
                That(false, $"{step} open ({error.Message})");
                index++;
                continue;
            }
            That(opened.AsSpan().SequenceEqual(plaintext), step + " open");
            That(Framing.Frame(record).AsSpan().SequenceEqual(Hex(item, "frame")), step + " frame");

            Message decoded;
            try
            {
                decoded = Message.Decode(opened);
            }
            catch (FlickProtocolException error)
            {
                That(false, $"{step} decode ({error.Message})");
                index++;
                continue;
            }
            That(decoded.Header.Span.SequenceEqual(Encoding.UTF8.GetBytes(item.GetProperty("header").GetString()!)), step + " header text");
            That(decoded.Payload.Span.SequenceEqual(Hex(item, "payload")), step + " payload");
            That(index < expected.Length && SameMessage(decoded, expected[index]), step + " fields");
            index++;
        }
        That(index == expected.Length, section + " record count");
    }

    /// <summary>
    /// Same type, same payload, and the received header decodes to the same fields as the expected one:
    /// both are re-serialized here and compared, so Swift's JSON layout and UUID case don't matter.
    /// </summary>
    static bool SameMessage(Message received, Message expected)
        => received.Type == expected.Type
            && received.Payload.Span.SequenceEqual(expected.Payload.Span)
            && received.Type switch
            {
                MessageType.Hello => SameHeader<HelloHeader>(received, expected),
                MessageType.PairRequest => SameHeader<NonceHeader>(received, expected),
                MessageType.PairConfirm => SameHeader<ConfirmHeader>(received, expected),
                MessageType.Offer => SameHeader<OfferHeader>(received, expected),
                MessageType.Accept => SameHeader<AcceptHeader>(received, expected),
                MessageType.Chunk => SameHeader<ChunkHeader>(received, expected),
                MessageType.Complete or MessageType.Cancel => SameHeader<IdHeader>(received, expected),
                MessageType.Ack => SameHeader<AckHeader>(received, expected),
                MessageType.Error => SameHeader<ErrorHeader>(received, expected),
                _ => false,
            };

    static bool SameHeader<T>(Message received, Message expected) where T : IHeader<T>
        => Message.Create(received.Type, received.DecodeHeader<T>()).Header.Span.SequenceEqual(expected.Header.Span);
}
