import Foundation

/// Diffs a remote `ListObjectsV2` snapshot of one folder against SQLite, preserving item UUIDs.
/// This is what turns S3 (no change feed) into something `enumerateChanges(from:)` can consume.
public struct FolderReconciler: Sendable {
    public let store: MetadataStore
    public let client: S3ClientProtocol
    /// Minimum seconds between remote listings when `force` is `false`.
    public let minInterval: TimeInterval

    public init(store: MetadataStore, client: S3ClientProtocol, minInterval: TimeInterval = 5) {
        self.store = store
        self.client = client
        self.minInterval = minInterval
    }

    private struct ListedFile {
        let key: String
        let size: Int64
        let etag: String?
        let mtime: Date?
        let storageClass: String?
    }

    /// Lists the folder remotely (all pages), updates SQLite, and returns the resulting active children.
    @discardableResult
    public func reconcile(
        folderID: String,
        force: Bool = true,
        minIntervalOverride: TimeInterval? = nil,
        now: Date = Date()
    ) async throws -> [ItemRecord] {
        guard let folder = try store.item(id: folderID), !folder.isDeleted, folder.isFolder else {
            throw S3Error.notFound("folder \(folderID)")
        }
        let effectiveMinInterval = minIntervalOverride ?? minInterval
        if !force,
           let last = try store.lastSyncedAt(folderID: folderID),
           now.timeIntervalSince(last) < effectiveMinInterval {
            return try store.children(of: folderID)
        }

        // Record the store anchor before hitting the network so we don't clobber concurrent local
        // mutations (create/delete/move) with a stale pre-mutation listing snapshot.
        let snapshotAnchor = try store.currentAnchor()

        let profile = client.profile

        // Multi-bucket account mode: root folder lists all buckets (`GET /`) as top-level folders.
        if profile.isMultiBucket && folder.isRoot {
            let buckets = try await client.listBuckets()
            return try store.transaction { tx in
                guard let currentFolder = try tx.item(id: folderID), !currentFolder.isDeleted, currentFolder.isFolder else {
                    throw S3Error.notFound("folder \(folderID)")
                }
                if try tx.currentAnchor() != snapshotAnchor {
                    return try tx.activeChildren(of: folderID)
                }

                var seen = Set<String>()
                for bucket in buckets {
                    let key = bucket.name.hasSuffix("/") ? bucket.name : bucket.name + "/"
                    seen.insert(key)
                    if var rec = try tx.activeItem(forKey: key) {
                        var dirty = false
                        if rec.mtime != bucket.creationDate { rec.mtime = bucket.creationDate; dirty = true }
                        if rec.parentID != folderID { rec.parentID = folderID; rec.metadataVersion += 1; dirty = true }
                        if dirty { try tx.update(rec) }
                    } else {
                        try tx.insert(ItemRecord(
                            parentID: folderID,
                            s3Key: key,
                            name: bucket.name,
                            isFolder: true,
                            isImplicitFolder: false,
                            mtime: bucket.creationDate
                        ))
                    }
                }
                for child in try tx.activeChildren(of: folderID) where !seen.contains(child.s3Key) {
                    try tx.markDeleted(id: child.itemID)
                }
                try tx.markSynced(folderID: folderID, at: now)
                return try tx.activeChildren(of: folderID)
            }
        }

        let activeClient: any S3ClientProtocol
        let fullPrefix: String
        let bucketPrefixToReattach: String?
        if profile.isMultiBucket {
            guard let split = S3Profile.splitMultiBucketKey(folder.s3Key) else {
                throw S3Error.invalidConfiguration("Invalid multi-bucket folder key: \(folder.s3Key)")
            }
            activeClient = client.client(forBucket: split.bucket)
            fullPrefix = split.objectKey
            bucketPrefixToReattach = split.bucket + "/"
        } else {
            activeClient = client
            fullPrefix = profile.fullS3Key(forRelativeKey: folder.s3Key)
            bucketPrefixToReattach = nil
        }

        var files: [ListedFile] = []
        var folderKeys: [String] = []
        var token: String?
        repeat {
            let page = try await activeClient.listObjectsV2(
                prefix: fullPrefix,
                delimiter: "/",
                continuationToken: token,
                maxKeys: S3FinderConstants.defaultMaxKeys
            )
            for object in page.objects {
                let rel: String
                if let bucketPrefix = bucketPrefixToReattach {
                    rel = bucketPrefix + object.key
                } else {
                    guard let stripped = profile.relativeKey(fromFullS3Key: object.key) else { continue }
                    rel = stripped
                }
                // Folder's own marker object (or stray nested markers) are not children.
                if rel == folder.s3Key || rel.hasSuffix("/") { continue }
                if ExclusionFilter.isExcluded(name: PathMapper.name(ofKey: rel)) { continue }
                files.append(ListedFile(key: rel, size: object.size, etag: object.etag, mtime: object.lastModified, storageClass: object.storageClass))
            }
            for prefix in page.commonPrefixes {
                let rel: String
                if let bucketPrefix = bucketPrefixToReattach {
                    rel = bucketPrefix + prefix
                } else {
                    guard let stripped = profile.relativeKey(fromFullS3Key: prefix) else { continue }
                    rel = stripped
                }
                if rel == folder.s3Key { continue }
                if ExclusionFilter.isExcluded(name: PathMapper.name(ofKey: rel)) { continue }
                folderKeys.append(rel)
            }
            token = page.isTruncated ? page.nextContinuationToken : nil
        } while token != nil

        return try store.transaction { tx in
            guard let currentFolder = try tx.item(id: folderID), !currentFolder.isDeleted, currentFolder.isFolder else {
                throw S3Error.notFound("folder \(folderID)")
            }
            // A local mutation or another reconcile committed while `listObjectsV2` was in flight;
            // discard this stale snapshot rather than tombstoning newly created items or resurrecting deleted ones.
            if try tx.currentAnchor() != snapshotAnchor {
                return try tx.activeChildren(of: folderID)
            }

            var seen = Set<String>()

            for file in files {
                seen.insert(file.key)
                if var rec = try tx.activeItem(forKey: file.key) {
                    var dirty = false
                    if rec.etag != file.etag || rec.size != file.size {
                        rec.size = file.size
                        rec.etag = file.etag
                        rec.contentVersion += 1
                        dirty = true
                    }
                    if rec.storageClass != file.storageClass {
                        rec.storageClass = file.storageClass
                        dirty = true
                    }
                    if rec.mtime != file.mtime { rec.mtime = file.mtime; dirty = true }
                    if rec.parentID != folderID { rec.parentID = folderID; rec.metadataVersion += 1; dirty = true }
                    if dirty { try tx.update(rec) }
                } else {
                    try tx.insert(ItemRecord(
                        parentID: folderID,
                        s3Key: file.key,
                        isFolder: false,
                        size: file.size,
                        etag: file.etag,
                        storageClass: file.storageClass,
                        mtime: file.mtime
                    ))
                }
            }

            for key in folderKeys {
                seen.insert(key)
                if var rec = try tx.activeItem(forKey: key) {
                    if rec.parentID != folderID {
                        rec.parentID = folderID
                        rec.metadataVersion += 1
                        try tx.update(rec)
                    }
                } else {
                    try tx.insert(ItemRecord(parentID: folderID, s3Key: key, isFolder: true, isImplicitFolder: true))
                }
            }

            for child in try tx.activeChildren(of: folderID) where !seen.contains(child.s3Key) {
                try tx.markDeleted(id: child.itemID)
            }

            try tx.markSynced(folderID: folderID, at: now)
            return try tx.activeChildren(of: folderID)
        }
    }
}
