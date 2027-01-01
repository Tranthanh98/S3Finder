import CryptoKit
import Foundation

public struct SigV4Signer: Sendable {
    public static let emptyPayloadSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    public static let unsignedPayload = "UNSIGNED-PAYLOAD"

    public enum PayloadHash: Sendable {
        case empty
        case data(Data)
        case unsigned
        case precomputed(String)

        public var headerValue: String {
            switch self {
            case .empty:
                return SigV4Signer.emptyPayloadSHA256
            case .data(let data):
                return SigV4Signer.sha256Hex(data)
            case .unsigned:
                return SigV4Signer.unsignedPayload
            case .precomputed(let hex):
                return hex
            }
        }
    }

    public let credentials: S3Credentials
    public let region: String
    public let service: String

    public init(credentials: S3Credentials, region: String, service: String = "s3") {
        self.credentials = credentials
        self.region = region
        self.service = service
    }

    /// Signs an HTTP request using AWS Signature Version 4.
    /// - Parameters:
    ///   - method: HTTP method (`GET`, `PUT`, `HEAD`, `POST`, `DELETE`).
    ///   - url: Target URL (already properly percent-encoded).
    ///   - canonicalPath: Pre-encoded canonical URI path (e.g. `"/my-bucket/folder/hello%20world.txt"`).
    ///   - queryItems: Unencoded query key-value pairs; sorted and RFC-3986 encoded per SigV4 rules.
    ///   - headers: Additional HTTP headers (e.g. `Content-Type`, `Content-MD5`, `x-amz-copy-source`).
    ///   - payloadHash: Payload digest strategy.
    ///   - date: Signing timestamp (injectable for deterministic unit testing).
    public func signedRequest(
        method: String,
        url: URL,
        canonicalPath: String,
        queryItems: [(String, String)] = [],
        headers: [String: String] = [:],
        payloadHash: PayloadHash = .empty,
        date: Date = Date()
    ) throws -> URLRequest {
        guard let host = url.host, !host.isEmpty else {
            throw S3Error.invalidConfiguration("URL missing host: \(url.absoluteString)")
        }

        let hostHeader = Self.formatHostHeader(url: url)
        let (amzDate, dateStamp) = Self.formatDates(date)
        let payloadDigest = payloadHash.headerValue

        var allHeaders: [String: String] = [:]
        for (key, value) in headers {
            allHeaders[key.lowercased()] = Self.normalizeHeaderValue(value)
        }
        allHeaders["host"] = hostHeader
        allHeaders["x-amz-date"] = amzDate
        allHeaders["x-amz-content-sha256"] = payloadDigest
        if let token = credentials.sessionToken, !token.isEmpty {
            allHeaders["x-amz-security-token"] = Self.normalizeHeaderValue(token)
        }

        let sortedHeaderKeys = allHeaders.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys
            .map { "\($0):\(allHeaders[$0]!)\n" }
            .joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        let normalizedPath = canonicalPath.isEmpty ? "/" : (canonicalPath.hasPrefix("/") ? canonicalPath : "/" + canonicalPath)
        let canonicalQuery = Self.canonicalQueryString(from: queryItems)

        let canonicalRequest = [
            method.uppercased(),
            normalizedPath,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadDigest
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let canonicalRequestHash = Self.sha256Hex(Data(canonicalRequest.utf8))
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            canonicalRequestHash
        ].joined(separator: "\n")

        let signingKey = Self.deriveSigningKey(
            secretKey: credentials.secretAccessKey,
            dateStamp: dateStamp,
            region: region,
            service: service
        )
        let signature = Self.hmacSHA256Hex(key: signingKey, data: Data(stringToSign.utf8))
        let authorization = "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyId)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadDigest, forHTTPHeaderField: "x-amz-content-sha256")
        if let token = credentials.sessionToken, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "x-amz-security-token")
        }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")

        return request
    }

    /// Generates an AWS Signature Version 4 presigned URL (Query String Authentication).
    /// - Parameters:
    ///   - method: HTTP method (defaults to `"GET"`).
    ///   - url: Base target URL without SigV4 query parameters.
    ///   - canonicalPath: Pre-encoded canonical URI path (e.g. `"/my-bucket/photo%201.jpg"`).
    ///   - queryItems: Additional unencoded query items (e.g. `response-content-disposition`).
    ///   - expiresIn: Validity duration in seconds (`1 ... 604_800`, max 7 days per SigV4).
    ///   - date: Signing timestamp (injectable for deterministic unit testing).
    public func presignedURL(
        method: String = "GET",
        url: URL,
        canonicalPath: String,
        queryItems: [(String, String)] = [],
        expiresIn: TimeInterval,
        date: Date = Date()
    ) throws -> URL {
        guard let scheme = url.scheme, !scheme.isEmpty,
              let host = url.host, !host.isEmpty else {
            throw S3Error.invalidConfiguration("URL missing scheme or host: \(url.absoluteString)")
        }

        let expiresSeconds = Int(expiresIn.rounded(.towardZero))
        guard expiresSeconds >= 1 && expiresSeconds <= S3FinderConstants.maxPresignedURLExpirySeconds else {
            throw S3Error.invalidConfiguration(
                "Presigned URL expiry must be between 1 and \(S3FinderConstants.maxPresignedURLExpirySeconds) seconds."
            )
        }

        let hostHeader = Self.formatHostHeader(url: url)
        let (amzDate, dateStamp) = Self.formatDates(date)
        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"

        var allQuery = queryItems
        allQuery.append(("X-Amz-Algorithm", "AWS4-HMAC-SHA256"))
        allQuery.append(("X-Amz-Credential", "\(credentials.accessKeyId)/\(credentialScope)"))
        allQuery.append(("X-Amz-Date", amzDate))
        allQuery.append(("X-Amz-Expires", String(expiresSeconds)))
        allQuery.append(("X-Amz-SignedHeaders", "host"))
        if let token = credentials.sessionToken, !token.isEmpty {
            allQuery.append(("X-Amz-Security-Token", token))
        }

        let normalizedPath = canonicalPath.isEmpty ? "/" : (canonicalPath.hasPrefix("/") ? canonicalPath : "/" + canonicalPath)
        let canonicalQuery = Self.canonicalQueryString(from: allQuery)
        let canonicalHeaders = "host:\(hostHeader)\n"
        let signedHeaders = "host"

        let canonicalRequest = [
            method.uppercased(),
            normalizedPath,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            Self.unsignedPayload
        ].joined(separator: "\n")

        let canonicalRequestHash = Self.sha256Hex(Data(canonicalRequest.utf8))
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            canonicalRequestHash
        ].joined(separator: "\n")

        let signingKey = Self.deriveSigningKey(
            secretKey: credentials.secretAccessKey,
            dateStamp: dateStamp,
            region: region,
            service: service
        )
        let signature = Self.hmacSHA256Hex(key: signingKey, data: Data(stringToSign.utf8))

        let portSuffix = url.port.map { port -> String in
            let lowerScheme = scheme.lowercased()
            if (lowerScheme == "https" && port == 443) || (lowerScheme == "http" && port == 80) {
                return ""
            }
            return ":\(port)"
        } ?? ""

        let finalURLString = "\(scheme)://\(host)\(portSuffix)\(normalizedPath)?\(canonicalQuery)&X-Amz-Signature=\(signature)"
        guard let presigned = URL(string: finalURLString) else {
            throw S3Error.invalidConfiguration("Failed to construct presigned URL")
        }
        return presigned
    }

    // MARK: - Canonicalization Helpers

    public static func uriEncode(_ input: String, encodeSlash: Bool) -> String {
        var result = String()
        result.reserveCapacity(input.utf8.count)
        for byte in input.utf8 {
            if isUnreserved(byte) || (!encodeSlash && byte == 0x2F) {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    public static func canonicalQueryString(from items: [(String, String)]) -> String {
        items
            .map { (uriEncode($0.0, encodeSlash: true), uriEncode($0.1, encodeSlash: true)) }
            .sorted { lhs, rhs in
                if lhs.0 == rhs.0 {
                    return lhs.1 < rhs.1
                }
                return lhs.0 < rhs.0
            }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
    }

    public static func formatHostHeader(url: URL) -> String {
        let host = url.host ?? ""
        guard let port = url.port else { return host }
        let scheme = url.scheme?.lowercased()
        if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) {
            return host
        }
        return "\(host):\(port)"
    }

    public static func formatDates(_ date: Date) -> (amzDate: String, dateStamp: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let dateStamp = String(format: "%04d%02d%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
        let amzDate = String(
            format: "%@T%02d%02d%02dZ",
            dateStamp,
            c.hour ?? 0,
            c.minute ?? 0,
            c.second ?? 0
        )
        return (amzDate, dateStamp)
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func contentMD5Base64(_ data: Data) -> String {
        let digest = Insecure.MD5.hash(data: data)
        return Data(digest).base64EncodedString()
    }

    // MARK: - Private Crypto & Encoding

    private static func deriveSigningKey(
        secretKey: String,
        dateStamp: String,
        region: String,
        service: String
    ) -> SymmetricKey {
        let kSecret = SymmetricKey(data: Data(("AWS4" + secretKey).utf8))
        let kDate = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(dateStamp.utf8), using: kSecret)))
        let kRegion = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(region.utf8), using: kDate)))
        let kService = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(service.utf8), using: kRegion)))
        return SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("aws4_request".utf8), using: kService)))
    }

    private static func hmacSHA256Hex(key: SymmetricKey, data: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeHeaderValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = String()
        result.reserveCapacity(trimmed.count)
        var previousWasSpace = false
        for ch in trimmed {
            if ch == " " || ch == "\t" {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.append(ch)
                previousWasSpace = false
            }
        }
        return result
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D // -
            || byte == 0x2E // .
            || byte == 0x5F // _
            || byte == 0x7E // ~
    }
}
