import Foundation

/// Turns an untrusted file name into a safe single path component.
///
/// Rules: last path component only (no traversal), no control or bidi-override characters
/// (blocks "gpj.exe"-style spoofing), no leading dots (no hidden files), `:` becomes `-`,
/// at most 200 UTF-8 bytes with the extension kept, and never empty.
public enum FilenameSanitizer {
    public static let maxBytes = 200
    static let maxExtensionLength = 16
    static let fallbackBase = "Flick"

    public static func sanitize(_ raw: String, fallbackExtension: String? = nil) -> String {
        // 1. Only the last component, splitting on both separators.
        let lastComponent = raw
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init) ?? ""

        // 2. Drop control, format (bidi overrides, zero-width) and other invisible scalars.
        var scalars = String.UnicodeScalarView()
        for scalar in lastComponent.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse, .surrogate:
                continue
            default:
                scalars.append(scalar == ":" ? "-" : scalar)
            }
        }
        var name = String(scalars)

        // 3. Trim whitespace, leading dots (hidden files) and trailing dots.
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        while name.hasSuffix(".") || name.hasSuffix(" ") { name.removeLast() }

        // 4. Split extension.
        var base = name
        var ext = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let candidate = String(name[name.index(after: dot)...])
            if !candidate.isEmpty, candidate.count <= maxExtensionLength,
               candidate.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
                ext = candidate
                base = String(name[..<dot]).trimmingCharacters(in: .whitespaces)
            }
        }
        if ext.isEmpty, let fallback = fallbackExtension.flatMap(sanitizedExtension) {
            ext = fallback
        }
        if base.isEmpty { base = fallbackBase }

        // 5. Cap the length in bytes, cutting the base at a character boundary.
        let suffix = ext.isEmpty ? "" : "." + ext
        let budget = maxBytes - suffix.utf8.count
        while base.utf8.count > budget, !base.isEmpty {
            base.removeLast()
        }
        if base.isEmpty { base = fallbackBase }
        return base + suffix
    }

    /// Returns `name` if unused in `existing`, otherwise "name 2.ext", "name 3.ext" and so on.
    public static func uniqueName(_ name: String, existing: (String) -> Bool) -> String {
        guard existing(name) else { return name }
        let url = URL(filePath: name)
        let ext = url.pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        for index in 2...9_999 {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !existing(candidate) { return candidate }
        }
        return ext.isEmpty ? "\(base) \(UUID().uuidString)" : "\(base) \(UUID().uuidString).\(ext)"
    }

    private static func sanitizedExtension(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !trimmed.isEmpty, trimmed.count <= maxExtensionLength,
              trimmed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return trimmed
    }
}

/// Decides which links may be opened on the Mac.
public enum LinkPolicy {
    public static let maxLength = 2048

    /// Returns the URL only if it is http or https, has a host, carries no user info, and is
    /// at most 2,048 characters. Everything else (file://, javascript:, custom schemes) is nil.
    public static func validate(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxLength else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }) else { return nil }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url else {
            return nil
        }
        return url
    }
}
