import Foundation

/// A small diagnostic file that survives the app, for problems that only happen on a real device
/// (iOS's unified log can't be pulled without `sudo`). One timestamped line per event in
/// `Library/Application Support/flickit-debug.log` inside the app's own container; at 512 KB it
/// moves to `flickit-debug.old.log`. Pull it with `Tools/pull-logs.sh`.
///
/// Same rule as `FlickLog`: events, counts, sizes, routes and error text only. Never file names,
/// links, clipboard content or keys.
public enum DebugLog {
    private static let queue = DispatchQueue(label: "flickit.debuglog")
    private static let maxBytes: UInt64 = 512 * 1024

    private static var folder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    public static func write(_ category: String, _ message: String) {
        let date = Date()
        queue.async {
            guard let folder else { return }
            let stamp = date.formatted(.iso8601.year().month().day().timeZone(separator: .omitted)
                .time(includingFractionalSeconds: true))
            let line = "\(stamp) [\(ProcessInfo.processInfo.processIdentifier)] \(category): \(message)\n"
            append(Data(line.utf8), in: folder)
        }
    }

    private static func append(_ data: Data, in folder: URL) {
        let files = FileManager.default
        let url = folder.appendingPathComponent("flickit-debug.log")
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        if !files.fileExists(atPath: url.path) { files.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return }
        try? handle.write(contentsOf: data)
        if end > maxBytes {
            let old = folder.appendingPathComponent("flickit-debug.old.log")
            try? files.removeItem(at: old)
            try? files.moveItem(at: url, to: old)
        }
    }
}
