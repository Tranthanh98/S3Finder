import Foundation

/// Per-domain SQLite store holding the immutable UUID <-> S3 key mapping and the sync anchor.
public final class MetadataStore: @unchecked Sendable {
    public static let schemaVersion = 2

    private let db: SQLiteDatabase
    private let lock = NSLock()

    /// - Parameter path: file path, or `nil` for an in-memory database (tests).
    public init(path: String?) throws {
        db = try SQLiteDatabase(path: path ?? ":memory:")
        try migrate()
    }

    public convenience init(url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try self.init(path: url.path)
    }

    private func migrate() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS items (
                item_id            TEXT PRIMARY KEY,
                parent_id          TEXT NOT NULL,
                s3_key             TEXT NOT NULL,
                name               TEXT NOT NULL,
                is_folder          INTEGER NOT NULL,
                is_implicit_folder INTEGER NOT NULL DEFAULT 0,
                size               INTEGER NOT NULL DEFAULT 0,
                etag               TEXT,
                storage_class      TEXT,
                content_version    INTEGER NOT NULL DEFAULT 1,
                metadata_version   INTEGER NOT NULL DEFAULT 1,
                mtime              REAL,
                is_deleted         INTEGER NOT NULL DEFAULT 0,
                updated_anchor     INTEGER NOT NULL DEFAULT 0
            )
            """)
        // Idempotent v1 -> v2 migration for existing domain databases missing `storage_class`.
        let existingColumns = Set(try db.query("PRAGMA table_info(items)") { $0.text(1) })
        if !existingColumns.contains("storage_class") {
            try db.execute("ALTER TABLE items ADD COLUMN storage_class TEXT")
        }
        try db.execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_items_active_key ON items(s3_key) WHERE is_deleted = 0")
        try db.execute("CREATE INDEX IF NOT EXISTS idx_items_parent ON items(parent_id, is_deleted)")
        try db.execute("CREATE INDEX IF NOT EXISTS idx_items_anchor ON items(updated_anchor)")
        try db.execute("""
            CREATE TABLE IF NOT EXISTS folder_sync_state (
                folder_id      TEXT PRIMARY KEY,
                last_synced_at REAL NOT NULL
            )
            """)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS sync_meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            )
            """)
        try db.execute(
            "INSERT OR IGNORE INTO sync_meta(key, value) VALUES ('current_anchor', '1')"
        )
        try db.execute(
            "INSERT OR REPLACE INTO sync_meta(key, value) VALUES ('schema_version', ?)",
            [.text(String(Self.schemaVersion))]
        )
        try db.execute("""
            INSERT OR IGNORE INTO items(item_id, parent_id, s3_key, name, is_folder, is_implicit_folder)
            VALUES (?, ?, '', '', 1, 0)
            """,
            [.text(S3FinderConstants.rootContainerIdentifier), .text(S3FinderConstants.rootContainerIdentifier)]
        )
    }

    // MARK: - Transactions

    public func transaction<T>(_ body: (MetadataTransaction) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try db.execute("BEGIN IMMEDIATE")
        let tx = MetadataTransaction(db: db)
        do {
            let result = try body(tx)
            try db.execute("COMMIT")
            return result
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    // MARK: - Reads

    public func currentAnchor() throws -> Int64 {
        try transaction { try $0.currentAnchor() }
    }

    public func item(id: String) throws -> ItemRecord? {
        try transaction { try $0.item(id: id) }
    }

    public func activeItem(forKey key: String) throws -> ItemRecord? {
        try transaction { try $0.activeItem(forKey: key) }
    }

    public func children(of parentID: String) throws -> [ItemRecord] {
        try transaction { try $0.activeChildren(of: parentID) }
    }

    public func changes(since anchor: Int64) throws -> ItemChanges {
        try transaction { try $0.changes(since: anchor) }
    }

    public func lastSyncedAt(folderID: String) throws -> Date? {
        try transaction { try $0.lastSyncedAt(folderID: folderID) }
    }

    /// Active folders that were listed at least once, shallowest first (used for background refresh).
    public func syncedFolders() throws -> [ItemRecord] {
        try transaction { try $0.syncedFolders() }
    }

    public func markSynced(folderID: String, at date: Date = Date()) throws {
        try transaction { try $0.markSynced(folderID: folderID, at: date) }
    }

    // MARK: - Local mutations (used by the extension after a successful S3 call)

    @discardableResult
    public func createItem(
        parentID: String,
        name: String,
        isFolder: Bool,
        size: Int64 = 0,
        etag: String? = nil,
        storageClass: String? = nil,
        mtime: Date? = nil
    ) throws -> ItemRecord {
        try transaction { try $0.createItem(parentID: parentID, name: name, isFolder: isFolder, size: size, etag: etag, storageClass: storageClass, mtime: mtime) }
    }

    /// Rename and/or reparent while keeping `itemID` immutable. Descendant keys are rewritten.
    @discardableResult
    public func moveItem(id: String, newParentID: String, newName: String, overwriteExisting: Bool = false) throws -> ItemRecord {
        try transaction { try $0.moveItem(id: id, newParentID: newParentID, newName: newName, overwriteExisting: overwriteExisting) }
    }

    @discardableResult
    public func updateContent(id: String, size: Int64, etag: String?, storageClass: String? = nil, mtime: Date?) throws -> ItemRecord {
        try transaction { try $0.updateContent(id: id, size: size, etag: etag, storageClass: storageClass, mtime: mtime) }
    }

    @discardableResult
    public func updateMetadata(id: String, mtime: Date?, storageClass: String? = nil, updateStorageClass: Bool = false) throws -> ItemRecord {
        try transaction { try $0.updateMetadata(id: id, mtime: mtime, storageClass: storageClass, updateStorageClass: updateStorageClass) }
    }

    public func deleteItem(id: String) throws {
        try transaction { try $0.markDeleted(id: id) }
    }
}

/// Operations available inside `MetadataStore.transaction`. The sync anchor is bumped lazily (once per transaction).
public final class MetadataTransaction {
    private let db: SQLiteDatabase
    private var pendingAnchor: Int64?

    fileprivate init(db: SQLiteDatabase) {
        self.db = db
    }

    private static let columns = """
        item_id, parent_id, s3_key, name, is_folder, is_implicit_folder, size, etag, storage_class,
        content_version, metadata_version, mtime, is_deleted, updated_anchor
        """

    private static func record(from row: SQLiteRow) -> ItemRecord {
        ItemRecord(
            itemID: row.text(0),
            parentID: row.text(1),
            s3Key: row.text(2),
            name: row.text(3),
            isFolder: row.bool(4),
            isImplicitFolder: row.bool(5),
            size: row.int(6),
            etag: row.optionalText(7),
            storageClass: row.optionalText(8),
            contentVersion: row.int(9),
            metadataVersion: row.int(10),
            mtime: row.optionalDouble(11).map { Date(timeIntervalSince1970: $0) },
            isDeleted: row.bool(12),
            updatedAnchor: row.int(13)
        )
    }

    // MARK: Anchor

    public func currentAnchor() throws -> Int64 {
        if let pendingAnchor { return pendingAnchor }
        let values = try db.query("SELECT value FROM sync_meta WHERE key = 'current_anchor'") { $0.text(0) }
        return Int64(values.first ?? "1") ?? 1
    }

    /// Returns the anchor stamped on rows modified in this transaction (bumps once, lazily).
    private func stampAnchor() throws -> Int64 {
        if let pendingAnchor { return pendingAnchor }
        let next = try currentAnchor() + 1
        try db.execute("UPDATE sync_meta SET value = ? WHERE key = 'current_anchor'", [.text(String(next))])
        pendingAnchor = next
        return next
    }

    // MARK: Reads

    public func item(id: String) throws -> ItemRecord? {
        try db.query("SELECT \(Self.columns) FROM items WHERE item_id = ?", [.text(id)], map: Self.record).first
    }

    public func activeItem(forKey key: String) throws -> ItemRecord? {
        try db.query(
            "SELECT \(Self.columns) FROM items WHERE s3_key = ? AND is_deleted = 0",
            [.text(key)],
            map: Self.record
        ).first
    }

    public func activeChildren(of parentID: String) throws -> [ItemRecord] {
        try db.query(
            "SELECT \(Self.columns) FROM items WHERE parent_id = ? AND is_deleted = 0 AND item_id != ? ORDER BY name",
            [.text(parentID), .text(S3FinderConstants.rootContainerIdentifier)],
            map: Self.record
        )
    }

    public func changes(since anchor: Int64) throws -> ItemChanges {
        let rows = try db.query(
            "SELECT \(Self.columns) FROM items WHERE updated_anchor > ? AND item_id != ? ORDER BY updated_anchor",
            [.int(anchor), .text(S3FinderConstants.rootContainerIdentifier)],
            map: Self.record
        )
        return ItemChanges(
            updated: rows.filter { !$0.isDeleted },
            deletedIDs: rows.filter(\.isDeleted).map(\.itemID),
            newAnchor: try currentAnchor()
        )
    }

    public func lastSyncedAt(folderID: String) throws -> Date? {
        try db.query("SELECT last_synced_at FROM folder_sync_state WHERE folder_id = ?", [.text(folderID)]) {
            Date(timeIntervalSince1970: $0.double(0))
        }.first
    }

    public func syncedFolders() throws -> [ItemRecord] {
        let cols = Self.columns.split(separator: ",").map { "i." + $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: ", ")
        return try db.query(
            "SELECT \(cols) FROM items i JOIN folder_sync_state f ON f.folder_id = i.item_id WHERE i.is_deleted = 0 ORDER BY length(i.s3_key)",
            map: Self.record
        )
    }

    public func markSynced(folderID: String, at date: Date) throws {
        try db.execute(
            "INSERT OR REPLACE INTO folder_sync_state(folder_id, last_synced_at) VALUES (?, ?)",
            [.text(folderID), .double(date.timeIntervalSince1970)]
        )
    }

    // MARK: Writes

    @discardableResult
    public func insert(_ record: ItemRecord) throws -> ItemRecord {
        var rec = record
        rec.updatedAnchor = try stampAnchor()
        try db.execute("""
            INSERT INTO items(\(Self.columns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            Self.params(rec)
        )
        return rec
    }

    @discardableResult
    public func update(_ record: ItemRecord) throws -> ItemRecord {
        var rec = record
        rec.updatedAnchor = try stampAnchor()
        try db.execute("""
            UPDATE items SET parent_id = ?2, s3_key = ?3, name = ?4, is_folder = ?5, is_implicit_folder = ?6,
                size = ?7, etag = ?8, storage_class = ?9, content_version = ?10, metadata_version = ?11, mtime = ?12,
                is_deleted = ?13, updated_anchor = ?14
            WHERE item_id = ?1
            """,
            Self.params(rec)
        )
        return rec
    }

    private static func params(_ r: ItemRecord) -> [SQLiteValue] {
        [
            .text(r.itemID), .text(r.parentID), .text(r.s3Key), .text(r.name),
            SQLiteValue(r.isFolder), SQLiteValue(r.isImplicitFolder),
            .int(r.size), SQLiteValue(r.etag), SQLiteValue(r.storageClass),
            .int(r.contentVersion), .int(r.metadataVersion),
            SQLiteValue(r.mtime?.timeIntervalSince1970), SQLiteValue(r.isDeleted), .int(r.updatedAnchor)
        ]
    }

    public func createItem(
        parentID: String,
        name: String,
        isFolder: Bool,
        size: Int64,
        etag: String?,
        storageClass: String? = nil,
        mtime: Date?
    ) throws -> ItemRecord {
        guard let parent = try item(id: parentID), !parent.isDeleted, parent.isFolder else {
            throw S3Error.notFound("parent \(parentID)")
        }
        let key = PathMapper.childKey(parentKey: parent.s3Key, name: name, isFolder: isFolder)
        if try activeItem(forKey: key) != nil {
            throw S3Error.conflict("item already exists at \(key)")
        }
        return try insert(ItemRecord(
            parentID: parentID,
            s3Key: key,
            name: name,
            isFolder: isFolder,
            size: isFolder ? 0 : size,
            etag: etag,
            storageClass: storageClass,
            mtime: mtime
        ))
    }

    public func updateContent(id: String, size: Int64, etag: String?, storageClass: String? = nil, mtime: Date?) throws -> ItemRecord {
        guard var rec = try item(id: id), !rec.isDeleted else { throw S3Error.notFound(id) }
        rec.size = size
        rec.etag = etag
        rec.storageClass = S3StorageClass.normalize(storageClass)
        rec.mtime = mtime
        rec.contentVersion += 1
        return try update(rec)
    }

    public func updateMetadata(id: String, mtime: Date?, storageClass: String? = nil, updateStorageClass: Bool = false) throws -> ItemRecord {
        guard var rec = try item(id: id), !rec.isDeleted else { throw S3Error.notFound(id) }
        rec.mtime = mtime
        if updateStorageClass {
            rec.storageClass = S3StorageClass.normalize(storageClass)
        }
        rec.metadataVersion += 1
        return try update(rec)
    }

    public func moveItem(id: String, newParentID: String, newName: String, overwriteExisting: Bool = false) throws -> ItemRecord {
        guard var rec = try item(id: id), !rec.isDeleted, !rec.isRoot else { throw S3Error.notFound(id) }
        guard let newParent = try item(id: newParentID), !newParent.isDeleted, newParent.isFolder else {
            throw S3Error.notFound("parent \(newParentID)")
        }
        let oldKey = rec.s3Key
        let newKey = PathMapper.childKey(parentKey: newParent.s3Key, name: newName, isFolder: rec.isFolder)
        if newKey == oldKey { return rec }
        if rec.isFolder, newKey.hasPrefix(oldKey) {
            throw S3Error.conflict("cannot move a folder into itself")
        }
        if let existing = try activeItem(forKey: newKey), existing.itemID != id {
            if overwriteExisting && !existing.isFolder && !rec.isFolder {
                try markDeleted(id: existing.itemID)
            } else {
                throw S3Error.conflict("item already exists at \(newKey)")
            }
        }

        if rec.isFolder {
            // Rewrite every descendant key in place; their item_ids stay untouched.
            try db.execute("""
                UPDATE items SET s3_key = ? || substr(s3_key, ?)
                WHERE is_deleted = 0 AND item_id != ? AND substr(s3_key, 1, ?) = ?
                """,
                [.text(newKey), .int(Int64(oldKey.unicodeScalars.count + 1)), .text(id), .int(Int64(oldKey.unicodeScalars.count)), .text(oldKey)]
            )
        }
        rec.parentID = newParentID
        rec.s3Key = newKey
        rec.name = newName
        rec.metadataVersion += 1
        return try update(rec)
    }

    /// Tombstones the item and all of its descendants.
    public func markDeleted(id: String) throws {
        guard let rec = try item(id: id), !rec.isDeleted, !rec.isRoot else { return }
        let anchor = try stampAnchor()
        if rec.isFolder {
            let prefixLen = Int64(rec.s3Key.unicodeScalars.count)
            try db.execute("""
                DELETE FROM folder_sync_state WHERE folder_id IN (
                    SELECT item_id FROM items
                    WHERE is_deleted = 0 AND item_id != ? AND substr(s3_key, 1, ?) = ?
                )
                """,
                [.text(id), .int(prefixLen), .text(rec.s3Key)]
            )
            try db.execute("""
                UPDATE items SET is_deleted = 1, updated_anchor = ?
                WHERE is_deleted = 0 AND item_id != ? AND substr(s3_key, 1, ?) = ?
                """,
                [.int(anchor), .text(id), .int(prefixLen), .text(rec.s3Key)]
            )
        }
        try db.execute("DELETE FROM folder_sync_state WHERE folder_id = ?", [.text(id)])
        try db.execute(
            "UPDATE items SET is_deleted = 1, updated_anchor = ? WHERE item_id = ?",
            [.int(anchor), .text(id)]
        )
    }
}
