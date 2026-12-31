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

    public static func buildDeleteObjectsXML(keys: [String]) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Delete xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Quiet>true</Quiet>"
        for key in keys {
            xml += "<Object><Key>\(xmlEscape(key))</Key></Object>"
        }
        xml += "</Delete>"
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

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        stack.append(elementName)
        currentText = ""
        if elementName == "Contents" {
            itemKey = nil
            itemSize = 0
            itemETag = nil
            itemLastModified = nil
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
        case (_, "Contents"):
            if let key = itemKey {
                objects.append(S3ObjectEntry(key: key, size: itemSize, etag: itemETag, lastModified: itemLastModified))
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
