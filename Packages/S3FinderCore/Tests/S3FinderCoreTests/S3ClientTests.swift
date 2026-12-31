import Foundation
import XCTest
@testable import S3FinderCore

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        let (status, headers, body) = Self.handler?(request) ?? (500, [:], Data())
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
}
