import Foundation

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
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, provider, endpointURL, region, bucket, rootPrefix
        case addressingStyle, isReadOnly, isEnabled, pollIntervalSeconds, createdAt, updatedAt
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
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    /// Stable domain identifier string for NSFileProviderDomain.
    public var domainIdentifier: String {
        id.uuidString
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
