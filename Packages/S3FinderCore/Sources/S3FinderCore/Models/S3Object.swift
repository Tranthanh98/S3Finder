import Foundation

/// S3 object storage class helper. Distinguishes immediately readable classes from Glacier / Archive classes.
public enum S3StorageClass {
    /// Normalizes raw S3 storage class strings so `"STANDARD"` and `nil`/empty are treated identically.
    /// S3 `ListObjectsV2` emits `<StorageClass>STANDARD</StorageClass>` while `GET`/`PUT`/`HEAD` omit
    /// `x-amz-storage-class` for `STANDARD` objects.
    public static func normalize(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let upper = trimmed.uppercased()
        return upper == "STANDARD" ? nil : upper
    }

    public static func isArchived(_ raw: String?) -> Bool {
        guard let normalized = normalize(raw) else { return false }
        switch normalized {
        case "GLACIER", "DEEP_ARCHIVE", "ARCHIVE", "COLD_ARCHIVE":
            return true
        default:
            return false
        }
    }

    public static func displayName(for raw: String?) -> String {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !normalized.isEmpty else {
            return "Standard"
        }
        switch normalized {
        case "STANDARD": return "Standard"
        case "REDUCED_REDUNDANCY": return "Reduced Redundancy"
        case "STANDARD_IA": return "Standard-IA"
        case "ONEZONE_IA": return "One Zone-IA"
        case "INTELLIGENT_TIERING": return "Intelligent-Tiering"
        case "GLACIER_IR": return "Glacier Instant Retrieval"
        case "GLACIER": return "Glacier Flexible Retrieval"
        case "DEEP_ARCHIVE": return "Glacier Deep Archive"
        default: return normalized
        }
    }
}

/// Parsed state of the `x-amz-restore` response header on archived S3 objects.
public enum S3RestoreStatus: Hashable, Sendable {
    case notRestored
    case inProgress
    case restored(expiryDate: Date?)

    public static func parse(header: String?) -> S3RestoreStatus {
        guard let header, !header.isEmpty else { return .notRestored }
        let lower = header.lowercased()
        if lower.contains("ongoing-request=\"true\"") {
            return .inProgress
        }
        if lower.contains("ongoing-request=\"false\"") {
            var expiry: Date?
            if let range = header.range(of: "expiry-date=\"", options: .caseInsensitive) {
                let tail = header[range.upperBound...]
                if let endQuote = tail.firstIndex(of: "\"") {
                    expiry = S3XMLParser.parseHTTPDate(String(tail[..<endQuote]))
                }
            }
            return .restored(expiryDate: expiry)
        }
        return .notRestored
    }
}

public enum S3RestoreTier: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case expedited = "Expedited"
    case standard = "Standard"
    case bulk = "Bulk"

    public var id: String { rawValue }
}

public enum S3BucketVersioningStatus: String, Codable, Hashable, Sendable {
    case enabled = "Enabled"
    case suspended = "Suspended"
    case disabled = "Disabled"
    case unknown = "Unknown"
}

public struct S3BucketSummary: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let creationDate: Date?

    public init(name: String, creationDate: Date? = nil) {
        self.name = name
        self.creationDate = creationDate
    }
}

public struct S3ObjectEntry: Hashable, Sendable {
    public let key: String
    public let size: Int64
    public let etag: String?
    public let lastModified: Date?
    public let storageClass: String?

    public init(
        key: String,
        size: Int64,
        etag: String?,
        lastModified: Date?,
        storageClass: String? = nil
    ) {
        self.key = key
        self.size = size
        self.etag = Self.cleanETag(etag)
        self.lastModified = lastModified
        self.storageClass = S3StorageClass.normalize(storageClass)
    }

    public static func cleanETag(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" \t\r\n"))
        return trimmed.isEmpty ? nil : trimmed
    }
}

public struct S3ListResult: Hashable, Sendable {
    public let objects: [S3ObjectEntry]
    public let commonPrefixes: [String]
    public let isTruncated: Bool
    public let nextContinuationToken: String?

    public init(
        objects: [S3ObjectEntry],
        commonPrefixes: [String],
        isTruncated: Bool,
        nextContinuationToken: String?
    ) {
        self.objects = objects
        self.commonPrefixes = commonPrefixes
        self.isTruncated = isTruncated
        self.nextContinuationToken = nextContinuationToken
    }
}

public struct S3ObjectMetadata: Hashable, Sendable {
    public let size: Int64
    public let etag: String?
    public let lastModified: Date?
    public let contentType: String?
    public let storageClass: String?
    public let restoreStatus: S3RestoreStatus
    public let versionId: String?

    public init(
        size: Int64,
        etag: String?,
        lastModified: Date?,
        contentType: String?,
        storageClass: String? = nil,
        restoreStatus: S3RestoreStatus = .notRestored,
        versionId: String? = nil
    ) {
        self.size = size
        self.etag = S3ObjectEntry.cleanETag(etag)
        self.lastModified = lastModified
        self.contentType = contentType
        self.storageClass = S3StorageClass.normalize(storageClass)
        self.restoreStatus = restoreStatus
        let trimmedVer = versionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.versionId = (trimmedVer?.isEmpty == true) ? nil : trimmedVer
    }

    public var isArchivedAndUnrestored: Bool {
        guard S3StorageClass.isArchived(storageClass) else { return false }
        if case .restored = restoreStatus { return false }
        return true
    }
}

public struct S3ObjectVersion: Identifiable, Hashable, Sendable {
    public var id: String { "\(key)#\(versionId ?? "null")#\(isDeleteMarker ? "dm" : "v")" }
    public let key: String
    public let versionId: String?
    public let isLatest: Bool
    public let isDeleteMarker: Bool
    public let size: Int64
    public let etag: String?
    public let lastModified: Date?
    public let storageClass: String?

    public init(
        key: String,
        versionId: String?,
        isLatest: Bool,
        isDeleteMarker: Bool,
        size: Int64 = 0,
        etag: String? = nil,
        lastModified: Date? = nil,
        storageClass: String? = nil
    ) {
        self.key = key
        let trimmed = versionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.versionId = (trimmed?.isEmpty == true) ? nil : trimmed
        self.isLatest = isLatest
        self.isDeleteMarker = isDeleteMarker
        self.size = max(0, size)
        self.etag = S3ObjectEntry.cleanETag(etag)
        self.lastModified = lastModified
        self.storageClass = S3StorageClass.normalize(storageClass)
    }
}

public struct S3VersionListResult: Hashable, Sendable {
    public let versions: [S3ObjectVersion]
    public let isTruncated: Bool
    public let nextKeyMarker: String?
    public let nextVersionIdMarker: String?

    public init(
        versions: [S3ObjectVersion],
        isTruncated: Bool,
        nextKeyMarker: String?,
        nextVersionIdMarker: String?
    ) {
        self.versions = versions
        self.isTruncated = isTruncated
        self.nextKeyMarker = nextKeyMarker
        self.nextVersionIdMarker = nextVersionIdMarker
    }
}

public struct S3VersionDeleteTarget: Hashable, Sendable {
    public let key: String
    public let versionId: String?

    public init(key: String, versionId: String? = nil) {
        self.key = key
        let trimmed = versionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.versionId = (trimmed?.isEmpty == true) ? nil : trimmed
    }
}

public struct S3DeleteFailure: Hashable, Sendable {
    public let key: String
    public let code: String
    public let message: String

    public init(key: String, code: String, message: String) {
        self.key = key
        self.code = code
        self.message = message
    }
}

public struct S3CompletedPart: Hashable, Sendable {
    public let partNumber: Int
    public let etag: String

    public init(partNumber: Int, etag: String) {
        self.partNumber = partNumber
        self.etag = S3ObjectEntry.cleanETag(etag) ?? etag
    }
}
