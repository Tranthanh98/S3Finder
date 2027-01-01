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

    /// AWS docs official SigV4 Presigned URL example ("Authenticating Requests: Using Query Parameters").
    func testAwsDocumentationPresignedGetObjectVector() throws {
        let creds = S3Credentials(
            accessKeyId: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        )
        let signer = SigV4Signer(credentials: creds, region: "us-east-1")
        let date = Date(timeIntervalSince1970: 1_369_353_600) // 2013-05-24T00:00:00Z
        let presigned = try signer.presignedURL(
            method: "GET",
            url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!,
            canonicalPath: "/test.txt",
            expiresIn: 86_400,
            date: date
        )
        XCTAssertEqual(
            presigned.absoluteString,
            "https://examplebucket.s3.amazonaws.com/test.txt"
                + "?X-Amz-Algorithm=AWS4-HMAC-SHA256"
                + "&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request"
                + "&X-Amz-Date=20130524T000000Z"
                + "&X-Amz-Expires=86400"
                + "&X-Amz-SignedHeaders=host"
                + "&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
        )
    }

    func testPresignedURLIncludesSessionTokenAndValidatesExpiry() throws {
        let creds = S3Credentials(
            accessKeyId: "ASIAEXAMPLE",
            secretAccessKey: "secret",
            sessionToken: "tok/en+1"
        )
        let signer = SigV4Signer(credentials: creds, region: "auto")
        let baseURL = URL(string: "https://acct.r2.cloudflarestorage.com/my-bucket/hello%20world.png")!
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        let url = try signer.presignedURL(
            url: baseURL,
            canonicalPath: "/my-bucket/hello%20world.png",
            expiresIn: 3600,
            date: date
        )
        XCTAssertTrue(url.absoluteString.contains("X-Amz-Security-Token=tok%2Fen%2B1"))
        XCTAssertTrue(url.absoluteString.contains("X-Amz-Expires=3600"))
        XCTAssertTrue(url.absoluteString.contains("&X-Amz-Signature="))

        XCTAssertThrowsError(try signer.presignedURL(url: baseURL, canonicalPath: "/my-bucket/a", expiresIn: 0, date: date))
        XCTAssertThrowsError(try signer.presignedURL(url: baseURL, canonicalPath: "/my-bucket/a", expiresIn: 604_801, date: date))
    }
}
