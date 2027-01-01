import Foundation
import XCTest
@testable import S3FinderCore

/// In-memory fake bucket used to drive `FolderReconciler`.
final class MockS3Client: S3ClientProtocol, @unchecked Sendable {
    let profile: S3Profile
    private let lock = NSLock()
    private var objects: [String: S3ObjectEntry] = [:]
    var pageSize = 1000
    var onList: (@Sendable () -> Void)?
    private(set) var listCalls = 0

    init(profile: S3Profile) { self.profile = profile }

    func put(_ key: String, size: Int64 = 1, etag: String = "e1") {
        lock.withLock { objects[key] = S3ObjectEntry(key: key, size: size, etag: etag, lastModified: Date(timeIntervalSince1970: 1_700_000_000)) }
    }

    func remove(_ key: String) { lock.withLock { _ = objects.removeValue(forKey: key) } }

    func headBucket() async throws {}

    func listObjectsV2(prefix: String, delimiter: String?, continuationToken: String?, maxKeys: Int) async throws -> S3ListResult {
        let snapshot: [S3ObjectEntry] = lock.withLock {
            listCalls += 1
            return objects.values.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key }
        }
        onList?()
        var files: [S3ObjectEntry] = []
        var prefixes: [String] = []
        for entry in snapshot {
            let rest = String(entry.key.dropFirst(prefix.count))
            if delimiter != nil, let slash = rest.firstIndex(of: "/") {
                let cp = prefix + rest[...slash]
                if !prefixes.contains(cp) { prefixes.append(cp) }
            } else {
                files.append(entry)
            }
        }
        // Simple pagination over files only (enough to exercise the continuation loop).
        let start = continuationToken.flatMap(Int.init) ?? 0
        let end = min(start + pageSize, files.count)
        let truncated = end < files.count
        return S3ListResult(
            objects: Array(files[start..<end]),
            commonPrefixes: start == 0 ? prefixes : [],
            isTruncated: truncated,
            nextContinuationToken: truncated ? String(end) : nil
        )
    }

    func headObject(key: String) async throws -> S3ObjectMetadata { throw S3Error.notFound(key) }
    func downloadObject(key: String, to destinationURL: URL, progress: Progress?) async throws -> S3ObjectMetadata { throw S3Error.notFound(key) }
    func uploadObject(key: String, from fileURL: URL, contentType: String?, progress: Progress?) async throws -> S3ObjectMetadata { throw S3Error.notFound(key) }
    func createFolderMarker(key: String) async throws {}
    func copyObject(from sourceKey: String, to destinationKey: String, sizeHint: Int64?) async throws -> S3ObjectMetadata { throw S3Error.notFound(sourceKey) }
    func deleteObject(key: String) async throws {}
    func deleteObjects(keys: [String]) async throws -> [S3DeleteFailure] { [] }
}

final class FolderReconcilerTests: XCTestCase {
    private let root = S3FinderConstants.rootContainerIdentifier

    private func makeProfile(rootPrefix: String = "") -> S3Profile {
        S3Profile(
            displayName: "test",
            provider: .minioCustom,
            endpointURL: URL(string: "http://localhost:9000")!,
            bucket: "b",
            rootPrefix: rootPrefix
        )
    }

    func testFirstListingCreatesItemsAndSkipsJunk() async throws {
        let client = MockS3Client(profile: makeProfile())
        client.put("a.txt")
        client.put(".DS_Store")
        client.put("._a.txt")
        client.put("docs/x.txt")
        let store = try MetadataStore(path: nil)
        let rec = FolderReconciler(store: store, client: client)

        let children = try await rec.reconcile(folderID: root)
        XCTAssertEqual(children.map(\.name), ["a.txt", "docs"])
        XCTAssertTrue(children.first { $0.name == "docs" }!.isFolder)
    }

    func testUUIDsSurviveRelistAndVersionsBumpOnChange() async throws {
        let client = MockS3Client(profile: makeProfile())
        client.put("a.txt", size: 1, etag: "e1")
        let store = try MetadataStore(path: nil)
        let rec = FolderReconciler(store: store, client: client)

        let first = try await rec.reconcile(folderID: root)
        let anchor = try store.currentAnchor()

        // Unchanged relist → no anchor movement.
        _ = try await rec.reconcile(folderID: root)
        XCTAssertEqual(try store.currentAnchor(), anchor)

        client.put("a.txt", size: 2, etag: "e2")
        let second = try await rec.reconcile(folderID: root)
        XCTAssertEqual(second[0].itemID, first[0].itemID)
        XCTAssertEqual(second[0].contentVersion, 2)
        XCTAssertEqual(second[0].size, 2)
        XCTAssertGreaterThan(try store.currentAnchor(), anchor)
    }

    func testRemoteDeletionTombstonesItemAndDescendants() async throws {
        let client = MockS3Client(profile: makeProfile())
        client.put("docs/x.txt")
        let store = try MetadataStore(path: nil)
        let rec = FolderReconciler(store: store, client: client)

        let top = try await rec.reconcile(folderID: root)
        let docs = try XCTUnwrap(top.first)
        _ = try await rec.reconcile(folderID: docs.itemID)
        let x = try XCTUnwrap(try store.children(of: docs.itemID).first)
        let anchor = try store.currentAnchor()

        client.remove("docs/x.txt")
        let after = try await rec.reconcile(folderID: root)
        XCTAssertTrue(after.isEmpty)
        let changes = try store.changes(since: anchor)
        XCTAssertEqual(Set(changes.deletedIDs), [docs.itemID, x.itemID])
    }

    func testPaginationAndRootPrefix() async throws {
        let client = MockS3Client(profile: makeProfile(rootPrefix: "photos"))
        client.pageSize = 2
        for i in 0..<5 { client.put("photos/img\(i).jpg") }
        client.put("other/skip.txt")
        let store = try MetadataStore(path: nil)
        let rec = FolderReconciler(store: store, client: client)

        let children = try await rec.reconcile(folderID: root)
        XCTAssertEqual(children.count, 5)
        XCTAssertEqual(children.first?.s3Key, "img0.jpg") // relative to rootPrefix
        XCTAssertGreaterThanOrEqual(client.listCalls, 3)
    }

    func testThrottleSkipsRemoteCallWhenNotForced() async throws {
        let client = MockS3Client(profile: makeProfile())
        client.put("a.txt")
        let store = try MetadataStore(path: nil)
        let rec = FolderReconciler(store: store, client: client, minInterval: 60)

        _ = try await rec.reconcile(folderID: root, force: false)
        _ = try await rec.reconcile(folderID: root, force: false)
        XCTAssertEqual(client.listCalls, 1)
        _ = try await rec.reconcile(folderID: root, force: true)
        XCTAssertEqual(client.listCalls, 2)
    }

    func testLocallyCreatedFolderKeepsUUIDWhenMarkerAppearsInListing() async throws {
        let client = MockS3Client(profile: makeProfile())
        let store = try MetadataStore(path: nil)
        let created = try store.createItem(parentID: root, name: "new", isFolder: true)
        client.put("new/") // marker object written by createFolderMarker
        let rec = FolderReconciler(store: store, client: client)

        let children = try await rec.reconcile(folderID: root)
        XCTAssertEqual(children.map(\.itemID), [created.itemID])
    }

    func testStaleListingDoesNotClobberConcurrentLocalCreate() async throws {
        let client = MockS3Client(profile: makeProfile())
        client.put("existing.txt")
        let store = try MetadataStore(path: nil)
        let rec = FolderReconciler(store: store, client: client)

        // Seed initial state.
        _ = try await rec.reconcile(folderID: root)

        // Simulate user creating "new.txt" while a background listObjectsV2 is in flight
        // (so the listing snapshot only contains "existing.txt").
        client.onList = {
            _ = try? store.createItem(parentID: S3FinderConstants.rootContainerIdentifier, name: "new.txt", isFolder: false)
        }

        let after = try await rec.reconcile(folderID: root, force: true)
        XCTAssertEqual(Set(after.map(\.name)), ["existing.txt", "new.txt"])
        XCTAssertNotNil(try store.activeItem(forKey: "new.txt"))
    }
}
