import Foundation
import XCTest
@testable import S3FinderCore

final class ExclusionFilterTests: XCTestCase {
    func testExcludedNames() {
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".DS_Store"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: "._photo.jpg"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".Spotlight-V100"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".Trashes"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".fseventsd"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".TemporaryItems"))
    }

    func testNormalNamesAreAllowed() {
        XCTAssertFalse(ExclusionFilter.isExcluded(name: "báo cáo.pdf"))
        XCTAssertFalse(ExclusionFilter.isExcluded(name: ".gitignore"))
        XCTAssertFalse(ExclusionFilter.isExcluded(name: "DS_Store"))
    }

    func testKeyComponents() {
        XCTAssertTrue(ExclusionFilter.isExcluded(key: "a/b/.DS_Store"))
        XCTAssertTrue(ExclusionFilter.isExcluded(key: ".Trashes/501/x.txt"))
        XCTAssertFalse(ExclusionFilter.isExcluded(key: "a/b/c.txt"))
    }

    func testPathMapper() {
        XCTAssertEqual(PathMapper.name(ofKey: "a/b/c.txt"), "c.txt")
        XCTAssertEqual(PathMapper.name(ofKey: "a/b/"), "b")
        XCTAssertEqual(PathMapper.parentKey(ofKey: "a/b/c.txt"), "a/b/")
        XCTAssertEqual(PathMapper.parentKey(ofKey: "a/"), "")
        XCTAssertEqual(PathMapper.parentKey(ofKey: "x.txt"), "")
        XCTAssertEqual(PathMapper.childKey(parentKey: "a/", name: "b", isFolder: true), "a/b/")
    }
}

final class ProviderHelpTests: XCTestCase {
    func testEveryProviderHasHelpLinksAndSteps() {
        for provider in S3Provider.allCases {
            XCTAssertFalse(provider.credentialsSteps.isEmpty)
            XCTAssertEqual(provider.credentialsDocsURL.scheme, "https")
        }
        XCTAssertNotNil(S3Provider.backblazeB2.credentialsConsoleURL)
        XCTAssertNil(S3Provider.minioCustom.credentialsConsoleURL)
    }

    func testB2MasterKeyIsFlagged() {
        XCTAssertNotNil(S3Provider.backblazeB2.credentialWarning(accessKeyId: "0123456789ab"))
        XCTAssertNil(S3Provider.backblazeB2.credentialWarning(accessKeyId: "00423abcdef0123456789abcd"))
        XCTAssertNotNil(S3Provider.backblazeB2.troubleshootingHint(for: .accessDenied("forbidden")))
    }
}

final class EndpointNormalizationTests: XCTestCase {
    func testAddsHttpsAndTrimsSlash() {
        XCTAssertEqual(S3Profile.normalizeEndpoint("s3.eu-central-003.backblazeb2.com")?.absoluteString,
                       "https://s3.eu-central-003.backblazeb2.com")
        XCTAssertEqual(S3Profile.normalizeEndpoint("  https://x.r2.cloudflarestorage.com/ ")?.absoluteString,
                       "https://x.r2.cloudflarestorage.com")
        XCTAssertEqual(S3Profile.normalizeEndpoint("minio.example.com:9000")?.absoluteString,
                       "https://minio.example.com:9000")
    }

    func testLocalHostsDefaultToHttp() {
        XCTAssertEqual(S3Profile.normalizeEndpoint("localhost:9000")?.absoluteString, "http://localhost:9000")
        XCTAssertEqual(S3Profile.normalizeEndpoint("127.0.0.1:9000")?.absoluteString, "http://127.0.0.1:9000")
    }

    func testRejectsGarbage() {
        XCTAssertNil(S3Profile.normalizeEndpoint(""))
        XCTAssertNil(S3Profile.normalizeEndpoint("ftp://host"))
    }

    func testRegionInferenceWorksWithoutScheme() {
        XCTAssertEqual(S3Provider.backblazeB2.inferRegion(from: "s3.eu-central-003.backblazeb2.com"), "eu-central-003")
    }
}
