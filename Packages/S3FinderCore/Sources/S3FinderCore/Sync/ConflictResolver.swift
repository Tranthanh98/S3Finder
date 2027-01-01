import Foundation

/// Helpers for ETag-based conflict detection and conflict-copy filename generation.
public enum ConflictResolver {
    /// Extracts the cleaned ETag encoded in `NSFileProviderItemVersion.contentVersion` (`"<ver>:<etag>"`).
    public static func parseETag(fromContentVersion data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else {
            return nil
        }
        let rawETag = String(text[text.index(after: colon)...])
        return S3ObjectEntry.cleanETag(rawETag)
    }

    /// Generates a Dropbox/Mountain Duck-style conflict copy filename in the same folder,
    /// avoiding collisions against `existingNames`.
    /// Example: `"report.pdf"` -> `"report (Conflicted Copy from MacBook-Pro 2027-01-01 11-45-00).pdf"`.
    public static func conflictFilename(
        originalName: String,
        hostName: String = defaultHostLabel(),
        date: Date = Date(),
        existingNames: Set<String> = []
    ) -> String {
        let sanitizedHost = sanitizeHostLabel(hostName)
        let stamp = formatTimestamp(date)

        let ns = originalName as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? originalName : ns.deletingPathExtension

        let suffix = "Conflicted Copy from \(sanitizedHost) \(stamp)"
        func candidate(_ counter: Int?) -> String {
            let tag = counter.map { "\(suffix) \($0)" } ?? suffix
            if ext.isEmpty {
                return "\(stem) (\(tag))"
            }
            return "\(stem) (\(tag)).\(ext)"
        }

        let first = candidate(nil)
        if !existingNames.contains(first) {
            return first
        }
        var n = 2
        while existingNames.contains(candidate(n)) {
            n += 1
        }
        return candidate(n)
    }

    public static func defaultHostLabel() -> String {
        let raw = ProcessInfo.processInfo.hostName
        let short = raw.split(separator: ".").first.map(String.init) ?? raw
        return sanitizeHostLabel(short)
    }

    private static func sanitizeHostLabel(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return filtered.isEmpty ? "Mac" : String(filtered.prefix(32))
    }

    private static func formatTimestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d-%02d-%02d",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }
}
