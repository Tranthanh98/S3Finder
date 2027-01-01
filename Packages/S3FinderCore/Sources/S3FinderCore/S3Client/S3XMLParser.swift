import Foundation

public struct S3ErrorResponse: Equatable, Sendable {
    public let code: String?
    public let message: String?

    public init(code: String?, message: String?) {
        self.code = code
        self.message = message
    }
}

public enum S3XMLParser {
    public static func parseListBuckets(_ data: Data) throws -> [S3BucketSummary] {
        guard !data.isEmpty else { return [] }
        let delegate = ListBucketsDelegate()
        try parse(data: data, delegate: delegate)
        return delegate.buckets
    }

    public static func parseListObjectsV2(_ data: Data) throws -> S3ListResult {
        let delegate = ListObjectsV2Delegate()
        try parse(data: data, delegate: delegate)
        return S3ListResult(
            objects: delegate.objects,
            commonPrefixes: delegate.commonPrefixes,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    public static func parseError(_ data: Data) -> S3ErrorResponse? {
        guard !data.isEmpty else { return nil }
        let delegate = ErrorXMLDelegate()
        do {
            try parse(data: data, delegate: delegate)
            if delegate.code == nil && delegate.message == nil { return nil }
            return S3ErrorResponse(code: delegate.code, message: delegate.message)
        } catch {
            return nil
        }
    }

    public static func parseDeleteResult(_ data: Data) throws -> [S3DeleteFailure] {
        guard !data.isEmpty else { return [] }
        let delegate = DeleteResultDelegate()
        try parse(data: data, delegate: delegate)
        return delegate.failures
    }

    public static func parseInitiateMultipartUpload(_ data: Data) throws -> String {
        let delegate = InitiateMultipartDelegate()
        try parse(data: data, delegate: delegate)
        guard let uploadID = delegate.uploadID, !uploadID.isEmpty else {
            throw S3Error.xmlParseError("Missing UploadId in InitiateMultipartUploadResult")
        }
        return uploadID
    }

    public static func parseCopyPartResult(_ data: Data) throws -> String {
        let delegate = CopyETagDelegate()
        try parse(data: data, delegate: delegate)
        guard let etag = delegate.etag, !etag.isEmpty else {
            throw S3Error.xmlParseError("Missing ETag in CopyPartResult")
        }
        return etag
    }

    public static func parseBucketVersioning(_ data: Data) throws -> S3BucketVersioningStatus {
        guard !data.isEmpty else { return .disabled }
        let delegate = BucketVersioningDelegate()
        try parse(data: data, delegate: delegate)
        return delegate.status
    }

    public static func parseListObjectVersions(_ data: Data) throws -> S3VersionListResult {
        let delegate = ListObjectVersionsDelegate()
        try parse(data: data, delegate: delegate)
        return S3VersionListResult(
            versions: delegate.versions,
            isTruncated: delegate.isTruncated,
            nextKeyMarker: delegate.nextKeyMarker,
            nextVersionIdMarker: delegate.nextVersionIdMarker
        )
    }

    public static func buildDeleteObjectsXML(keys: [String]) -> Data {
        buildDeleteObjectVersionsXML(targets: keys.map { S3VersionDeleteTarget(key: $0, versionId: nil) })
    }

    public static func buildDeleteObjectVersionsXML(targets: [S3VersionDeleteTarget]) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Delete xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Quiet>true</Quiet>"
        for target in targets {
            xml += "<Object><Key>\(xmlEscape(target.key))</Key>"
            if let versionId = target.versionId, !versionId.isEmpty {
                xml += "<VersionId>\(xmlEscape(versionId))</VersionId>"
            }
            xml += "</Object>"
        }
        xml += "</Delete>"
        return Data(xml.utf8)
    }

    public static func buildRestoreObjectXML(days: Int, tier: S3RestoreTier) -> Data {
        let safeDays = max(1, days)
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <RestoreRequest xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Days>\(safeDays)</Days><GlacierJobParameters><Tier>\(xmlEscape(tier.rawValue))</Tier></GlacierJobParameters></RestoreRequest>
        """
        return Data(xml.utf8)
    }

    public static func buildCompleteMultipartUploadXML(parts: [S3CompletedPart]) -> Data {
        let sorted = parts.sorted { $0.partNumber < $1.partNumber }
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
        for part in sorted {
            xml += "<Part><PartNumber>\(part.partNumber)</PartNumber><ETag>\"\(xmlEscape(part.etag))\"</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        return Data(xml.utf8)
    }

    public static func xmlEscape(_ text: String) -> String {
        var escaped = String()
        escaped.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&quot;"
            case "'": escaped += "&apos;"
            default: escaped.append(ch)
            }
        }
        return escaped
    }

    public static func parseISO8601Date(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: trimmed) {
            return d
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    public static func parseHTTPDate(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: string.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parse(data: Data, delegate: XMLParserDelegate) throws {
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "Unknown XML error"
            throw S3Error.xmlParseError(reason)
        }
    }
}

// MARK: - XMLParser Delegates

private final class ListBucketsDelegate: NSObject, XMLParserDelegate {
    var buckets: [S3BucketSummary] = []
    private var stack: [String] = []
    private var currentText = ""
    private var bucketName: String?
    private var creationDate: Date?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        stack.append(elementName)
        currentText = ""
        if elementName == "Bucket" {
            bucketName = nil
            creationDate = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let parent = stack.count >= 2 ? stack[stack.count - 2] : nil
        switch (parent, elementName) {
        case ("Bucket", "Name"):
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { bucketName = trimmed }
        case ("Bucket", "CreationDate"):
            creationDate = S3XMLParser.parseISO8601Date(currentText)
        case (_, "Bucket"):
            if let name = bucketName {
                buckets.append(S3BucketSummary(name: name, creationDate: creationDate))
            }
        default:
            break
        }
        _ = stack.popLast()
        currentText = ""
    }
}

private final class ListObjectsV2Delegate: NSObject, XMLParserDelegate {
    var objects: [S3ObjectEntry] = []
    var commonPrefixes: [String] = []
    var isTruncated = false
    var nextContinuationToken: String?

    private var stack: [String] = []
    private var currentText = ""

    private var itemKey: String?
    private var itemSize: Int64 = 0
    private var itemETag: String?
    private var itemLastModified: Date?
    private var itemStorageClass: String?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        stack.append(elementName)
        currentText = ""
        if elementName == "Contents" {
            itemKey = nil
            itemSize = 0
            itemETag = nil
            itemLastModified = nil
            itemStorageClass = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let parent = stack.count >= 2 ? stack[stack.count - 2] : nil

        switch (parent, elementName) {
        case ("ListBucketResult", "IsTruncated"):
            isTruncated = currentText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        case ("ListBucketResult", "NextContinuationToken"):
            let token = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            nextContinuationToken = token.isEmpty ? nil : token
        case ("Contents", "Key"):
            itemKey = currentText
        case ("Contents", "Size"):
            itemSize = Int64(currentText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        case ("Contents", "ETag"):
            itemETag = currentText
        case ("Contents", "LastModified"):
            itemLastModified = S3XMLParser.parseISO8601Date(currentText)
        case ("Contents", "StorageClass"):
            itemStorageClass = currentText
        case (_, "Contents"):
            if let key = itemKey {
                objects.append(S3ObjectEntry(
                    key: key,
                    size: itemSize,
                    etag: itemETag,
                    lastModified: itemLastModified,
                    storageClass: itemStorageClass
                ))
            }
        case ("CommonPrefixes", "Prefix"):
            if !currentText.isEmpty {
                commonPrefixes.append(currentText)
            }
        default:
            break
        }

        _ = stack.popLast()
        currentText = ""
    }
}

private final class ErrorXMLDelegate: NSObject, XMLParserDelegate {
    var code: String?
    var message: String?
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "Code" {
            code = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if elementName == "Message" {
            message = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        currentText = ""
    }
}

private final class DeleteResultDelegate: NSObject, XMLParserDelegate {
    var failures: [S3DeleteFailure] = []
    private var inError = false
    private var currentText = ""
    private var key = ""
    private var code = ""
    private var message = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        if elementName == "Error" {
            inError = true
            key = ""
            code = ""
            message = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if inError {
            switch elementName {
            case "Key": key = currentText
            case "Code": code = currentText
            case "Message": message = currentText
            case "Error":
                failures.append(S3DeleteFailure(key: key, code: code, message: message))
                inError = false
            default: break
            }
        }
        currentText = ""
    }
}

private final class InitiateMultipartDelegate: NSObject, XMLParserDelegate {
    var uploadID: String?
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "UploadId" {
            uploadID = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        currentText = ""
    }
}

private final class CopyETagDelegate: NSObject, XMLParserDelegate {
    var etag: String?
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "ETag" {
            etag = S3ObjectEntry.cleanETag(currentText)
        }
        currentText = ""
    }
}

private final class BucketVersioningDelegate: NSObject, XMLParserDelegate {
    var status: S3BucketVersioningStatus = .disabled
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "Status" {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            switch trimmed.lowercased() {
            case "enabled": status = .enabled
            case "suspended": status = .suspended
            case "": status = .disabled
            default: status = .unknown
            }
        }
        currentText = ""
    }
}

private final class ListObjectVersionsDelegate: NSObject, XMLParserDelegate {
    var versions: [S3ObjectVersion] = []
    var isTruncated = false
    var nextKeyMarker: String?
    var nextVersionIdMarker: String?

    private var stack: [String] = []
    private var currentText = ""

    private var itemKey: String?
    private var itemVersionId: String?
    private var itemIsLatest = false
    private var itemSize: Int64 = 0
    private var itemETag: String?
    private var itemLastModified: Date?
    private var itemStorageClass: String?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        stack.append(elementName)
        currentText = ""
        if elementName == "Version" || elementName == "DeleteMarker" {
            itemKey = nil
            itemVersionId = nil
            itemIsLatest = false
            itemSize = 0
            itemETag = nil
            itemLastModified = nil
            itemStorageClass = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let parent = stack.count >= 2 ? stack[stack.count - 2] : nil

        switch (parent, elementName) {
        case ("ListVersionsResult", "IsTruncated"):
            isTruncated = currentText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        case ("ListVersionsResult", "NextKeyMarker"):
            let val = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            nextKeyMarker = val.isEmpty ? nil : val
        case ("ListVersionsResult", "NextVersionIdMarker"):
            let val = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            nextVersionIdMarker = val.isEmpty ? nil : val
        case ("Version", "Key"), ("DeleteMarker", "Key"):
            itemKey = currentText
        case ("Version", "VersionId"), ("DeleteMarker", "VersionId"):
            itemVersionId = currentText
        case ("Version", "IsLatest"), ("DeleteMarker", "IsLatest"):
            itemIsLatest = currentText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        case ("Version", "Size"):
            itemSize = Int64(currentText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        case ("Version", "ETag"):
            itemETag = currentText
        case ("Version", "LastModified"), ("DeleteMarker", "LastModified"):
            itemLastModified = S3XMLParser.parseISO8601Date(currentText)
        case ("Version", "StorageClass"):
            itemStorageClass = currentText
        case (_, "Version"):
            if let key = itemKey {
                versions.append(S3ObjectVersion(
                    key: key,
                    versionId: itemVersionId,
                    isLatest: itemIsLatest,
                    isDeleteMarker: false,
                    size: itemSize,
                    etag: itemETag,
                    lastModified: itemLastModified,
                    storageClass: itemStorageClass
                ))
            }
        case (_, "DeleteMarker"):
            if let key = itemKey {
                versions.append(S3ObjectVersion(
                    key: key,
                    versionId: itemVersionId,
                    isLatest: itemIsLatest,
                    isDeleteMarker: true,
                    size: 0,
                    etag: nil,
                    lastModified: itemLastModified,
                    storageClass: nil
                ))
            }
        default:
            break
        }

        _ = stack.popLast()
        currentText = ""
    }
}
