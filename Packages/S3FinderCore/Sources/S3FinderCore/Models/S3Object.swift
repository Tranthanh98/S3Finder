import Foundation

public struct S3ObjectEntry: Hashable, Sendable {
    public let key: String
    public let size: Int64
    public let etag: String?
    public let lastModified: Date?

    public init(key: String, size: Int64, etag: String?, lastModified: Date?) {
        self.key = key
        self.size = size
        self.etag = Self.cleanETag(etag)
        self.lastModified = lastModified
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

    public init(size: Int64, etag: String?, lastModified: Date?, contentType: String?) {
        self.size = size
        self.etag = S3ObjectEntry.cleanETag(etag)
        self.lastModified = lastModified
        self.contentType = contentType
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
