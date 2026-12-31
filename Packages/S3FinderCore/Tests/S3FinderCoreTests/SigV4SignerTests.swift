import Foundation
import XCTest
@testable import S3FinderCore

final class SigV4SignerTests: XCTestCase {
    /// AWS docs "GET Object" example (Signature Calculations for the Authorization Header).
    func testAwsDocumentationGetObjectVector() throws {
        let creds = S3Credentials(
            accessKeyId: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        )
        let signer = SigV4Signer(credentials: creds, region: "us-east-1")
        let date = Date(timeIntervalSince1970: 1_369_353_600) // 2013-05-24T00:00:00Z
        let request = try signer.signedRequest(
            method: "GET",
            url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!,
            canonicalPath: "/test.txt",
            headers: ["Range": "bytes=0-9"],
            payloadHash: .empty,
            date: date
        )
        let auth = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(
            auth,
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, "
                + "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, "
                + "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
        )
    }

    func testUriEncoding() {
        XCTAssertEqual(SigV4Signer.uriEncode("a b/ü~.txt", encodeSlash: false), "a%20b/%C3%BC~.txt")
        XCTAssertEqual(SigV4Signer.uriEncode("a/b", encodeSlash: true), "a%2Fb")
    }

    func testCanonicalQueryIsSortedAndEncoded() {
        let q = SigV4Signer.canonicalQueryString(from: [("prefix", "a b/"), ("list-type", "2")])
        XCTAssertEqual(q, "list-type=2&prefix=a%20b%2F")
    }
}
