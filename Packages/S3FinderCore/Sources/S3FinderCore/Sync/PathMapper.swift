import Foundation

/// Helpers for domain-relative keys. Folder keys always end with `/`; the root key is `""`.
public enum PathMapper {
    /// Last path component without a trailing slash (`"a/b/c.txt"` -> `"c.txt"`, `"a/b/"` -> `"b"`).
    public static func name(ofKey key: String) -> String {
        let trimmed = key.hasSuffix("/") ? String(key.dropLast()) : key
        if let slash = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slash)...])
        }
        return trimmed
    }

    /// Key of the parent folder (`"a/b/c.txt"` -> `"a/b/"`, `"a/"` -> `""`).
    public static func parentKey(ofKey key: String) -> String {
        let trimmed = key.hasSuffix("/") ? String(key.dropLast()) : key
        if let slash = trimmed.lastIndex(of: "/") {
            return String(trimmed[...slash])
        }
        return ""
    }

    public static func childKey(parentKey: String, name: String, isFolder: Bool) -> String {
        parentKey + name + (isFolder ? "/" : "")
    }
}
