import Foundation
import XCTest
@testable import S3FinderCore

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var _handler: ((URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) private static var _requests: [URLRequest] = []

    static var handler: ((URLRequest) -> (Int, [String: String], Data))? {
        get { stateLock.withLock { _handler } }
        set { stateLock.withLock { _handler = newValue } }
    }

    static var requests: [URLRequest] {
        get { stateLock.withLock { _requests } }
        set { stateLock.withLock { _requests = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: ((URLRequest) -> (Int, [String: String], Data))? = Self.stateLock.withLock {
            Self._requests.append(request)
            return Self._handler
        }
        let (status, headers, body) = currentHandler?(request) ?? (500, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class S3ClientTests: XCTestCase {
    private func makeClient(style: S3AddressingStyle) -> S3Client {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let profile = S3Profile(
            displayName: "t",
            provider: .minioCustom,
            endpointURL: URL(string: "https://s3.example.com")!,
            bucket: "my-bucket",
            addressingStyle: style
        )
        return S3Client(
            profile: profile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config)
        )
    }

    override func setUp() {
        StubURLProtocol.requests = []
        StubURLProtocol.handler = nil
    }

    func testHeadBucketPathStyleIsSigned() async throws {
        StubURLProtocol.handler = { _ in (200, [:], Data()) }
        try await makeClient(style: .pathStyle).headBucket()
        let req = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(req.httpMethod, "HEAD")
        XCTAssertEqual(req.url?.host, "s3.example.com")
        XCTAssertTrue(req.url?.path.hasPrefix("/my-bucket") == true)
        XCTAssertTrue(req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256") == true)
    }

    func testVirtualHostedPutsBucketInHost() async throws {
        StubURLProtocol.handler = { _ in (200, [:], Data()) }
        try await makeClient(style: .virtualHosted).headBucket()
        XCTAssertEqual(StubURLProtocol.requests.first?.url?.host, "my-bucket.s3.example.com")
    }

    func testListObjectsParsesResponse() async throws {
        let xml = """
        <ListBucketResult><IsTruncated>false</IsTruncated>
        <Contents><Key>a.txt</Key><LastModified>2024-01-01T00:00:00.000Z</LastModified><ETag>"x"</ETag><Size>3</Size></Contents>
        <CommonPrefixes><Prefix>dir/</Prefix></CommonPrefixes></ListBucketResult>
        """
        StubURLProtocol.handler = { _ in (200, [:], Data(xml.utf8)) }
        let result = try await makeClient(style: .pathStyle).listObjectsV2(prefix: "", delimiter: "/", continuationToken: nil, maxKeys: 1000)
        XCTAssertEqual(result.objects.map(\.key), ["a.txt"])
        XCTAssertEqual(result.commonPrefixes, ["dir/"])
        let query = StubURLProtocol.requests.first?.url?.query ?? ""
        XCTAssertTrue(query.contains("list-type=2"))
        XCTAssertTrue(query.contains("delimiter=%2F"))
    }

    func testAccessDeniedMapsToError() async {
        let xml = "<Error><Code>AccessDenied</Code><Message>nope</Message></Error>"
        StubURLProtocol.handler = { _ in (403, [:], Data(xml.utf8)) }
        do {
            _ = try await makeClient(style: .pathStyle).listObjectsV2(prefix: "", delimiter: "/", continuationToken: nil, maxKeys: 10)
            XCTFail("expected error")
        } catch let error as S3Error {
            if case .accessDenied = error { return }
            XCTFail("unexpected \(error)")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRetriesOn503ThenSucceeds() async throws {
        let lock = NSLock()
        nonisolated(unsafe) var calls = 0
        StubURLProtocol.handler = { _ in
            let n = lock.withLock { calls += 1; return calls }
            if n < 3 {
                return (503, [:], Data("<Error><Code>ServiceUnavailable</Code><Message>busy</Message></Error>".utf8))
            }
            return (200, [:], Data())
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let profile = S3Profile(
            displayName: "t",
            provider: .minioCustom,
            endpointURL: URL(string: "https://s3.example.com")!,
            bucket: "my-bucket"
        )
        let client = S3Client(
            profile: profile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config),
            retryPolicy: RetryPolicy(maxAttempts: 4, baseDelay: 0.001, maxDelay: 0.01, jitterRatio: 0)
        )
        try await client.headBucket()
        XCTAssertEqual(calls, 3)
    }

    func testParallelMultipartUploadCompletesInOrder() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("s3finder-mp-\(UUID().uuidString).bin")
        let payload = Data(repeating: 0xAB, count: 5000) // 5 parts of 1000 bytes
        try payload.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let lock = NSLock()
        nonisolated(unsafe) var uploadedParts: Set<Int> = []
        nonisolated(unsafe) var completeBody = ""

        StubURLProtocol.handler = { req in
            let query = req.url?.query ?? ""
            if req.httpMethod == "POST", query.contains("uploads") {
                return (200, [:], Data("<InitiateMultipartUploadResult><UploadId>up-1</UploadId></InitiateMultipartUploadResult>".utf8))
            }
            if req.httpMethod == "PUT", query.contains("partNumber="),
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let partStr = comps.queryItems?.first(where: { $0.name == "partNumber" })?.value,
               let partNum = Int(partStr) {
                lock.withLock { _ = uploadedParts.insert(partNum) }
                return (200, ["ETag": "\"etag-\(partNum)\""], Data())
            }
            if req.httpMethod == "POST", query.contains("uploadId=up-1") {
                let bodyData: Data? = req.httpBody ?? req.httpBodyStream.map { stream in
                    stream.open()
                    defer { stream.close() }
                    var collected = Data()
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buffer, maxLength: buffer.count)
                        if read > 0 { collected.append(buffer, count: read) } else { break }
                    }
                    return collected
                }
                if let bodyData {
                    lock.withLock { completeBody = String(decoding: bodyData, as: UTF8.self) }
                }
                return (200, [:], Data("<CompleteMultipartUploadResult><ETag>\"final-etag\"</ETag></CompleteMultipartUploadResult>".utf8))
            }
            return (500, [:], Data())
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let profile = S3Profile(
            displayName: "t",
            provider: .minioCustom,
            endpointURL: URL(string: "https://s3.example.com")!,
            bucket: "my-bucket"
        )
        let client = S3Client(
            profile: profile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config),
            retryPolicy: .none,
            multipartConcurrency: 3,
            multipartThresholdBytes: 2000,
            multipartPartSizeBytes: 1000
        )

        let progress = Progress()
        let meta = try await client.uploadObject(key: "big.bin", from: tempFile, contentType: "application/octet-stream", progress: progress)
        XCTAssertEqual(meta.size, 5000)
        XCTAssertEqual(meta.etag, "final-etag")
        XCTAssertEqual(uploadedParts, [1, 2, 3, 4, 5])
        XCTAssertEqual(progress.completedUnitCount, 5000)
        // Verify CompleteMultipartUpload XML lists parts in ascending order 1..5.
        let idx1 = try XCTUnwrap(completeBody.range(of: "<PartNumber>1</PartNumber>")?.lowerBound)
        let idx5 = try XCTUnwrap(completeBody.range(of: "<PartNumber>5</PartNumber>")?.lowerBound)
        XCTAssertLessThan(idx1, idx5)
    }
}
