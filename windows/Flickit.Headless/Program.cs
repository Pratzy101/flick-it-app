// flickit-headless: the Flick-it receiver without a UI (Docs/WINDOWS.md, W2a). It pairs and receives,
// printing one line per event, so flick-send can test the .NET receiver end to end.
//
//   flickit-headless [--data DIR] [--bind ADDRESS] [--port N] [--name NAME] [--pair SECONDS]
//                    [--accept-pairing] [--max-bytes N]
//
// Defaults: --data ./flickit-data, --bind 127.0.0.1 (this machine only), --port 8765, pairing closed.
// --accept-pairing confirms every code without asking: tests only, never on a shared network.
using System.Globalization;
using System.Net;
using Flickit.Core;

var options = Options.Parse(args);
if (options is null)
{
    Console.Error.WriteLine("""
        usage: flickit-headless [--data DIR] [--bind ADDRESS] [--port N] [--name NAME]
                                [--pair SECONDS] [--accept-pairing] [--max-bytes N]
        """);
    return 2;
}

var data = Path.GetFullPath(options.Data);
var storage = new ReceivedStorage(Path.Combine(data, "Received"), Path.Combine(data, "Partials"));
var trust = new FileTrustStore(Path.Combine(data, "trusted-peers.json"));
var identity = new FileIdentityStore(Path.Combine(data, "identity.key"));
var settings = new ReceiverSettings(AutoAccept: true, MaxItemBytes: options.MaxBytes, DeviceName: options.Name);
await using var receiver = new FlickReceiver(identity, trust, settings, storage);

var output = new Lock();
void Say(string line)
{
    lock (output) Console.WriteLine(line);
}

receiver.Events += e =>
{
    switch (e)
    {
        case ReceiverEvent.Listening listening:
            Say($"listening {listening.Endpoint} fp={listening.Fingerprint} name=\"{options.Name}\"");
            break;
        case ReceiverEvent.PairingRequested requested:
            Say($"pairing code {requested.Request.Code} from \"{requested.Request.PeerName}\"");
            break;
        case ReceiverEvent.PairingFinished { Peer: { } peer }:
            Say($"paired \"{peer.Name}\" fp={peer.Fingerprint}");
            break;
        case ReceiverEvent.PairingFinished finished:
            Say($"pairing failed: {finished.Failure}");
            break;
        case ReceiverEvent.OfferReceived offer:
            Say($"offer {offer.Offer.Id} {offer.Offer.Kind.ToString().ToLowerInvariant()} \"{offer.Offer.Name}\" {offer.Offer.Size} bytes "
                + $"at ({offer.Offer.Landing.X:0.00}, {offer.Offer.Landing.Y:0.00})");
            break;
        case ReceiverEvent.ItemReceived { Item.Link: { } link } linked:
            Say($"link {linked.Item.Id} {link}");
            break;
        case ReceiverEvent.ItemReceived received:
            var item = received.Item;
            var timing = item.Timing is { } t
                ? $" in {t.Total.ToString("0.000", CultureInfo.InvariantCulture)} s ({t.MegabytesPerSecond.ToString("0.0", CultureInfo.InvariantCulture)} MB/s, resumed at {t.ResumeOffset})"
                : "";
            Say($"received {item.Id} \"{item.FilePath}\" {item.Size} bytes sha256={item.Sha256}{timing}");
            break;
        case ReceiverEvent.TransferFailed failed:
            Say($"failed {failed.Id} {failed.Reason}");
            break;
        case ReceiverEvent.ConnectionEnded { SentCode: { } code } ended:
            Say($"connection ended: sent {code} ({ended.Reason})");
            break;
    }
};

receiver.PairingDecider = async (request, cancellationToken) =>
{
    if (options.AcceptPairing)
    {
        Say($"accepting code {request.Code} (--accept-pairing: test mode)");
        return true;
    }
    Say($"Does the phone show {request.Code}? Type y and Enter to pair.");
    var answer = await Console.In.ReadLineAsync(cancellationToken);
    return answer?.Trim().StartsWith('y') == true;
};

if (options.AcceptPairing) Say("WARNING: --accept-pairing confirms every code without asking. Tests only.");
receiver.Start(options.Bind, options.Port);
if (options.PairSeconds > 0)
{
    receiver.ArmPairing(TimeSpan.FromSeconds(options.PairSeconds));
    Say($"pairing open for {options.PairSeconds} s");
}

var quit = new TaskCompletionSource();
Console.CancelKeyPress += (_, e) =>
{
    e.Cancel = true;
    quit.TrySetResult();
};
using var terminate = System.Runtime.InteropServices.PosixSignalRegistration.Create(
    System.Runtime.InteropServices.PosixSignal.SIGTERM, context =>
    {
        context.Cancel = true;
        quit.TrySetResult();
    });
await quit.Task;
Say("stopping");
return 0;

sealed record Options(string Data, IPAddress Bind, int Port, string Name, int PairSeconds, bool AcceptPairing, long MaxBytes)
{
    public static Options? Parse(string[] args)
    {
        var options = new Options("flickit-data", IPAddress.Loopback, FlickService.PreferredPort, "Flick-it headless", 0, false, 4L << 30);
        for (var i = 0; i < args.Length; i++)
        {
            string Next() => i + 1 < args.Length ? args[++i] : throw new ArgumentException(args[i] + " needs a value");
            try
            {
                options = args[i] switch
                {
                    "--data" => options with { Data = Next() },
                    "--bind" => options with { Bind = IPAddress.Parse(Next()) },
                    "--port" => options with { Port = int.Parse(Next(), CultureInfo.InvariantCulture) },
                    "--name" => options with { Name = Next() },
                    "--pair" => options with { PairSeconds = int.Parse(Next(), CultureInfo.InvariantCulture) },
                    "--accept-pairing" => options with { AcceptPairing = true },
                    "--max-bytes" => options with { MaxBytes = long.Parse(Next(), CultureInfo.InvariantCulture) },
                    _ => throw new ArgumentException("unknown option " + args[i]),
                };
            }
            catch (Exception error) when (error is ArgumentException or FormatException or OverflowException)
            {
                Console.Error.WriteLine("error: " + error.Message);
                return null;
            }
        }
        return options;
    }
}
