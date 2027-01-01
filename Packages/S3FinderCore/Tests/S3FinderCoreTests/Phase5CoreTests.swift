import Foundation
import XCTest
@testable import S3FinderCore

final class Phase5CoreTests: XCTestCase {
    // MARK: - Public URL & Profile Backwards Compatibility

    func testPublicURLGenerationAndEncoding() {
        let profile = S3Profile(
            displayName: "R2 Media",
            provider: .cloudflareR2,
            endpointURL: URL(string: "https://acct.r2.cloudflarestorage.com")!,
            bucket: "media",
            rootPrefix: "uploads",
            publicBaseURL: S3Profile.normalizePublicBaseURL("cdn.example.com/assets/")
        )

        let fullKey = profile.fullS3Key(forRelativeKey: "2026/photo 1 (final).png")
        let publicURL = profile.publicURL(forFullS3Key: fullKey)
        XCTAssertEqual(
            publicURL?.absoluteString,
            "https://cdn.example.com/assets/uploads/2026/photo%201%20%28final%29.png"
        )
    }

    func testProfileDecodingDefaultsForLegacyJSON() throws {
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "displayName": "Old Bucket",
          "provider": "backblazeB2",
          "endpointURL": "https://s3.us-west-004.backblazeb2.com",
          "region": "us-west-004",
          "bucket": "my-b2",
          "rootPrefix": "",
          "addressingStyle": "pathStyle",
          "isReadOnly": false,
          "isEnabled": true,
          "createdAt": 0,
          "updatedAt": 0
        }
        """
        let profile = try JSONDecoder().decode(S3Profile.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(profile.publicBaseURL)
        XCTAssertTrue(profile.generateThumbnails)
        XCTAssertEqual(profile.pollIntervalSeconds, S3FinderConstants.defaultPollIntervalSeconds)
    }

    func testClientPresignedGetURLRespectsAddressingStyle() throws {
        let pathProfile = S3Profile(
            displayName: "B2",
            provider: .backblazeB2,
            endpointURL: URL(string: "https://s3.us-west-004.backblazeb2.com")!,
            region: "us-west-004",
            bucket: "photos",
            addressingStyle: .pathStyle
        )
        let client = S3Client(
            profile: pathProfile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK")
        )
        let url = try client.presignedGetURL(key: "dir/my photo.jpg", expiry: .oneHour, date: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(url.host, "s3.us-west-004.backblazeb2.com")
        XCTAssertEqual(url.path, "/photos/dir/my photo.jpg")
        XCTAssertTrue(url.absoluteString.contains("/photos/dir/my%20photo.jpg?"))
        XCTAssertTrue(url.absoluteString.contains("X-Amz-Expires=3600"))
    }

    // MARK: - ActivityStore

    func testActivityStoreLifecycleProgressPruningAndStaleRecovery() throws {
        let store = try ActivityStore(path: nil, historyLimit: 3, postNotifications: false)
        let t0 = Date(timeIntervalSince1970: 1_000)

        let upload = TransferActivity(
            id: "u1",
            domainID: "dom-1",
            bucketName: "B2",
            kind: .upload,
            state: .inProgress,
            itemName: "video.mp4",
            s3Key: "video.mp4",
            bytesCompleted: 0,
            bytesTotal: 1000,
            startedAt: t0,
            updatedAt: t0
        )
        try store.upsert(upload)
        try store.updateProgress(id: "u1", bytesCompleted: 500, bytesTotal: 1000, bytesPerSecond: 250, at: t0.addingTimeInterval(2))

        let active = try store.activeActivities()
        XCTAssertEqual(active.count, 1)
        XCTAssertEqual(active.first?.bytesCompleted, 500)
        XCTAssertEqual(active.first?.bytesPerSecond, 250)

        try store.finish(id: "u1", state: .completed, bytesCompleted: 1000, bytesTotal: 1000, at: t0.addingTimeInterval(4))
        XCTAssertTrue(try store.activeActivities().isEmpty)

        // Add 4 more finished activities; historyLimit = 3 should keep only the 3 newest.
        for i in 2...5 {
            let ts = t0.addingTimeInterval(Double(i * 10))
            try store.upsert(TransferActivity(
                id: "f\(i)",
                domainID: "dom-1",
                bucketName: "B2",
                kind: .download,
                state: i == 5 ? .failed : .completed,
                itemName: "file\(i).txt",
                s3Key: "file\(i).txt",
                errorMessage: i == 5 ? "AccessDenied" : nil,
                startedAt: ts,
                updatedAt: ts,
                finishedAt: ts
            ))
        }
        let history = try store.recentFinished(limit: 10)
        XCTAssertEqual(history.map(\.id), ["f5", "f4", "f3"])

        // Stale inProgress recovery
        let staleTime = Date(timeIntervalSince1970: 100)
        try store.upsert(TransferActivity(
            id: "stale",
            domainID: "dom-2",
            bucketName: "R2",
            kind: .download,
            state: .inProgress,
            itemName: "stuck.bin",
            s3Key: "stuck.bin",
            startedAt: staleTime,
            updatedAt: staleTime
        ))
        let recovered = try store.markStaleInProgress(forDomainID: "dom-2", olderThan: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(recovered, 1)
        XCTAssertTrue(try store.activeActivities().isEmpty)

        // Heartbeat touch() prevents stale recovery on long-running active operations
        try store.upsert(TransferActivity(
            id: "long-op",
            domainID: "dom-2",
            bucketName: "R2",
            kind: .move,
            state: .inProgress,
            itemName: "archive",
            s3Key: "archive/",
            startedAt: staleTime,
            updatedAt: staleTime
        ))
        try store.touch(id: "long-op", at: Date(timeIntervalSince1970: 250))
        let recoveredAfterTouch = try store.markStaleInProgress(forDomainID: "dom-2", olderThan: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(recoveredAfterTouch, 0)
        XCTAssertEqual(try store.activeActivities().map(\.id), ["long-op"])
    }

    // MARK: - ThumbnailCache

    func testThumbnailCacheReadWriteAndLRUEviction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3finder-thumb-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ThumbnailCache(directoryURL: dir, maxBytes: 2500)
        XCTAssertEqual(ThumbnailCache.sizeBucket(forMaxPixelSize: 128), 256)
        XCTAssertEqual(ThumbnailCache.sizeBucket(forMaxPixelSize: 256), 256)
        XCTAssertEqual(ThumbnailCache.sizeBucket(forMaxPixelSize: 320), 512)

        let d1 = Data(repeating: 1, count: 1000)
        let d2 = Data(repeating: 2, count: 1000)
        let d3 = Data(repeating: 3, count: 1000)

        cache.write(d1, itemID: "item-1", versionToken: "v1", sizeBucket: 256)
        Thread.sleep(forTimeInterval: 0.02)
        cache.write(d2, itemID: "item-2", versionToken: "v1", sizeBucket: 256)

        XCTAssertEqual(cache.read(itemID: "item-1", versionToken: "v1", sizeBucket: 256), d1)
        XCTAssertNil(cache.read(itemID: "item-1", versionToken: "v2", sizeBucket: 256))

        // Writing d3 exceeds 2500 bytes -> evicts oldest entry (item-2 since item-1 was just touched).
        Thread.sleep(forTimeInterval: 0.02)
        cache.write(d3, itemID: "item-3", versionToken: "v1", sizeBucket: 256)

        XCTAssertLessThanOrEqual(cache.currentTotalBytes(), 2500)
        XCTAssertNotNil(cache.read(itemID: "item-3", versionToken: "v1", sizeBucket: 256))
    }
}
