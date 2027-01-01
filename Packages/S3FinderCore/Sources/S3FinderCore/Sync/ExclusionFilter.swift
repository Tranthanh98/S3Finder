import Foundation

/// Decides which macOS system, lock, and Atomic Save staging files must never be synced to S3.
/// The File Provider extension answers `NSFileProviderError(.excludedFromSync)` for these names.
public enum ExclusionFilter {
    public static let excludedNames: Set<String> = [
        ".DS_Store",
        ".Spotlight-V100",
        ".Trashes",
        ".fseventsd",
        ".TemporaryItems",
        ".DocumentRevisions-V100",
        ".VolumeIcon.icns",
        ".apdisk",
        ".localized",
        "Icon\r"
    ]

    public static func isExcluded(name: String) -> Bool {
        if excludedNames.contains(name) { return true }
        // AppleDouble resource forks (`._foo`) created when copying to non-HFS volumes.
        if name.hasPrefix("._") { return true }
        // macOS Cocoa / Preview / Pages / TextEdit NSDocument atomic safe-save staging files & dirs.
        if name.hasPrefix("(A Document Being Saved By ") { return true }
        if name.hasPrefix(".sb-") { return true }
        if name.hasPrefix(".dat.nosync") { return true }
        // Microsoft Office (Word / Excel / PowerPoint) lock and temp files.
        if name.hasPrefix("~$") { return true }
        if name.hasPrefix("~WRL") && name.lowercased().hasSuffix(".tmp") { return true }
        // LibreOffice lock files.
        if name.hasPrefix(".~lock.") && name.hasSuffix("#") { return true }
        // Vim / Emacs swap & lock files.
        if name.hasPrefix(".#") { return true }
        if name.hasSuffix(".swp") || name.hasSuffix(".swo") { return true }
        return false
    }

    /// True when any path component of `key` is excluded.
    public static func isExcluded(key: String) -> Bool {
        key.split(separator: "/", omittingEmptySubsequences: true)
            .contains { isExcluded(name: String($0)) }
    }
}
