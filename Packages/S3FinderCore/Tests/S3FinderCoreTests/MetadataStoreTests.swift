import Foundation
import XCTest
@testable import S3FinderCore

final class MetadataStoreTests: XCTestCase {
    private let root = S3FinderConstants.rootContainerIdentifier

    func testRootExistsAndAnchorStartsAtOne() throws {
        let store = try MetadataStore(path: nil)
        XCTAssertNotNil(try store.item(id: root))
        XCTAssertEqual(try store.currentAnchor(), 1)
    }

    func testCreateBumpsAnchorAndDetectsConflict() throws {
        let store = try MetadataStore(path: nil)
        let file = try store.createItem(parentID: root, name: "a.txt", isFolder: false, size: 5, etag: "e1")
        XCTAssertEqual(file.s3Key, "a.txt")
        XCTAssertEqual(try store.currentAnchor(), 2)
        XCTAssertThrowsError(try store.createItem(parentID: root, name: "a.txt", isFolder: false))
    }

    func testRenameFolderKeepsAllUUIDsAndRewritesDescendants() throws {
        let store = try MetadataStore(path: nil)
        let docs = try store.createItem(parentID: root, name: "docs", isFolder: true)
        let sub = try store.createItem(parentID: docs.itemID, name: "Tiếng Việt", isFolder: true)
        let file = try store.createItem(parentID: sub.itemID, name: "báo cáo.txt", isFolder: false, size: 1)

        let moved = try store.moveItem(id: docs.itemID, newParentID: root, newName: "tài liệu")
        XCTAssertEqual(moved.itemID, docs.itemID)
        XCTAssertEqual(moved.s3Key, "tài liệu/")
        XCTAssertEqual(moved.metadataVersion, 2)

        XCTAssertEqual(try store.item(id: sub.itemID)?.s3Key, "tài liệu/Tiếng Việt/")
        XCTAssertEqual(try store.item(id: file.itemID)?.s3Key, "tài liệu/Tiếng Việt/báo cáo.txt")
        XCTAssertNil(try store.activeItem(forKey: "docs/"))
    }

    func testMoveFileBetweenFoldersKeepsUUID() throws {
        let store = try MetadataStore(path: nil)
        let a = try store.createItem(parentID: root, name: "a", isFolder: true)
        let b = try store.createItem(parentID: root, name: "b", isFolder: true)
        let f = try store.createItem(parentID: a.itemID, name: "f.txt", isFolder: false)
        let moved = try store.moveItem(id: f.itemID, newParentID: b.itemID, newName: "g.txt")
        XCTAssertEqual(moved.itemID, f.itemID)
        XCTAssertEqual(moved.s3Key, "b/g.txt")
        XCTAssertEqual(moved.parentID, b.itemID)
        XCTAssertEqual(try store.children(of: a.itemID).count, 0)
        XCTAssertEqual(try store.children(of: b.itemID).map(\.itemID), [f.itemID])
    }

    func testCannotMoveFolderIntoItself() throws {
        let store = try MetadataStore(path: nil)
        let a = try store.createItem(parentID: root, name: "a", isFolder: true)
        let child = try store.createItem(parentID: a.itemID, name: "c", isFolder: true)
        XCTAssertThrowsError(try store.moveItem(id: a.itemID, newParentID: child.itemID, newName: "a"))
    }

    func testDeleteTombstonesDescendantsAndReportsChanges() throws {
        let store = try MetadataStore(path: nil)
        let dir = try store.createItem(parentID: root, name: "dir", isFolder: true)
        let file = try store.createItem(parentID: dir.itemID, name: "f.txt", isFolder: false)
        let other = try store.createItem(parentID: root, name: "dir2", isFolder: true) // shares prefix text "dir"
        let anchor = try store.currentAnchor()

        try store.deleteItem(id: dir.itemID)
        let changes = try store.changes(since: anchor)
        XCTAssertEqual(Set(changes.deletedIDs), [dir.itemID, file.itemID])
        XCTAssertTrue(changes.updated.isEmpty)
        XCTAssertEqual(changes.newAnchor, anchor + 1)
        XCTAssertNotNil(try store.activeItem(forKey: other.s3Key))

        // The key becomes reusable after the tombstone.
        XCTAssertNoThrow(try store.createItem(parentID: root, name: "dir", isFolder: true))
    }

    func testUpdateContentBumpsContentVersion() throws {
        let store = try MetadataStore(path: nil)
        let f = try store.createItem(parentID: root, name: "f", isFolder: false, size: 1, etag: "a")
        let updated = try store.updateContent(id: f.itemID, size: 9, etag: "b", mtime: Date())
        XCTAssertEqual(updated.contentVersion, 2)
        XCTAssertEqual(updated.metadataVersion, 1)
        XCTAssertEqual(try store.item(id: f.itemID)?.size, 9)
    }

    func testDeleteClearsFolderSyncStateForFolderAndDescendants() throws {
        let store = try MetadataStore(path: nil)
        let dir = try store.createItem(parentID: root, name: "dir", isFolder: true)
        let sub = try store.createItem(parentID: dir.itemID, name: "sub", isFolder: true)
        try store.markSynced(folderID: dir.itemID)
        try store.markSynced(folderID: sub.itemID)
        XCTAssertNotNil(try store.lastSyncedAt(folderID: dir.itemID))
        XCTAssertNotNil(try store.lastSyncedAt(folderID: sub.itemID))

        try store.deleteItem(id: dir.itemID)
        XCTAssertNil(try store.lastSyncedAt(folderID: dir.itemID))
        XCTAssertNil(try store.lastSyncedAt(folderID: sub.itemID))
    }

    func testPersistsToDisk() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3finder-\(UUID().uuidString)/db.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let id: String
        do {
            let store = try MetadataStore(url: url)
            id = try store.createItem(parentID: root, name: "keep.txt", isFolder: false).itemID
        }
        let reopened = try MetadataStore(url: url)
        XCTAssertEqual(try reopened.item(id: id)?.s3Key, "keep.txt")
    }
}
