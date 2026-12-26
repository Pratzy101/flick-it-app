using System.Text;

namespace Flickit.Core.Tests;

/// <summary>Validators: file names (Swift rules plus Windows'), links, offers, device names.</summary>
static class ValidationTests
{
    [Test]
    public static void FileNamesLoseTraversalAndHiddenness()
    {
        foreach (var (raw, expected) in new[]
        {
            ("../../etc/passwd", "passwd"), ("..\\..\\Windows\\win.ini", "win.ini"), ("/etc/hosts", "hosts"),
            ("C:\\Users\\x\\a.txt", "a.txt"), (".bashrc", "bashrc"), ("...", "Flick"), ("", "Flick"), ("a/b/", "b"),
            ("report:v2.pdf", "report-v2.pdf"), ("name. . .", "name"), ("  spaced  .txt", "spaced.txt"),
        })
        {
            Assert.Equal(expected, FilenameSanitizer.Sanitize(raw), raw);
        }
    }

    [Test]
    public static void FileNamesLoseInvisibleAndWindowsForbiddenCharacters()
    {
        Assert.Equal("a-b-c-d-e-f-g.txt", FilenameSanitizer.Sanitize("a<b>c|d?e*f\"g.txt"), "forbidden characters");
        var spoof = FilenameSanitizer.Sanitize("invoice\u202Etxt.exe");
        Assert.True(!spoof.Contains('\u202E'), "no bidi override: " + spoof);
        Assert.Equal("bad.txt", FilenameSanitizer.Sanitize("b\0a\u0007d\u200B.txt"), "control and zero-width characters");
    }

    [Test]
    public static void WindowsDeviceNamesAreNeverUsed()
    {
        foreach (var (raw, expected) in new[]
        {
            ("CON", "_CON"), ("nul.txt", "_nul.txt"), ("COM1.tar.gz", "_COM1.tar.gz"), ("lpt9", "_lpt9"), ("AUX .txt", "_AUX.txt"),
            ("CONSOLE.txt", "CONSOLE.txt"), ("COM10", "COM10"),
        })
        {
            Assert.Equal(expected, FilenameSanitizer.Sanitize(raw), raw);
        }
    }

    [Test]
    public static void LongNamesKeepTheirExtensionWithinTwoHundredBytes()
    {
        var ascii = FilenameSanitizer.Sanitize(new string('a', 300) + ".pdf");
        Assert.True(Encoding.UTF8.GetByteCount(ascii) <= FilenameSanitizer.MaxBytes && ascii.EndsWith(".pdf", StringComparison.Ordinal), ascii);
        var accented = FilenameSanitizer.Sanitize(string.Concat(Enumerable.Repeat("é", 150)) + ".txt");
        Assert.True(Encoding.UTF8.GetByteCount(accented) <= FilenameSanitizer.MaxBytes && accented.EndsWith(".txt", StringComparison.Ordinal), "accented");
        Assert.True(!accented.Contains('\uFFFD'), "cut on a character boundary");
        Assert.Equal("noext.jpg", FilenameSanitizer.Sanitize("noext", fallbackExtension: "jpg"), "fallback extension");
        Assert.Equal("weird.ext ension", FilenameSanitizer.Sanitize("weird.ext ension"), "an extension with a space isn't one");
    }

    [Test]
    public static void UniqueNamesCountUp()
    {
        var taken = new HashSet<string> { "a.txt", "a 2.txt", "b" };
        Assert.Equal("a 3.txt", FilenameSanitizer.UniqueName("a.txt", taken.Contains), "with extension");
        Assert.Equal("b 2", FilenameSanitizer.UniqueName("b", taken.Contains), "without extension");
        Assert.Equal("c.txt", FilenameSanitizer.UniqueName("c.txt", taken.Contains), "free name");
    }

    [Test]
    public static void OnlyPlainWebLinksPass()
    {
        foreach (var good in new[] { "https://example.com", "http://example.com/a?b=c#d", "  https://example.com/path  " })
        {
            Assert.True(LinkPolicy.Validate(good) is not null, "allowed: " + good);
        }
        foreach (var bad in new[]
        {
            "file:///etc/passwd", "javascript:alert(1)", "ftp://example.com", "flickit://x", "https://user@example.com",
            "https://good.com@evil.com", "https://evil.com\\@good.com", "https://exa mple.com", "", "https://", "example.com",
            "https://例え.jp", "https://example.com/" + new string('a', 2048),
        })
        {
            Assert.True(LinkPolicy.Validate(bad) is null, "refused: " + bad);
        }
    }

    static OfferHeader Offer(ItemKind kind = ItemKind.Document, long size = 10, string name = "a.pdf", string? url = null) => new()
    {
        Id = Guid.NewGuid(), Kind = kind, Name = name, Uti = "com.adobe.pdf", Size = size, Sha256 = new string('a', 64),
        Landing = new NormalizedPoint { X = 0.5, Y = 0.5 }, Velocity = new Vector2 { Dx = 0, Dy = -2 }, Url = url,
    };

    static string RefusalCode(OfferHeader offer, long maxBytes = 1_000)
        => Assert.Throws<TransferException>(() => OfferValidator.Validate(offer, maxBytes), offer.ToString()).Code;

    [Test]
    public static void OffersAreCheckedBeforeAnythingHappens()
    {
        Assert.Equal("a.pdf", OfferValidator.Validate(Offer(), 1_000).Name, "good offer");
        var tooLarge = Assert.Throws<TransferException>(() => OfferValidator.Validate(Offer(size: 1_001), 1_000), "too large");
        Assert.Equal(WireErrorCodes.TooLarge, tooLarge.Code, "too large code");
        Assert.Equal(1_000L, tooLarge.Limit, "limit");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer(size: -1)), "negative size");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer() with { Sha256 = new string('A', 64) }), "upper-case digest");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer() with { Sha256 = "abc" }), "short digest");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer() with { Uti = "public data" }), "type identifier with a space");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer(name: new string('a', 1_025))), "name over 1,024 bytes");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer(url: "https://example.com")), "file offer with a link");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer() with { Landing = new NormalizedPoint { X = double.NaN, Y = 0 } }), "NaN landing");
        Assert.Equal("passwd", OfferValidator.Validate(Offer(name: "../../etc/passwd"), 1_000).Name, "traversal name");
    }

    [Test]
    public static void LinksMustBeEmptyAndWeb()
    {
        var link = OfferValidator.Validate(Offer(ItemKind.Link, 0, "x", "https://example.com/a"), 0);
        Assert.Equal("example.com", link.Name, "named after the host");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer(ItemKind.Link, 0, "x", "javascript:alert(1)")), "javascript link");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer(ItemKind.Link, 5, "x", "https://example.com")), "link with a size");
        Assert.Equal(WireErrorCodes.BadOffer, RefusalCode(Offer(ItemKind.Link, 0, "x")), "link without a URL");
    }

    [Test]
    public static void LandingAndVelocityAreTamedAndTextStaysText()
    {
        var offer = OfferValidator.Validate(Offer() with
        {
            Landing = new NormalizedPoint { X = -3, Y = 7 }, Velocity = new Vector2 { Dx = double.PositiveInfinity, Dy = 1 },
        }, 1_000);
        Assert.Equal(new NormalizedPoint { X = 0, Y = 1 }, offer.Landing, "clamped landing");
        Assert.Equal(new Vector2 { Dx = 0, Dy = 0 }, offer.Velocity, "infinite velocity");
        var fast = OfferValidator.Validate(Offer() with { Velocity = new Vector2 { Dx = 300, Dy = 400 } }, 1_000).Velocity;
        Assert.True(Math.Abs(Math.Sqrt(fast.Dx * fast.Dx + fast.Dy * fast.Dy) - 20) < 1e-9, "capped at 20");
        Assert.Equal("notes.txt", OfferValidator.Validate(Offer(ItemKind.Text, name: "notes.md"), 1_000).Name, "text is .txt");
        Assert.Equal("run.txt", OfferValidator.Validate(Offer(ItemKind.Text, name: "run.exe"), 1_000).Name, "text never executable");
    }

    [Test]
    public static void DeviceNamesAreCleaned()
    {
        Assert.Equal("Phone", DeviceName.Clean("Ph\u0000o\u202Ene\n"), "control and bidi");
        Assert.Equal(64, DeviceName.Clean(new string('x', 500)).Length, "capped");
        Assert.Equal("Unnamed device", DeviceName.Clean(" \u200B "), "empty");
    }
}
