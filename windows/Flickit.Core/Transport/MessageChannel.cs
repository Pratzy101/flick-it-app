using System.Net.Sockets;

namespace Flickit.Core;

/// <summary>
/// Messages over a framed stream: plaintext during the handshake, sealed afterwards. One task may
/// send while another receives. Sending and receiving reuse fixed buffers, so the chunk path
/// allocates nothing; a received message is valid only until the next receive.
/// </summary>
public sealed class MessageChannel(Stream stream) : IDisposable
{
    readonly RecordReader reader = new(stream);
    readonly SemaphoreSlim sendLock = new(1, 1);
    readonly byte[] encodeBuffer = new byte[ProtocolLimits.MaxRecordLength];
    readonly byte[] frameBuffer = new byte[Framing.PrefixLength + ProtocolLimits.MaxRecordLength];
    readonly byte[] openBuffer = new byte[ProtocolLimits.MaxRecordLength];
    RecordCipher? sendCipher;
    RecordCipher? receiveCipher;
    int closed;

    public bool IsEncrypted => Volatile.Read(ref sendCipher) is not null;

    /// <summary>A received message and its plaintext bytes (for transcripts). Both point into a reused buffer.</summary>
    public readonly record struct Received(Message Message, ReadOnlyMemory<byte> Raw);

    public void EnableEncryption(ReadOnlySpan<byte> sendKey, ReadOnlySpan<byte> receiveKey)
    {
        Volatile.Write(ref receiveCipher, new RecordCipher(receiveKey));
        Volatile.Write(ref sendCipher, new RecordCipher(sendKey));
    }

    /// <summary>Sends one message. With <paramref name="keepPlaintext"/>, returns a copy of its encoded bytes.</summary>
    public async Task<byte[]?> SendAsync(Message message, bool keepPlaintext = false, CancellationToken cancellationToken = default)
    {
        await sendLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            // Seal and write under one lock, so the counter order is the wire order.
            var plainLength = message.EncodeTo(encodeBuffer);
            var plaintext = keepPlaintext ? encodeBuffer.AsSpan(0, plainLength).ToArray() : null;
            int recordLength;
            if (sendCipher is { } cipher)
            {
                recordLength = cipher.Seal(encodeBuffer.AsSpan(0, plainLength), frameBuffer.AsSpan(Framing.PrefixLength));
            }
            else
            {
                encodeBuffer.AsSpan(0, plainLength).CopyTo(frameBuffer.AsSpan(Framing.PrefixLength));
                recordLength = plainLength;
            }
            Framing.WritePrefix(frameBuffer, recordLength);
            await stream.WriteAsync(frameBuffer.AsMemory(0, Framing.PrefixLength + recordLength), cancellationToken).ConfigureAwait(false);
            await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
            return plaintext;
        }
        catch (Exception error) when (error is IOException or ObjectDisposedException)
        {
            throw new ConnectionClosedException();
        }
        finally
        {
            sendLock.Release();
        }
    }

    /// <summary>Receives one message. A timeout closes the channel: a silent peer is a dead peer.</summary>
    public async Task<Received> ReceiveAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        if (timeout is { } limit) deadline.CancelAfter(limit);
        ReadOnlyMemory<byte>? record;
        try
        {
            record = await reader.ReadAsync(deadline.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            Close();
            throw new PeerTimeoutException();
        }
        catch (Exception error) when (error is IOException or ObjectDisposedException)
        {
            throw new ConnectionClosedException();
        }
        if (record is not { } bytes) throw new ConnectionClosedException();

        ReadOnlyMemory<byte> plaintext = bytes;
        if (receiveCipher is { } cipher)
        {
            plaintext = openBuffer.AsMemory(0, cipher.Open(bytes.Span, openBuffer));
        }
        return new Received(Message.Decode(plaintext), plaintext);
    }

    /// <summary>Receives one message of <paramref name="type"/>. An <c>error</c> message throws <see cref="RemoteErrorException"/>.</summary>
    public async Task<Received> ExpectAsync(MessageType type, TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        var received = await ReceiveAsync(timeout, cancellationToken).ConfigureAwait(false);
        if (received.Message.Type == MessageType.Error)
        {
            throw new RemoteErrorException(received.Message.DecodeHeader<ErrorHeader>().Code);
        }
        if (received.Message.Type != type)
        {
            throw new ProtocolViolationException($"expected {type}, got {received.Message.Type}");
        }
        return received;
    }

    /// <summary>How long <see cref="SendErrorAndCloseAsync"/> waits for the peer to stop sending before closing.</summary>
    public static readonly TimeSpan LingerTime = TimeSpan.FromSeconds(2);

    /// <summary>Best-effort error report, then a graceful close. Never throws.</summary>
    public async Task SendErrorAndCloseAsync(string code, long? limit = null)
    {
        var sent = false;
        try
        {
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(2));
            await SendAsync(Message.Error(code, limit), cancellationToken: deadline.Token).ConfigureAwait(false);
            sent = true;
        }
        catch (Exception)
        {
            // The peer may be gone already.
        }
        if (sent) await LingerAsync().ConfigureAwait(false);
        Close();
    }

    /// <summary>
    /// Half-closes (FIN after the error) and discards what the peer is still sending, until it hangs up
    /// or <see cref="LingerTime"/> passes. Closing a socket with unread input makes the OS send a reset,
    /// and on a reset the peer's stack (notably Windows) drops the error it had already received.
    /// </summary>
    async Task LingerAsync()
    {
        try
        {
            if (stream is NetworkStream network) network.Socket.Shutdown(SocketShutdown.Send);
            using var deadline = new CancellationTokenSource(LingerTime);
            var scratch = new byte[16 * 1024];
            while (await stream.ReadAsync(scratch, deadline.Token).ConfigureAwait(false) > 0)
            {
            }
        }
        catch (Exception)
        {
            // Timeout, reset or a concurrent Close: either way, closing now is all that's left.
        }
    }

    /// <summary>Closes the stream, which fails any pending receive. Safe from any thread.</summary>
    public void Close()
    {
        if (Interlocked.Exchange(ref closed, 1) == 0) stream.Dispose();
    }

    /// <summary>Closes and wipes. Call once nothing uses the channel any more.</summary>
    public void Dispose()
    {
        Close();
        sendCipher?.Dispose();
        receiveCipher?.Dispose();
        reader.Clear();
        Array.Clear(openBuffer);
        Array.Clear(encodeBuffer);
        Array.Clear(frameBuffer);
        sendLock.Dispose();
    }
}
