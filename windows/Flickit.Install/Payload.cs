using System.IO.Compression;
using System.Security.Cryptography;

namespace Flickit.Install;

/// <summary>Why an install stopped. The message is shown to the owner as is.</summary>
public sealed class InstallException(string message, Exception? inner = null) : Exception(message, inner);

/// <summary>
/// The app folder Setup carries, as a zip (D49). Setup checks its SHA-256 against the value baked in
/// at build time before it reads a single entry, then unzips it under strict limits: every entry must
/// land inside the target folder, and the totals are capped. The payload is our own build, but a
/// damaged or swapped resource must fail closed, never write outside the folder.
/// </summary>
public static class Payload
{
    /// <summary>Caps well above today's app (about 170 MB, a few hundred files).</summary>
    public const int MaxEntries = 20_000;
    public const long MaxTotalBytes = 2L * 1024 * 1024 * 1024;

    public static void VerifySha256(Stream payload, string expectedHex)
    {
        if (expectedHex.Length != 64 || !expectedHex.All(Uri.IsHexDigit))
        {
            throw new InstallException("This Setup is damaged: it has no valid checksum for the app inside.");
        }
        payload.Position = 0;
        var actual = Convert.ToHexStringLower(SHA256.HashData(payload));
        payload.Position = 0;
        if (!CryptographicOperations.FixedTimeEquals(
                System.Text.Encoding.ASCII.GetBytes(actual), System.Text.Encoding.ASCII.GetBytes(expectedHex.ToLowerInvariant())))
        {
            throw new InstallException("This Setup is damaged: the app inside doesn't match its checksum. Download it again.");
        }
    }

    /// <summary>
    /// Unzips into <paramref name="target"/>, which must not exist yet (it is created here, so nothing
    /// in it can be a link planted beforehand). Returns the total bytes written.
    /// </summary>
    public static long ExtractTo(Stream payload, string target, int maxEntries = MaxEntries, long maxTotalBytes = MaxTotalBytes)
    {
        target = Path.GetFullPath(target);
        if (Directory.Exists(target) || File.Exists(target))
        {
            throw new InstallException($"The folder {target} already exists.");
        }

        ZipArchive archive;
        try { archive = new ZipArchive(payload, ZipArchiveMode.Read, leaveOpen: true); }
        catch (InvalidDataException error) { throw new InstallException("This Setup is damaged: the app inside can't be read.", error); }

        using (archive)
        {
            try
            {
                return Unpack(archive, target, maxEntries, maxTotalBytes);
            }
            catch
            {
                // Never leave half an app behind.
                try { FolderSwap.DeleteIfPresent(target); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                throw;
            }
        }
    }

    static long Unpack(ZipArchive archive, string target, int maxEntries, long maxTotalBytes)
    {
        {
            if (archive.Entries.Count == 0 || archive.Entries.Count > maxEntries)
            {
                throw new InstallException($"This Setup is damaged: the app inside has {archive.Entries.Count} entries.");
            }
            var root = target + Path.DirectorySeparatorChar;
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            long total = 0;
            var created = Directory.CreateDirectory(target);
            // Made just now, but refuse it if something swapped in a link between the check and here.
            if (created.Attributes.HasFlag(FileAttributes.ReparsePoint))
            {
                throw new InstallException($"The folder {target} is a link, not a folder.");
            }

            foreach (var entry in archive.Entries)
            {
                var relative = SafeRelativePath(entry.FullName)
                    ?? throw new InstallException($"This Setup is damaged: it holds an unsafe path ({entry.FullName}).");
                var destination = Path.GetFullPath(Path.Combine(target, relative));
                if (!destination.StartsWith(root, StringComparison.OrdinalIgnoreCase))
                {
                    throw new InstallException($"This Setup is damaged: it holds an unsafe path ({entry.FullName}).");
                }
                var isFolder = entry.FullName.EndsWith('/') || entry.FullName.EndsWith('\\');
                if (!seen.Add(destination.TrimEnd(Path.DirectorySeparatorChar)) && !isFolder)
                {
                    throw new InstallException($"This Setup is damaged: {entry.FullName} appears twice.");
                }
                if (isFolder)
                {
                    Directory.CreateDirectory(destination);
                    continue;
                }

                Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
                long written = 0;
                try
                {
                    using var input = entry.Open();
                    using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                    var buffer = new byte[81920];
                    int read;
                    while ((read = input.Read(buffer)) > 0)
                    {
                        written += read;
                        // Counted from the bytes actually inflated, not the sizes the zip claims.
                        if (total + written > maxTotalBytes)
                        {
                            throw new InstallException("This Setup is damaged: the app inside is far larger than expected.");
                        }
                        output.Write(buffer, 0, read);
                    }
                }
                catch (InvalidDataException error)
                {
                    throw new InstallException("This Setup is damaged: the app inside can't be read.", error);
                }
                total += written;
            }
            return total;
        }
    }

    /// <summary>
    /// The entry name as a relative path with only plain segments, or null. Refuses rooted and drive
    /// paths, empty, <c>.</c> and <c>..</c> segments, alternate data streams (<c>:</c>), characters
    /// Windows forbids, trailing dots or spaces, and reserved device names.
    /// </summary>
    public static string? SafeRelativePath(string entryName)
    {
        if (string.IsNullOrEmpty(entryName) || entryName.Length > 400) return null;
        var trimmed = entryName.TrimEnd('/', '\\');
        if (trimmed.Length == 0 || trimmed[0] is '/' or '\\') return null;
        var segments = trimmed.Split('/', '\\');
        foreach (var segment in segments)
        {
            if (segment.Length == 0 || segment is "." or "..") return null;
            if (segment.EndsWith('.') || segment.EndsWith(' ')) return null;
            if (segment.Any(c => c < 32 || "<>:\"|?*".Contains(c))) return null;
            var stem = segment.Split('.')[0].TrimEnd(' ').ToUpperInvariant();
            if (stem is "CON" or "PRN" or "AUX" or "NUL" or "CONIN$" or "CONOUT$"
                || (stem.Length == 4 && (stem.StartsWith("COM") || stem.StartsWith("LPT")) && (char.IsDigit(stem[3]) || stem[3] is '¹' or '²' or '³')))
            {
                return null;
            }
        }
        return Path.Combine(segments);
    }
}
