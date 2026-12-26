using System.Text;

namespace Flickit.Core.Tests;

/// <summary>Header JSON: what Swift sends decodes, and wrong shapes are refused as Swift refuses them.</summary>
static class HeaderTests
{
    static readonly string Key = Convert.ToBase64String(Enumerable.Range(1, 32).Select(i => (byte)i).ToArray());

    static Message Hello(string json) => new(MessageType.Hello, Encoding.UTF8.GetBytes(json));

    static string HelloJson(string? v = "1", string? mode = "\"pair\"", string? name = "\"Phone\"", string? s = null, string extra = "")
    {
        var fields = new List<string>();
        if (v is not null) fields.Add($"\"v\":{v}");
        if (mode is not null) fields.Add($"\"mode\":{mode}");
        if (name is not null) fields.Add($"\"name\":{name}");
        fields.Add($"\"s\":{s ?? $"\"{Key}\""}");
        fields.Add($"\"e\":\"{Key}\"");
        return "{" + string.Join(",", fields) + extra + "}";
    }

    [Test]
    public static void HelloRoundTripsAndOmitsAnAbsentCommit()
    {
        var hello = new HelloHeader { V = 1, Mode = HandshakeMode.Session, Name = "Test PC", S = new byte[32], E = new byte[32] };
        var message = Message.Create(MessageType.Hello, hello);
        var json = Encoding.UTF8.GetString(message.Header.Span);
        Assert.True(!json.Contains("commit", StringComparison.Ordinal), "no commit field: " + json);
        Assert.True(json.Contains("\"mode\":\"session\"", StringComparison.Ordinal), "wire name for mode: " + json);
        var decoded = Message.Decode(message.Encode()).DecodeHeader<HelloHeader>();
        Assert.Equal(HandshakeMode.Session, decoded.Mode, "mode");
        Assert.Equal("Test PC", decoded.Name, "name");
        Assert.True(decoded.Commit is null, "commit stays absent");

        var withCommit = Message.Create(MessageType.Hello, hello with { Commit = new byte[32] }).DecodeHeader<HelloHeader>();
        Assert.Equal(32, withCommit.Commit?.Length ?? 0, "commit length");
    }

    [Test]
    public static void SwiftShapedJsonDecodes()
    {
        // Sorted keys, '/' unescaped, raw UTF-8, upper-case UUID: how Swift writes it.
        var hello = Hello("{\"e\":\"" + Key + "\",\"mode\":\"pair\",\"name\":\"Tester’s iPhone\",\"s\":\"" + Key + "\",\"v\":1}")
            .DecodeHeader<HelloHeader>();
        Assert.Equal("Tester’s iPhone", hello.Name, "UTF-8 name");
        var offer = new Message(MessageType.Offer, Encoding.UTF8.GetBytes(
            "{\"id\":\"F11C1700-7E57-4000-8000-0000000000A1\",\"kind\":\"text\",\"landing\":{\"x\":0.25,\"y\":0.75}," +
            "\"name\":\"a/b.txt\",\"sha256\":\"" + new string('0', 64) + "\",\"size\":3,\"uti\":\"public.plain-text\"," +
            "\"velocity\":{\"dx\":0.5,\"dy\":-1.5}}")).DecodeHeader<OfferHeader>();
        Assert.Equal(ItemKind.Text, offer.Kind, "kind");
        Assert.Equal(Guid.Parse("f11c1700-7e57-4000-8000-0000000000a1"), offer.Id, "upper-case UUID");
        Assert.Equal(-1.5, offer.Velocity.Dy, "velocity");
        Assert.True(offer.Url is null, "no url");
    }

    [Test]
    public static void MissingRequiredFieldsAreRefused()
    {
        foreach (var json in new[] { HelloJson(v: null), HelloJson(mode: null), HelloJson(name: null) })
        {
            Assert.Throws<ProtocolViolationException>(() => Hello(json).DecodeHeader<HelloHeader>(), json);
        }
        Assert.Throws<ProtocolViolationException>(
            () => new Message(MessageType.Ack, Encoding.UTF8.GetBytes($"{{\"id\":\"{Guid.NewGuid()}\",\"offset\":1}}")).DecodeHeader<AckHeader>(),
            "ack without complete");
    }

    [Test]
    public static void NullsAreRefused()
    {
        foreach (var json in new[] { HelloJson(name: "null"), HelloJson(s: "null"), HelloJson(mode: "null") })
        {
            Assert.Throws<ProtocolViolationException>(() => Hello(json).DecodeHeader<HelloHeader>(), json);
        }
    }

    [Test]
    public static void WrongTypesAreRefused()
    {
        foreach (var json in new[]
        {
            HelloJson(v: "\"1\""), HelloJson(v: "1.5"), HelloJson(v: "true"), HelloJson(name: "5"), HelloJson(name: "[\"a\"]"),
            HelloJson(s: "5"), HelloJson(s: "\"@@@\""), HelloJson(mode: "0"), HelloJson(mode: "\"nope\""), HelloJson(mode: "{}"),
        })
        {
            Assert.Throws<ProtocolViolationException>(() => Hello(json).DecodeHeader<HelloHeader>(), json);
        }
        Assert.Throws<ProtocolViolationException>(
            () => new Message(MessageType.PairConfirm, "{\"ok\":1}"u8.ToArray()).DecodeHeader<ConfirmHeader>(), "ok as a number");
        Assert.Throws<ProtocolViolationException>(
            () => new Message(MessageType.Accept, Encoding.UTF8.GetBytes("{\"id\":\"not-a-uuid\",\"resumeOffset\":0}")).DecodeHeader<AcceptHeader>(),
            "bad UUID");
    }

    [Test]
    public static void UnknownFieldsAreIgnored()
    {
        var hello = Hello(HelloJson(extra: ",\"x\":[1,{\"y\":null}],\"future\":\"field\"")).DecodeHeader<HelloHeader>();
        Assert.Equal("Phone", hello.Name, "name");
    }

    [Test]
    public static void OfferCarriesAUrlOnlyWhenGiven()
    {
        var offer = new OfferHeader
        {
            Id = Guid.NewGuid(), Kind = ItemKind.Document, Name = "a.pdf", Uti = "com.adobe.pdf", Size = 1,
            Sha256 = new string('a', 64), Landing = new NormalizedPoint { X = 0.5, Y = 0.5 }, Velocity = new Vector2 { Dx = 0, Dy = 0 },
        };
        var plain = Encoding.UTF8.GetString(Message.Create(MessageType.Offer, offer).Header.Span);
        Assert.True(!plain.Contains("\"url\"", StringComparison.Ordinal), "no url: " + plain);
        var link = Message.Create(MessageType.Offer, offer with { Kind = ItemKind.Link, Size = 0, Url = "https://example.com/a" });
        Assert.Equal("https://example.com/a", link.DecodeHeader<OfferHeader>().Url, "url");
    }

    [Test]
    public static void ErrorMessagesCarryACodeAndNoText()
    {
        Assert.Bytes("{\"code\":\"notPaired\",\"message\":\"\"}"u8, Message.Error(WireErrorCodes.NotPaired).Header.Span, "notPaired");
        var tooLarge = Message.Error(WireErrorCodes.TooLarge, limit: 1024).DecodeHeader<ErrorHeader>();
        Assert.Equal(1024L, tooLarge.Limit, "limit");
    }
}
