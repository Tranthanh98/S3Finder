import CryptoKit
import Foundation

/// Bounded LRU disk cache for generated Finder thumbnails, keyed by `(itemID, versionToken, sizeBucket)`.
/// Prevents redundant S3 GET requests when Finder re-requests thumbnails across restarts or sizes.
public final class ThumbnailCache: @unchecked Sendable {
    public let directoryURL: URL
    public let maxBytes: Int64
    private let lock = NSLock()

    public init(
        directoryURL: URL,
        maxBytes: Int64 = S3FinderConstants.thumbnailCacheLimitBytes
    ) {
        self.directoryURL = directoryURL
        self.maxBytes = max(1, maxBytes)
    }

    /// Quantizes requested thumbnail pixel sizes into two buckets (`256` and `512`) so slightly
    /// different Finder zoom levels reuse the same cached image.
    public static func sizeBucket(forMaxPixelSize maxPixel: CGFloat) -> Int {
        maxPixel <= 256 ? 256 : 512
    }

    public func read(itemID: String, versionToken: String, sizeBucket: Int) -> Data? {
        lock.withLock {
            let url = fileURL(itemID: itemID, versionToken: versionToken, sizeBucket: sizeBucket)
            guard let data = try? Data(contentsOf: url) else { return nil }
            // Touch modification date as an LRU signal (access dates can be disabled on APFS).
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return data
        }
    }

    public func write(_ data: Data, itemID: String, versionToken: String, sizeBucket: Int) {
        lock.withLock {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                let url = fileURL(itemID: itemID, versionToken: versionToken, sizeBucket: sizeBucket)
                try data.write(to: url, options: .atomic)
                evictIfNeededLocked()
            } catch {
                // Best-effort cache; silently ignore disk write issues.
            }
        }
    }

    public func clear() {
        lock.withLock {
            try? FileManager.default.removeItem(at: directoryURL)
        }
    }

    public func currentTotalBytes() -> Int64 {
        lock.withLock {
            entriesLocked().reduce(0) { $0 + $1.size }
        }
    }

    // MARK: - Private

    private func fileURL(itemID: String, versionToken: String, sizeBucket: Int) -> URL {
        let keyHash = Self.shortHash("\(itemID)|\(versionToken)|\(sizeBucket)")
        return directoryURL.appendingPathComponent("\(keyHash).jpg", isDirectory: false)
    }

    private struct CacheEntry {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private func entriesLocked() -> [CacheEntry] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: Array(keys)) else {
            return []
        }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return CacheEntry(
                url: url,
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate ?? .distantPast
            )
        }
    }

    private func evictIfNeededLocked() {
        var entries = entriesLocked()
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > maxBytes else { return }

        // Evict oldest modified entries first until we're under 85% of the limit.
        let target = Int64(Double(maxBytes) * 0.85)
        entries.sort { $0.modified < $1.modified }
        let fm = FileManager.default
        for entry in entries {
            if total <= target { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
    }

    private static func shortHash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
