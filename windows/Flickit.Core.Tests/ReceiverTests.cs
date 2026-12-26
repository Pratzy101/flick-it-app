using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;

namespace Flickit.Core.Tests;

/// <summary>
/// The real <see cref="FlickReceiver"/> over loopback TCP, driven by a scripted phone, through the
/// paths the real phone never takes: refusals, lies and drops.
/// </summary>
static class ReceiverTests
{
    static readonly TimeSpan Wait = TimeSpan.FromSeconds(10);

    sealed class FixedIdentity : IIdentityStore
    {
        public X25519DiffieHellman LoadOrCreate() => X25519DiffieHellman.GenerateKey();
    }

    /// <summary>A receiver on 127.0.0.1 with its own temporary folders and an in-memory trust list.</summary>
    sealed class Rig : IAsyncDisposable
    {
        readonly string root = Directory.CreateTempSubdirectory("flickit-receiver-").FullName;
        readonly List<ReceiverEvent> events = [];
        public InMemoryTrustStore Trust { get; } = new();
        public X25519DiffieHellman PhoneKey { get; } = X25519DiffieHellman.GenerateKey();
        public FlickReceiver Receiver { get; }
        public IPEndPoint Endpoint { get; }
        public ReceivedStorage Storage { get; }

        public Rig(long maxBytes = 1L << 30)
        {
            Storage = new ReceivedStorage(Path.Combine(root, "Received"), Path.Combine(root, "Partials"));
            Receiver = new FlickReceiver(new FixedIdentity(), Trust, new ReceiverSettings(true, maxBytes, "Test PC"), Storage);
            Receiver.Events += e =>
            {
                lock (events) events.Add(e);
            };
            Endpoint = Receiver.Start(IPAddress.Loopback, 0);
        }

        public void PrePair() => Trust.Add(new TrustedPeer("Test Phone", PhoneKey.ExportPublicKey(), DateTimeOffset.UtcNow));

        public Task<TestPhone> ConnectAsync() => TestPhone.ConnectAsync(Endpoint, PhoneKey);

        public string[] ReceivedFiles => Directory.Exists(Storage.Folder) ? Directory.GetFiles(Storage.Folder) : [];

        public T[] Events<T>() where T : ReceiverEvent
        {
            lock (events) return [.. events.OfType<T>()];
        }

        public async ValueTask DisposeAsync()
        {
            await Receiver.DisposeAsync();
            PhoneKey.Dispose();
            Directory.Delete(root, recursive: true);
        }
    }

    /// <summary>A minimal initiator: the phone's side of the handshake and transfer, written from the spec.</summary>
    sealed class TestPhone : IDisposable
    {
        readonly TcpClient client;
        readonly X25519DiffieHellman identity;
        public MessageChannel Channel { get; }

        TestPhone(TcpClient client, X25519DiffieHellman identity)
        {
            this.client = client;
            this.identity = identity;
            Channel = new MessageChannel(client.GetStream());
        }

        public static async Task<TestPhone> ConnectAsync(IPEndPoint endpoint, X25519DiffieHellman identity)
        {
            var client = new TcpClient { NoDelay = true };
            await client.ConnectAsync(endpoint);
            return new TestPhone(client, identity);
        }

        /// <summary>Pairing steps 1 to 6, then our answer. Returns the code this side computed.</summary>
        public async Task<string> PairAsync(bool answer)
        {
            using var ephemeral = X25519DiffieHellman.GenerateKey();
            var m1 = await Channel.SendAsync(Message.Create(MessageType.Hello, new HelloHeader
            {
                V = 1, Mode = HandshakeMode.Pair, Name = "Test Phone", S = identity.ExportPublicKey(), E = ephemeral.ExportPublicKey(),
            }), keepPlaintext: true);
            var (replyMessage, raw2) = await Channel.ExpectAsync(MessageType.Hello, Wait);
            var reply = replyMessage.DecodeHeader<HelloHeader>();
            var m2 = raw2.ToArray();
            var nI = RandomNumberGenerator.GetBytes(32);
            var m3 = await Channel.SendAsync(Message.Create(MessageType.PairRequest, new NonceHeader { N = nI }), keepPlaintext: true);
            var (nonceMessage, raw4) = await Channel.ExpectAsync(MessageType.PairRequest, Wait);
            var nR = nonceMessage.DecodeHeader<NonceHeader>().N;
            var m4 = raw4.ToArray();
            var expected = HandshakeCrypto.Commitment(reply.S, reply.E, identity.ExportPublicKey(), ephemeral.ExportPublicKey(), nR);
            Assert.Bytes(expected, reply.Commit, "the receiver's commitment holds");

            var transcript = HandshakeCrypto.TranscriptHash(HandshakeCrypto.PairLabel, m1!, m2, m3!, m4);
            using var sR = HandshakeCrypto.ImportPeerKey(reply.S);
            using var eR = HandshakeCrypto.ImportPeerKey(reply.E);
            using (var keys = HandshakeCrypto.InitiatorKeys(identity, ephemeral, sR, eR, transcript))
            {
                Channel.EnableEncryption(keys.InitiatorToResponder, keys.ResponderToInitiator);
            }
            await Channel.SendAsync(Message.Create(MessageType.PairConfirm, new ConfirmHeader { Ok = answer }));
            return HandshakeCrypto.VerificationCode(transcript);
        }

        public async Task<bool> ReceiverAnswerAsync()
            => (await Channel.ExpectAsync(MessageType.PairConfirm, Wait)).Message.DecodeHeader<ConfirmHeader>().Ok;

        public async Task OpenSessionAsync()
        {
            using var ephemeral = X25519DiffieHellman.GenerateKey();
            var m1 = await Channel.SendAsync(Message.Create(MessageType.Hello, new HelloHeader
            {
                V = 1, Mode = HandshakeMode.Session, Name = "Test Phone", S = identity.ExportPublicKey(), E = ephemeral.ExportPublicKey(),
            }), keepPlaintext: true);
            var (replyMessage, raw2) = await Channel.ExpectAsync(MessageType.Hello, Wait);
            var reply = replyMessage.DecodeHeader<HelloHeader>();
            var transcript = HandshakeCrypto.TranscriptHash(HandshakeCrypto.SessionLabel, m1!, raw2.ToArray());
            using var sR = HandshakeCrypto.ImportPeerKey(reply.S);
            using var eR = HandshakeCrypto.ImportPeerKey(reply.E);
            using var keys = HandshakeCrypto.InitiatorKeys(identity, ephemeral, sR, eR, transcript);
            Channel.EnableEncryption(keys.InitiatorToResponder, keys.ResponderToInitiator);
        }

        /// <summary>Offers a file and returns the receiver's resume offset.</summary>
        public async Task<long> OfferAsync(Guid id, byte[] content, string? sha256 = null, string name = "file.bin")
        {
            await Channel.SendAsync(Message.Create(MessageType.Offer, new OfferHeader
            {
                Id = id, Kind = ItemKind.Document, Name = name, Uti = "public.data", Size = content.Length,
                Sha256 = sha256 ?? Convert.ToHexStringLower(SHA256.HashData(content)),
                Landing = new NormalizedPoint { X = 0.5, Y = 0.5 }, Velocity = new Vector2 { Dx = 0, Dy = -2 },
            }));
            var accept = (await Channel.ExpectAsync(MessageType.Accept, Wait)).Message.DecodeHeader<AcceptHeader>();
            Assert.Equal(id, accept.Id, "accepted id");
            return accept.ResumeOffset;
        }

        public async Task SendChunksAsync(Guid id, byte[] content, long from, long to)
        {
            for (var offset = from; offset < to; offset += ProtocolLimits.ChunkSize)
            {
                var length = (int)Math.Min(ProtocolLimits.ChunkSize, to - offset);
                await Channel.SendAsync(Message.Create(MessageType.Chunk, new ChunkHeader { Id = id, Offset = offset },
                    content.AsMemory((int)offset, length)));
            }
        }

        /// <summary>Sends complete and reads acks until the final one.</summary>
        public async Task<AckHeader> CompleteAsync(Guid id)
        {
            await Channel.SendAsync(Message.Create(MessageType.Complete, new IdHeader { Id = id }));
            while (true)
            {
                var ack = (await Channel.ExpectAsync(MessageType.Ack, Wait)).Message.DecodeHeader<AckHeader>();
                if (ack.Complete) return ack;
            }
        }

        public async Task WriteRawAsync(byte[] frame) => await client.GetStream().WriteAsync(frame);

        public void Dispose()
        {
            Channel.Dispose();
            client.Dispose();
        }
    }

    static async Task<string> RefusalAsync(Func<Task> action, string what)
        => (await Assert.ThrowsAsync<RemoteErrorException>(action, what)).Code;

    [Test]
    public static async Task PairingPinsThePhoneWhenBothAgreeAndTheCodesMatch()
    {
        await using var rig = new Rig();
        string? shown = null;
        rig.Receiver.PairingDecider = (request, _) =>
        {
            shown = request.Code;
            return Task.FromResult(true);
        };
        rig.Receiver.ArmPairing(TimeSpan.FromMinutes(1));
        using var phone = await rig.ConnectAsync();
        var code = await phone.PairAsync(answer: true);
        Assert.True(await phone.ReceiverAnswerAsync(), "the receiver says yes");
        Assert.Equal(code, shown, "both screens show the same code");
        Assert.True(rig.Trust.Find(rig.PhoneKey.ExportPublicKey()) is not null, "phone pinned");
    }

    [Test]
    public static async Task EitherSaysNoAndNothingIsPinned()
    {
        foreach (var (receiverSays, phoneSays) in new[] { (false, true), (true, false) })
        {
            await using var rig = new Rig();
            rig.Receiver.PairingDecider = (_, _) => Task.FromResult(receiverSays);
            rig.Receiver.ArmPairing(TimeSpan.FromMinutes(1));
            using var phone = await rig.ConnectAsync();
            await phone.PairAsync(answer: phoneSays);
            try
            {
                Assert.True(!await phone.ReceiverAnswerAsync(), "the receiver doesn't say yes");
            }
            catch (FlickProtocolException)
            {
                // Closed or an error instead of a "no": also not a yes.
            }
            Assert.Equal(0, rig.Trust.Peers().Count, $"receiver {receiverSays}, phone {phoneSays}: nothing pinned");
        }
    }

    [Test]
    public static async Task PairingIsRefusedWhenTheWindowIsClosed()
    {
        await using var rig = new Rig();
        using var phone = await rig.ConnectAsync();
        Assert.Equal(WireErrorCodes.PairingClosed, await RefusalAsync(() => phone.PairAsync(true), "pairing"), "code");
    }

    [Test]
    public static async Task AnUnpairedPhoneCannotOpenASession()
    {
        await using var rig = new Rig();
        using var phone = await rig.ConnectAsync();
        Assert.Equal(WireErrorCodes.NotPaired, await RefusalAsync(phone.OpenSessionAsync, "session"), "code");
    }

    [Test]
    public static async Task AFileOfSeveralChunksLandsIntactWithAcks()
    {
        await using var rig = new Rig();
        rig.PrePair();
        using var phone = await rig.ConnectAsync();
        await phone.OpenSessionAsync();
        var content = RandomNumberGenerator.GetBytes(9 * 1024 * 1024);
        var id = Guid.NewGuid();
        Assert.Equal(0L, await phone.OfferAsync(id, content, name: "big.bin"), "starts at 0");
        await phone.SendChunksAsync(id, content, 0, content.Length);
        var ack = await phone.CompleteAsync(id);
        Assert.Equal((long)content.Length, ack.Offset, "final ack covers everything");
        var saved = rig.ReceivedFiles.Single();
        Assert.Equal("big.bin", Path.GetFileName(saved), "name");
        Assert.Bytes(SHA256.HashData(content), SHA256.HashData(File.ReadAllBytes(saved)), "digest");
    }

    [Test]
    public static async Task OneConnectionCarriesSeveralItemsAndALink()
    {
        await using var rig = new Rig();
        rig.PrePair();
        using var phone = await rig.ConnectAsync();
        await phone.OpenSessionAsync();
        for (var i = 0; i < 3; i++)
        {
            var content = RandomNumberGenerator.GetBytes(1000 + i);
            var id = Guid.NewGuid();
            await phone.OfferAsync(id, content, name: $"item{i}.bin");
            await phone.SendChunksAsync(id, content, 0, content.Length);
            await phone.CompleteAsync(id);
        }
        var linkId = Guid.NewGuid();
        await phone.Channel.SendAsync(Message.Create(MessageType.Offer, new OfferHeader
        {
            Id = linkId, Kind = ItemKind.Link, Name = "x", Uti = "public.url", Size = 0, Sha256 = new string('0', 64),
            Landing = new NormalizedPoint { X = 0.5, Y = 0.5 }, Velocity = new Vector2 { Dx = 0, Dy = 0 }, Url = "https://example.com/a",
        }));
        await phone.Channel.ExpectAsync(MessageType.Accept, Wait);
        await phone.CompleteAsync(linkId);
        Assert.Equal(3, rig.ReceivedFiles.Length, "three files");
        Assert.True(rig.Events<ReceiverEvent.ItemReceived>().Any(e => e.Item.Link?.AbsoluteUri == "https://example.com/a"), "the link");
    }

    [Test]
    public static async Task AnOutOfOrderChunkEndsTheConnection()
    {
        await using var rig = new Rig();
        rig.PrePair();
        using var phone = await rig.ConnectAsync();
        await phone.OpenSessionAsync();
        var content = RandomNumberGenerator.GetBytes(1000);
        var id = Guid.NewGuid();
        await phone.OfferAsync(id, content);
        await phone.SendChunksAsync(id, content, 10, content.Length);
        Assert.Equal(WireErrorCodes.ProtocolError, await RefusalAsync(() => phone.CompleteAsync(id), "out of order"), "code");
        Assert.Equal(0, rig.ReceivedFiles.Length, "nothing saved");
    }

    [Test]
    public static async Task ALyingDigestIsCaughtAndThePartialDiscarded()
    {
        await using var rig = new Rig();
        rig.PrePair();
        using var phone = await rig.ConnectAsync();
        await phone.OpenSessionAsync();
        var content = RandomNumberGenerator.GetBytes(5000);
        var id = Guid.NewGuid();
        await phone.OfferAsync(id, content, sha256: new string('a', 64));
        await phone.SendChunksAsync(id, content, 0, content.Length);
        Assert.Equal(WireErrorCodes.HashMismatch, await RefusalAsync(() => phone.CompleteAsync(id), "lying digest"), "code");
        Assert.Equal(0, rig.ReceivedFiles.Length, "nothing saved");
        Assert.True(!Directory.Exists(rig.Storage.Partials) || Directory.GetFiles(rig.Storage.Partials).Length == 0, "partial discarded");
    }

    [Test]
    public static async Task AnOversizeOfferIsRefusedWithTheLimit()
    {
        await using var rig = new Rig(maxBytes: 1000);
        rig.PrePair();
        using var phone = await rig.ConnectAsync();
        await phone.OpenSessionAsync();
        Assert.Equal(WireErrorCodes.TooLarge,
            await RefusalAsync(() => phone.OfferAsync(Guid.NewGuid(), new byte[1001]), "oversize"), "code");
    }

    [Test]
    public static async Task ADroppedTransferResumesOnANewConnection()
    {
        await using var rig = new Rig();
        rig.PrePair();
        var content = RandomNumberGenerator.GetBytes(3 * ProtocolLimits.ChunkSize + 123);
        var half = 2L * ProtocolLimits.ChunkSize;
        using (var first = await rig.ConnectAsync())
        {
            await first.OpenSessionAsync();
            var id = Guid.NewGuid();
            await first.OfferAsync(id, content);
            await first.SendChunksAsync(id, content, 0, half);
        }
        // The first connection is gone; a new one from the same phone takes over and resumes.
        using var second = await rig.ConnectAsync();
        await second.OpenSessionAsync();
        var again = Guid.NewGuid();
        var resumeAt = await second.OfferAsync(again, content);
        Assert.True(resumeAt > 0 && resumeAt <= half, $"resumes from the partial ({resumeAt})");
        await second.SendChunksAsync(again, content, resumeAt, content.Length);
        await second.CompleteAsync(again);
        Assert.Bytes(SHA256.HashData(content), SHA256.HashData(File.ReadAllBytes(rig.ReceivedFiles.Single())), "digest");
    }

    [Test]
    public static async Task GarbageBeforeTheHandshakeIsRefused()
    {
        await using var rig = new Rig();
        using var phone = await rig.ConnectAsync();
        await phone.WriteRawAsync(Framing.Frame([0xFF, 0, 0, 0, 2, (byte)'{', (byte)'}']));
        Assert.Equal(WireErrorCodes.ProtocolError, await RefusalAsync(() => phone.Channel.ExpectAsync(MessageType.Hello, Wait), "garbage"), "code");
    }
}
