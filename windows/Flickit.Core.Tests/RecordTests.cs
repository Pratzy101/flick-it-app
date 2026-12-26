using System.Security.Cryptography;

namespace Flickit.Core.Tests;

/// <summary>Records: counters in step, and every tampered, replayed, reordered or misdirected record refused.</summary>
static class RecordTests
{
    static (RecordCipher Sender, RecordCipher Receiver) Pair(byte[]? key = null)
    {
        key ??= RandomNumberGenerator.GetBytes(32);
        return (new RecordCipher(key), new RecordCipher(key));
    }

    [Test]
    public static void SealAndOpenKeepCountersInStep()
    {
        var (sender, receiver) = Pair();
        using (sender)
        using (receiver)
        {
            for (ulong i = 0; i < 3; i++)
            {
                Assert.Equal(i, sender.Counter, "sender counter");
                var plaintext = RandomNumberGenerator.GetBytes(100 + (int)i);
                var record = sender.Seal(plaintext);
                Assert.Equal(plaintext.Length + RecordCipher.TagLength, record.Length, "record length");
                Assert.Bytes(plaintext, receiver.Open(record), "plaintext");
                Assert.Equal(i + 1, receiver.Counter, "receiver counter");
            }
        }
    }

    [Test]
    public static void EmptyPlaintextSealsToATagOnly()
    {
        var (sender, receiver) = Pair();
        using (sender)
        using (receiver)
        {
            var record = sender.Seal([]);
            Assert.Equal(RecordCipher.TagLength, record.Length, "length");
            Assert.Equal(0, receiver.Open(record).Length, "opened length");
        }
    }

    [Test]
    public static void TamperedRecordsFail()
    {
        var key = RandomNumberGenerator.GetBytes(32);
        using var sender = new RecordCipher(key);
        var record = sender.Seal(RandomNumberGenerator.GetBytes(64));
        foreach (var position in new[] { 0, 31, 63, 64, record.Length - 1 })
        {
            var tampered = (byte[])record.Clone();
            tampered[position] ^= 0x01;
            using var receiver = new RecordCipher(key);
            Assert.Throws<ProtocolViolationException>(() => receiver.Open(tampered), $"bit flipped at {position}");
        }
        using var truncatedReceiver = new RecordCipher(key);
        Assert.Throws<ProtocolViolationException>(() => truncatedReceiver.Open(record.AsSpan(0, record.Length - 1)), "truncated");
    }

    [Test]
    public static void ReplayedAndReorderedRecordsFail()
    {
        var (sender, receiver) = Pair();
        using (sender)
        using (receiver)
        {
            var first = sender.Seal([1]);
            var second = sender.Seal([2]);
            Assert.Throws<ProtocolViolationException>(() => receiver.Open(second), "second before first");
            receiver.Open(first);
            Assert.Throws<ProtocolViolationException>(() => receiver.Open(first), "first again");
            receiver.Open(second);
        }
    }

    [Test]
    public static void TheOtherDirectionsKeyFails()
    {
        using var toResponder = new RecordCipher(RandomNumberGenerator.GetBytes(32));
        using var atInitiator = new RecordCipher(RandomNumberGenerator.GetBytes(32));
        Assert.Throws<ProtocolViolationException>(() => atInitiator.Open(toResponder.Seal([1, 2, 3])), "reflected record");
    }

    [Test]
    public static void ShortRecordsFail()
    {
        using var receiver = new RecordCipher(RandomNumberGenerator.GetBytes(32));
        for (var length = 0; length < RecordCipher.TagLength; length++)
        {
            Assert.Throws<ProtocolViolationException>(() => receiver.Open(new byte[length]), $"{length} bytes");
        }
    }

    [Test]
    public static void AFailedOpenLeavesTheCounterAlone()
    {
        var (sender, receiver) = Pair();
        using (sender)
        using (receiver)
        {
            var record = sender.Seal([7]);
            var tampered = (byte[])record.Clone();
            tampered[^1] ^= 1;
            Assert.Throws<ProtocolViolationException>(() => receiver.Open(tampered), "tampered");
            Assert.Equal(0UL, receiver.Counter, "counter after failure");
            Assert.Bytes([7], receiver.Open(record), "genuine record still opens");
        }
    }

    [Test]
    public static void NonceIsFourZeroBytesAndTheBigEndianCounter()
        => Assert.Bytes(Convert.FromHexString("000000000102030405060708"), RecordCipher.Nonce(0x0102030405060708));

    /// <summary>The span overloads must not allocate chunk-sized buffers: the chunk path stays flat.</summary>
    [Test]
    public static void TheChunkPathAllocatesNoChunkSizedBuffers()
    {
        var (sender, receiver) = Pair();
        using (sender)
        using (receiver)
        {
            var plaintext = RandomNumberGenerator.GetBytes(ProtocolLimits.ChunkSize);
            var record = new byte[plaintext.Length + RecordCipher.TagLength];
            var opened = new byte[plaintext.Length];
            sender.Seal(plaintext, record);
            receiver.Open(record, opened);

            const int rounds = 50;
            var before = GC.GetAllocatedBytesForCurrentThread();
            for (var i = 0; i < rounds; i++)
            {
                sender.Seal(plaintext, record);
                receiver.Open(record, opened);
            }
            var perRound = (GC.GetAllocatedBytesForCurrentThread() - before) / rounds;
            Assert.True(perRound < 1024, $"{perRound} bytes allocated per 256 KiB seal and open");
            Assert.Bytes(plaintext, opened, "round trip");
        }
    }
}
