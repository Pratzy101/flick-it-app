using System.Globalization;
using System.Text;

namespace Flickit.Core;

/// <summary>
/// Turns an untrusted file name into a safe single path component. Ports the Swift rules (last
/// component only, no control or bidi characters, no leading dots, ':' becomes '-', at most 200
/// UTF-8 bytes with the extension kept, never empty) and adds Windows' own: the characters
/// <c>&lt; &gt; " | ? *</c> become '-', no trailing dots or spaces, and no reserved device names
/// (CON, NUL, COM1 and so on), which get a leading '_'. The rules apply on every platform.
/// </summary>
public static class FilenameSanitizer
{
    public const int MaxBytes = 200;
    const int MaxExtensionLength = 16;
    const string FallbackBase = "Flick";

    static readonly HashSet<string> ReservedNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
        "COM0", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "COM¹", "COM²", "COM³",
        "LPT0", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9", "LPT¹", "LPT²", "LPT³",
    };

    public static string Sanitize(string raw, string? fallbackExtension = null)
    {
        // 1. Only the last component, splitting on both separators.
        var last = raw.Split(['/', '\\'], StringSplitOptions.RemoveEmptyEntries).LastOrDefault() ?? "";

        // 2. Drop control, format (bidi overrides, zero-width) and other invisible characters.
        var builder = new StringBuilder(last.Length);
        foreach (var rune in last.EnumerateRunes())
        {
            switch (Rune.GetUnicodeCategory(rune))
            {
                case UnicodeCategory.Control or UnicodeCategory.Format or UnicodeCategory.LineSeparator
                    or UnicodeCategory.ParagraphSeparator or UnicodeCategory.OtherNotAssigned
                    or UnicodeCategory.PrivateUse or UnicodeCategory.Surrogate:
                    continue;
            }
            if (rune == Rune.ReplacementChar) continue;
            builder.Append(rune.Value is ':' or '<' or '>' or '"' or '|' or '?' or '*' ? "-" : rune.ToString());
        }

        // 3. Trim whitespace, leading dots (hidden files), trailing dots and spaces.
        var name = builder.ToString().Trim().TrimStart('.').TrimEnd('.', ' ');

        // 4. Split the extension: short and alphanumeric only.
        var stem = name;
        var extension = "";
        var dot = name.LastIndexOf('.');
        if (dot > 0)
        {
            var candidate = name[(dot + 1)..];
            if (IsExtension(candidate))
            {
                extension = candidate;
                stem = name[..dot].Trim();
            }
        }
        if (extension.Length == 0 && fallbackExtension is not null)
        {
            var fallback = fallbackExtension.Trim('.', ' ');
            if (IsExtension(fallback)) extension = fallback;
        }

        // 5. Windows device names are reserved whatever the extension ("NUL.txt" too).
        stem = stem.TrimEnd('.', ' ');
        if (stem.Length == 0) stem = FallbackBase;
        if (ReservedNames.Contains(stem) || ReservedNames.Contains(stem.Split('.')[0].TrimEnd(' '))) stem = "_" + stem;

        // 6. Cap the length in bytes, cutting the stem at a character boundary.
        var suffix = extension.Length == 0 ? "" : "." + extension;
        var budget = MaxBytes - Encoding.UTF8.GetByteCount(suffix);
        while (Encoding.UTF8.GetByteCount(stem) > budget && stem.Length > 0)
        {
            var info = new StringInfo(stem);
            stem = info.SubstringByTextElements(0, info.LengthInTextElements - 1);
        }
        stem = stem.TrimEnd('.', ' ');
        if (stem.Length == 0) stem = FallbackBase;
        return stem + suffix;
    }

    /// <summary>Returns <paramref name="name"/> if unused, otherwise "name 2.ext", "name 3.ext" and so on.</summary>
    public static string UniqueName(string name, Func<string, bool> exists)
    {
        if (!exists(name)) return name;
        var extension = Path.GetExtension(name);
        var stem = extension.Length == 0 ? name : name[..^extension.Length];
        for (var index = 2; index <= 9_999; index++)
        {
            var candidate = $"{stem} {index}{extension}";
            if (!exists(candidate)) return candidate;
        }
        return $"{stem} {Guid.NewGuid():D}{extension}";
    }

    static bool IsExtension(string candidate)
        => candidate.Length > 0 && candidate.Length <= MaxExtensionLength && candidate.EnumerateRunes().All(Rune.IsLetterOrDigit);
}

/// <summary>Decides which links may be opened.</summary>
public static class LinkPolicy
{
    public const int MaxLength = 2048;

    /// <summary>
    /// The URL only if it is http or https, has a host, carries no user info, and is at most 2,048
    /// characters of printable ASCII. Everything else (file:, javascript:, custom schemes) is null.
    /// </summary>
    public static Uri? Validate(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0 || trimmed.Length > MaxLength) return null;
        // Printable ASCII only, and no backslash: .NET would quietly turn it into '/'.
        if (trimmed.Any(c => c <= 0x20 || c >= 0x7F || c == '\\')) return null;
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)) return null;
        if (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps) return null;
        if (string.IsNullOrEmpty(uri.Host) || uri.UserInfo.Length > 0) return null;
        return uri;
    }
}

/// <summary>An offer that passed every check. Only this reaches storage or the UI.</summary>
public sealed record ValidatedOffer(
    Guid Id, ItemKind Kind, string Name, string Uti, long Size, string Sha256,
    NormalizedPoint Landing, Vector2 Velocity, Uri? Link);

public static class OfferValidator
{
    /// <summary>Checks an untrusted offer against the receiver's limits. Refusals carry their wire code.</summary>
    public static ValidatedOffer Validate(OfferHeader header, long maxBytes)
    {
        if (header.Size < 0) throw Bad("negative size");
        if (!IsSha256Hex(header.Sha256)) throw Bad("bad digest");
        if (Encoding.UTF8.GetByteCount(header.Uti) > 128
            || !header.Uti.EnumerateRunes().All(rune => Rune.IsLetterOrDigit(rune) || rune.Value is '.' or '-'))
        {
            throw Bad("bad type identifier");
        }
        if (Encoding.UTF8.GetByteCount(header.Name) > 1024) throw Bad("name too long");
        if (!double.IsFinite(header.Landing.X) || !double.IsFinite(header.Landing.Y)) throw Bad("bad landing point");

        Uri? link = null;
        string name;
        if (header.Kind == ItemKind.Link)
        {
            if (header.Size != 0 || header.Url is null || LinkPolicy.Validate(header.Url) is not { } valid)
            {
                throw Bad("unsupported link");
            }
            link = valid;
            name = valid.Host;
        }
        else
        {
            if (header.Url is not null) throw Bad("file offers can't carry a link");
            if (header.Size > maxBytes) throw new TransferException(WireErrorCodes.TooLarge, "too large", maxBytes);
            name = FilenameSanitizer.Sanitize(header.Name);
            // Text is always stored as .txt, whatever name the sender proposes.
            if (header.Kind == ItemKind.Text && !string.Equals(Path.GetExtension(name), ".txt", StringComparison.OrdinalIgnoreCase))
            {
                name = FilenameSanitizer.Sanitize(Path.GetFileNameWithoutExtension(name) + ".txt");
            }
        }
        var info = new StringInfo(name);
        if (info.LengthInTextElements > 200) name = info.SubstringByTextElements(0, 200);

        return new ValidatedOffer(header.Id, header.Kind, name, header.Uti, header.Size, header.Sha256,
            header.Landing.Clamped(), header.Velocity.Sanitized(), link);
    }

    /// <summary>64 lowercase hex characters.</summary>
    public static bool IsSha256Hex(string value) => value.Length == 64 && value.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    static TransferException Bad(string reason) => new(WireErrorCodes.BadOffer, reason);
}

/// <summary>Peer-supplied device names: no control, format or separator characters, at most 64 characters.</summary>
public static class DeviceName
{
    public static string Clean(string raw)
    {
        var builder = new StringBuilder(raw.Length);
        foreach (var rune in raw.EnumerateRunes())
        {
            if (Rune.GetUnicodeCategory(rune) is UnicodeCategory.Control or UnicodeCategory.Format
                or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator) continue;
            builder.Append(rune.ToString());
        }
        var cleaned = builder.ToString().Trim();
        var info = new StringInfo(cleaned);
        if (info.LengthInTextElements > ProtocolLimits.MaxNameLength) cleaned = info.SubstringByTextElements(0, ProtocolLimits.MaxNameLength);
        return cleaned.Length == 0 ? "Unnamed device" : cleaned;
    }
}
