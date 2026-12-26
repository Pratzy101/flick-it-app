using System.Security.Cryptography;

namespace Flickit.Core;

/// <summary>Where received files go. Partials are named by digest and size, so a new offer of the same file resumes.</summary>
public sealed class ReceivedStorage(string folder, string partials)
{
    /// <summary>Keep this much free beyond the item (Swift receiver: 64 MiB).</summary>
    public const long FreeSpaceMargin = 64L * 1024 * 1024;

    public string Folder { get; } = Path.GetFullPath(folder);
    public string Partials { get; } = Path.GetFullPath(partials);

    public string PartialPath(string sha256, long size) => Path.Combine(Partials, $"{sha256}-{size}.part");

    /// <summary>Free bytes on the received folder's volume, or null if unknown.</summary>
    public long? AvailableCapacity()
    {
        try
        {
            Directory.CreateDirectory(Folder);
            var drive = DriveInfo.GetDrives()
                .Where(d => d.IsReady && Folder.StartsWith(d.RootDirectory.FullName, StringComparison.Ordinal))
                .MaxBy(d => d.RootDirectory.FullName.Length);
            return drive?.AvailableFreeSpace;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>Moves a verified partial into the received folder under a unique sanitized name.</summary>
    public string Finalize(string partialPath, string name)
    {
        Directory.CreateDirectory(Folder);
        var safe = FilenameSanitizer.Sanitize(name);
        for (var attempt = 0; attempt < 5; attempt++)
        {
            var unique = FilenameSanitizer.UniqueName(safe, candidate => Path.Exists(Path.Combine(Folder, candidate)));
            var destination = Path.Combine(Folder, unique);
            try
            {
                File.Move(partialPath, destination, overwrite: false);
            }
            catch (IOException) when (Path.Exists(destination))
            {
                continue; // lost a race for the name; pick another
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                throw new TransferException(WireErrorCodes.InternalError, "couldn't save the file");
            }
            MarkFromInternet(destination);
            return destination;
        }
        throw new TransferException(WireErrorCodes.InternalError, "couldn't pick a file name");
    }

    /// <summary>Deletes partials older than <paramref name="age"/> (default two days).</summary>
    public void RemoveStalePartials(TimeSpan? age = null)
    {
        if (!Directory.Exists(Partials)) return;
        var cutoff = DateTime.UtcNow - (age ?? TimeSpan.FromDays(2));
        foreach (var file in Directory.EnumerateFiles(Partials, "*.part"))
        {
            try
            {
                if (File.GetLastWriteTimeUtc(file) < cutoff) File.Delete(file);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                // Still in use or gone; try again next time.
            }
        }
    }

    /// <summary>
    /// Windows: Mark of the Web (a <c>Zone.Identifier</c> stream, Internet zone), so Windows treats the
    /// file like a download. Other platforms: nothing here (the Mac app sets quarantine itself).
    /// </summary>
    static void MarkFromInternet(string path)
    {
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            File.WriteAllText(path + ":Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or NotSupportedException)
        {
            // Not NTFS (FAT32 or exFAT have no streams): the file still lands, unmarked.
        }
    }
}

/// <summary>
/// A file being received: appends in order, hashes as it goes, and resumes from an existing partial
/// by re-hashing it. Partials are readable by the current user only on Unix.
/// </summary>
public sealed class IncomingFile : IDisposable
{
    const int ReadSize = 1024 * 1024;
    readonly FileStream stream;
    readonly IncrementalHash hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
    bool closed;

    public string Path { get; }
    public long ExpectedSize { get; }
    public string ExpectedDigest { get; }
    public long Written { get; private set; }

    public IncomingFile(string path, long expectedSize, string expectedDigest)
    {
        Path = path;
        ExpectedSize = expectedSize;
        ExpectedDigest = expectedDigest;
        try
        {
            Directory.CreateDirectory(System.IO.Path.GetDirectoryName(path)!);
            long existing = File.Exists(path) ? new FileInfo(path).Length : 0;
            if (existing > expectedSize)
            {
                File.Delete(path);
                existing = 0;
            }
            var options = new FileStreamOptions { Mode = FileMode.OpenOrCreate, Access = FileAccess.ReadWrite, Share = FileShare.None };
            if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
            stream = new FileStream(path, options);
            if (existing > 0) HashPrefix(existing);
            stream.SetLength(existing);
            stream.Position = existing;
            Written = existing;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            stream?.Dispose();
            hash.Dispose();
            throw new TransferException(WireErrorCodes.InternalError, "couldn't prepare the file");
        }
    }

    /// <summary>Appends a chunk that must start exactly at the current end and stay within the size.</summary>
    public void Append(long offset, ReadOnlySpan<byte> data)
    {
        if (offset != Written) throw new ProtocolViolationException("chunk out of order");
        if (data.IsEmpty) throw new ProtocolViolationException("empty chunk");
        if (data.Length > ExpectedSize - Written) throw new ProtocolViolationException("more data than offered");
        try
        {
            stream.Write(data);
        }
        catch (IOException)
        {
            throw new TransferException(WireErrorCodes.InternalError, "couldn't write to disk");
        }
        hash.AppendData(data);
        Written += data.Length;
    }

    /// <summary>Closes the file and checks length and digest.</summary>
    public bool Verify()
    {
        stream.Flush(flushToDisk: true);
        Close();
        return Written == ExpectedSize && Convert.ToHexStringLower(hash.GetHashAndReset()) == ExpectedDigest;
    }

    /// <summary>Closes and deletes the partial (a digest mismatch: its content can't be trusted).</summary>
    public void Discard()
    {
        Close();
        try
        {
            File.Delete(Path);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
        }
    }

    public void Dispose()
    {
        Close();
        hash.Dispose();
    }

    void Close()
    {
        if (closed) return;
        closed = true;
        stream.Dispose();
    }

    void HashPrefix(long length)
    {
        var buffer = new byte[ReadSize];
        stream.Position = 0;
        var remaining = length;
        while (remaining > 0)
        {
            var read = stream.Read(buffer, 0, (int)Math.Min(buffer.Length, remaining));
            if (read == 0) throw new IOException("partial file is shorter than expected");
            hash.AppendData(buffer, 0, read);
            remaining -= read;
        }
    }
}
