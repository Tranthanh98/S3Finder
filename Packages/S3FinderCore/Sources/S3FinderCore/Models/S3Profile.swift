import Foundation

public enum S3PresignExpiry: Int, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case oneHour = 3600
    case oneDay = 86_400
    case sevenDays = 604_800

    public var id: Int { rawValue }

    public var timeInterval: TimeInterval { TimeInterval(rawValue) }

    public var shortLabel: String {
        switch self {
        case .oneHour: "1h"
        case .oneDay: "24h"
        case .sevenDays: "7d"
        }
    }

    public var displayName: String {
        switch self {
        case .oneHour: "1 Hour"
        case .oneDay: "24 Hours"
        case .sevenDays: "7 Days"
        }
    }
}

public enum S3ConflictPolicy: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case keepBoth
    case overwriteRemote

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .keepBoth: "Keep both (save conflicted copy)"
        case .overwriteRemote: "Overwrite remote (last write wins)"
        }
    }
}

public enum S3DeleteBehavior: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case standard
    case permanentDeleteAllVersions

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: "Standard (create delete marker if versioned)"
        case .permanentDeleteAllVersions: "Permanent delete (purge all versions)"
        }
    }
}

public enum S3EncryptionMode: Codable, Hashable, Sendable {
    case none
    case sseS3
    case sseKMS(keyID: String?)

    public var sseHeaders: [String: String] {
        switch self {
        case .none:
            return [:]
        case .sseS3:
            return ["x-amz-server-side-encryption": "AES256"]
        case .sseKMS(let keyID):
            var headers = ["x-amz-server-side-encryption": "aws:kms"]
            if let keyID = keyID?.trimmingCharacters(in: .whitespacesAndNewlines), !keyID.isEmpty {
                headers["x-amz-server-side-encryption-aws-kms-key-id"] = keyID
            }
            return headers
        }
    }

    public var displayName: String {
        switch self {
        case .none: "Bucket default (None)"
        case .sseS3: "SSE-S3 (AES-256)"
        case .sseKMS: "SSE-KMS"
        }
    }
}

public struct S3Profile: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var displayName: String
    public var provider: S3Provider
    public var endpointURL: URL
    public var region: String
    public var bucket: String
    public var rootPrefix: String
    public var addressingStyle: S3AddressingStyle
    public var isReadOnly: Bool
    public var isEnabled: Bool
    /// Background refresh interval in seconds (`0` disables periodic polling).
    public var pollIntervalSeconds: Int
    /// Optional custom public base URL (e.g. Cloudflare R2 Custom Domain or CDN) for "Copy Public URL".
    public var publicBaseURL: URL?
    /// Whether Finder may fetch images/PDFs on demand to render thumbnails (≤ 25 MiB).
    public var generateThumbnails: Bool
    /// Conflict handling policy when a remote object changed before a local modification is uploaded.
    public var conflictPolicy: S3ConflictPolicy
    /// Whether deleting removes only the current marker or purges all versions (especially useful on Backblaze B2).
    public var deleteBehavior: S3DeleteBehavior
    /// Optional Server-Side Encryption header sent on uploads and copies.
    public var encryptionMode: S3EncryptionMode
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        displayName: String,
        provider: S3Provider,
        endpointURL: URL,
        region: String? = nil,
        bucket: String,
        rootPrefix: String = "",
        addressingStyle: S3AddressingStyle? = nil,
        isReadOnly: Bool = false,
        isEnabled: Bool = true,
        pollIntervalSeconds: Int = S3FinderConstants.defaultPollIntervalSeconds,
        publicBaseURL: URL? = nil,
        generateThumbnails: Bool = true,
        conflictPolicy: S3ConflictPolicy = .keepBoth,
        deleteBehavior: S3DeleteBehavior = .standard,
        encryptionMode: S3EncryptionMode = .none,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.provider = provider
        self.endpointURL = endpointURL
        self.region = (region?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? provider.defaultRegion
        self.bucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rootPrefix = Self.normalizePrefix(rootPrefix)
        self.addressingStyle = addressingStyle ?? provider.defaultAddressingStyle
        self.isReadOnly = isReadOnly
        self.isEnabled = isEnabled
        self.pollIntervalSeconds = max(0, pollIntervalSeconds)
        self.publicBaseURL = publicBaseURL.flatMap { Self.normalizePublicBaseURL($0.absoluteString) }
        self.generateThumbnails = generateThumbnails
        self.conflictPolicy = conflictPolicy
        self.deleteBehavior = deleteBehavior
        self.encryptionMode = encryptionMode
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, provider, endpointURL, region, bucket, rootPrefix
        case addressingStyle, isReadOnly, isEnabled, pollIntervalSeconds
        case publicBaseURL, generateThumbnails, conflictPolicy, deleteBehavior, encryptionMode
        case createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        provider = try c.decode(S3Provider.self, forKey: .provider)
        endpointURL = try c.decode(URL.self, forKey: .endpointURL)
        region = try c.decode(String.self, forKey: .region)
        bucket = try c.decode(String.self, forKey: .bucket)
        rootPrefix = try c.decode(String.self, forKey: .rootPrefix)
        addressingStyle = try c.decode(S3AddressingStyle.self, forKey: .addressingStyle)
        isReadOnly = try c.decode(Bool.self, forKey: .isReadOnly)
        isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        pollIntervalSeconds = max(0, try c.decodeIfPresent(Int.self, forKey: .pollIntervalSeconds)
            ?? S3FinderConstants.defaultPollIntervalSeconds)
        publicBaseURL = try c.decodeIfPresent(URL.self, forKey: .publicBaseURL)
        generateThumbnails = try c.decodeIfPresent(Bool.self, forKey: .generateThumbnails) ?? true
        conflictPolicy = try c.decodeIfPresent(S3ConflictPolicy.self, forKey: .conflictPolicy) ?? .keepBoth
        deleteBehavior = try c.decodeIfPresent(S3DeleteBehavior.self, forKey: .deleteBehavior) ?? .standard
        encryptionMode = try c.decodeIfPresent(S3EncryptionMode.self, forKey: .encryptionMode) ?? .none
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    /// Stable domain identifier string for NSFileProviderDomain.
    public var domainIdentifier: String {
        id.uuidString
    }

    /// `true` when no specific bucket is configured and the domain mounts all accessible buckets as top-level folders.
    public var isMultiBucket: Bool {
        bucket.isEmpty
    }

    /// Returns a copy of this profile scoped to a specific bucket (used internally in multi-bucket mode).
    public func scopedToBucket(_ bucketName: String) -> S3Profile {
        var copy = self
        copy.bucket = bucketName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.rootPrefix = ""
        return copy
    }

    /// Strict S3 bucket name check used to sanitize untrusted deep-link parameters and prevent host/path injection.
    public static func isValidBucketName(_ raw: String) -> Bool {
        guard raw.count >= 3 && raw.count <= 63 else { return false }
        guard let first = raw.unicodeScalars.first, let last = raw.unicodeScalars.last,
              CharacterSet.alphanumerics.contains(first), CharacterSet.alphanumerics.contains(last) else {
            return false
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        if raw.contains("..") { return false }
        return true
    }

    /// Splits a multi-bucket domain-relative key (`"photos/2026/a.jpg"` or `"photos/"`) into `(bucket, objectKey)`.
    public static func splitMultiBucketKey(_ relativeKey: String) -> (bucket: String, objectKey: String)? {
        let clean = relativeKey.hasPrefix("/") ? String(relativeKey.dropFirst()) : relativeKey
        guard !clean.isEmpty else { return nil }
        if let slash = clean.firstIndex(of: "/") {
            let bucket = String(clean[..<slash])
            let rest = String(clean[clean.index(after: slash)...])
            return bucket.isEmpty ? nil : (bucket, rest)
        }
        return (clean, "")
    }

    /// Normalized root prefix: either `""` or ending with `"/"`, never starting with `"/"`.
    public var normalizedRootPrefix: String {
        Self.normalizePrefix(rootPrefix)
    }

    public static func normalizePrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedLeading = trimmed.drop(while: { $0 == "/" })
        guard !strippedLeading.isEmpty else { return "" }
        let str = String(strippedLeading)
        return str.hasSuffix("/") ? str : str + "/"
    }

    /// Accepts `s3.eu-central-003.backblazeb2.com` as well as full URLs.
    /// Adds `https://` when no scheme is given (`http://` for localhost / `.local` hosts) and drops trailing slashes.
    public static func normalizeEndpoint(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            let hostPort = text.split(separator: "/").first.map(String.init) ?? text
            let host = hostPort.split(separator: ":").first.map { String($0).lowercased() } ?? ""
            let isLocal = host == "localhost" || host == "127.0.0.1" || host.hasSuffix(".local")
            text = (isLocal ? "http://" : "https://") + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Normalizes a custom public domain URL (e.g. `cdn.example.com` -> `https://cdn.example.com`).
    public static func normalizePublicBaseURL(_ raw: String) -> URL? {
        normalizeEndpoint(raw)
    }

    /// Builds the public URL for a full S3 object key using `publicBaseURL`, preserving `/` separators
    /// and RFC-3986 encoding each path segment.
    public func publicURL(forFullS3Key fullKey: String) -> URL? {
        guard let base = publicBaseURL,
              let scheme = base.scheme,
              let host = base.host, !host.isEmpty else {
            return nil
        }

        var segments: [String] = []
        let basePath = base.path
        if !basePath.isEmpty && basePath != "/" {
            segments.append(contentsOf: basePath.split(separator: "/").map(String.init))
        }

        let cleanKey = fullKey.hasPrefix("/") ? String(fullKey.dropFirst()) : fullKey
        let trailingSlash = cleanKey.hasSuffix("/")
        if !cleanKey.isEmpty {
            let keyParts = cleanKey.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if trailingSlash, keyParts.last == "" {
                segments.append(contentsOf: keyParts.dropLast())
            } else {
                segments.append(contentsOf: keyParts)
            }
        }

        let encodedPath = "/" + segments.map { SigV4Signer.uriEncode($0, encodeSlash: true) }.joined(separator: "/")
        let finalPath = (trailingSlash && !encodedPath.hasSuffix("/")) ? encodedPath + "/" : encodedPath
        let portSuffix = base.port.map { ":\($0)" } ?? ""
        return URL(string: "\(scheme)://\(host)\(portSuffix)\(finalPath)")
    }

    /// Converts a domain-relative key (e.g. `"docs/a.txt"`) into the full S3 bucket key.
    public func fullS3Key(forRelativeKey relativeKey: String) -> String {
        let clean = relativeKey.hasPrefix("/") ? String(relativeKey.dropFirst()) : relativeKey
        return normalizedRootPrefix + clean
    }

    /// Strips `normalizedRootPrefix` from a full S3 bucket key, returning `nil` if outside the mounted root.
    public func relativeKey(fromFullS3Key fullKey: String) -> String? {
        let prefix = normalizedRootPrefix
        if prefix.isEmpty {
            return fullKey
        }
        guard fullKey.hasPrefix(prefix) else { return nil }
        return String(fullKey.dropFirst(prefix.count))
    }
}

public struct S3Credentials: Codable, Hashable, Sendable {
    public var accessKeyId: String
    public var secretAccessKey: String
    public var sessionToken: String?

    public init(accessKeyId: String, secretAccessKey: String, sessionToken: String? = nil) {
        self.accessKeyId = accessKeyId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secretAccessKey = secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = sessionToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionToken = (token?.isEmpty == true) ? nil : token
    }
}
