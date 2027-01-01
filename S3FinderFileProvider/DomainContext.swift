import FileProvider
import Foundation
import S3FinderCore

/// Everything the extension needs for one domain (= one bucket profile).
final class DomainContext: @unchecked Sendable {
    let domain: NSFileProviderDomain
    let profile: S3Profile
    let store: MetadataStore
    let client: S3Client
    let reconciler: FolderReconciler
    let activity: ActivityRecorder
    let thumbnails: ThumbnailGenerator

    static let rootID = S3FinderConstants.rootContainerIdentifier

    init(domain: NSFileProviderDomain) throws {
        self.domain = domain
        let paths = AppGroupPaths.resolveDefault()
        try paths.ensureDirectoriesExist()
        guard let profile = try ProfileStore(paths: paths).profile(forDomainID: domain.identifier.rawValue) else {
            throw NSFileProviderError(.providerNotFound)
        }
        guard let credentials = try KeychainCredentialsStore().load(for: profile.id) else {
            throw NSFileProviderError(.notAuthenticated)
        }
        self.profile = profile
        self.store = try MetadataStore(url: paths.databaseURL(forDomainID: domain.identifier.rawValue))
        self.client = S3Client(profile: profile, credentials: credentials)
        // Respect the bucket's configured poll interval for background revalidation on Finder reopen.
        let reopenMinInterval: TimeInterval = profile.pollIntervalSeconds > 0
            ? TimeInterval(max(15, profile.pollIntervalSeconds))
            : 300
        self.reconciler = FolderReconciler(store: store, client: client, minInterval: reopenMinInterval)
        let activityStore = try? ActivityStore(url: paths.activityDatabaseURL)
        self.activity = ActivityRecorder(store: activityStore, profile: profile)
        let thumbCache = ThumbnailCache(directoryURL: paths.thumbnailCacheDirectoryURL(forDomainID: domain.identifier.rawValue))
        self.thumbnails = ThumbnailGenerator(client: client, profile: profile, cache: thumbCache)
    }

    // MARK: - Identifier mapping

    static func recordID(for identifier: NSFileProviderItemIdentifier) -> String {
        identifier == .rootContainer ? rootID : identifier.rawValue
    }

    static func identifier(forRecordID id: String) -> NSFileProviderItemIdentifier {
        id == rootID ? .rootContainer : NSFileProviderItemIdentifier(rawValue: id)
    }

    func fullKey(_ relativeKey: String) -> String {
        profile.fullS3Key(forRelativeKey: relativeKey)
    }

    private struct ResolvedTarget {
        let client: S3Client
        let bucket: String
        let objectKey: String
    }

    /// Resolves a domain-relative key to the concrete `(S3Client, bucket, objectKey)`.
    /// In single-bucket mode this uses `self.client` + `rootPrefix`; in multi-bucket mode it splits `<bucket>/<key>`.
    private func resolveTarget(forRelativeKey relativeKey: String) throws -> ResolvedTarget {
        if profile.isMultiBucket {
            guard let split = S3Profile.splitMultiBucketKey(relativeKey) else {
                throw S3Error.accessDenied("Select a bucket folder first.")
            }
            return ResolvedTarget(
                client: client.forBucket(split.bucket),
                bucket: split.bucket,
                objectKey: split.objectKey
            )
        }
        return ResolvedTarget(
            client: client,
            bucket: profile.bucket,
            objectKey: profile.fullS3Key(forRelativeKey: relativeKey)
        )
    }

    private func isBucketRootFolder(_ record: ItemRecord) -> Bool {
        profile.isMultiBucket && record.isFolder && record.parentID == Self.rootID && !record.isRoot
    }

    func item(for record: ItemRecord) -> FileProviderItem {
        FileProviderItem(record: record, profile: profile, rootName: domain.displayName)
    }

    func signalWorkingSet() {
        NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in }
    }

    private func ensureWritable() throws {
        if profile.isReadOnly { throw S3Error.accessDenied("This bucket is mounted read-only.") }
    }

    // MARK: - Background refresh

    /// Re-lists every folder the user has opened so remote changes reach the working set.
    func refreshKnownFolders() async {
        let folders = (try? store.syncedFolders()) ?? []
        let ids = folders.isEmpty ? [Self.rootID] : folders.map(\.itemID)
        for id in ids.prefix(50) {
            // Earlier iterations (e.g. root) may have tombstoned a remotely deleted subfolder.
            if let current = try? store.item(id: id), current.isDeleted {
                continue
            }
            do {
                // Working-set refresh (Force Refresh / periodic poll / version restore) uses a short 2s dedupe
                // so explicit refreshes take effect immediately without double-listing right after FolderEnumerator.
                _ = try await reconciler.reconcile(folderID: id, force: false, minIntervalOverride: 2)
            } catch S3Error.notFound {
                continue
            } catch {
                let folderName = (try? store.item(id: id))?.name ?? domain.displayName
                let key = (try? store.item(id: id))?.s3Key ?? ""
                activity.recordFailure(
                    kind: .refresh,
                    itemName: folderName.isEmpty ? domain.displayName : folderName,
                    s3Key: fullKey(key),
                    error: error
                )
            }
        }
    }

    // MARK: - Download

    func download(id: String, progress: Progress) async throws -> (URL, ItemRecord) {
        guard let record = try store.item(id: id), !record.isDeleted, !record.isFolder else {
            throw S3Error.notFound(id)
        }
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        let destination = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
        let target = try resolveTarget(forRelativeKey: record.s3Key)

        // Guard archived (Glacier / Deep Archive) objects before attempting GetObject.
        if record.isArchived {
            let head = try await target.client.headObject(key: target.objectKey)
            if head.isArchivedAndUnrestored {
                let err = S3Error.archivedObject(
                    storageClass: head.storageClass ?? record.storageClass ?? "GLACIER",
                    restoreInProgress: head.restoreStatus == .inProgress
                )
                activity.recordFailure(kind: .download, itemName: record.name, s3Key: target.objectKey, error: err)
                throw err
            }
        }

        let meta = try await activity.track(
            kind: .download,
            itemName: record.name,
            s3Key: target.objectKey,
            totalBytes: record.size,
            progress: progress
        ) {
            try await target.client.downloadObject(key: target.objectKey, to: destination, progress: progress)
        }
        var updated = record
        let normalizedMetaClass = S3StorageClass.normalize(meta.storageClass)
        let normalizedRecordClass = S3StorageClass.normalize(record.storageClass)
        if meta.etag != record.etag || meta.size != record.size {
            updated = try store.updateContent(
                id: id,
                size: meta.size,
                etag: meta.etag,
                storageClass: normalizedMetaClass,
                mtime: meta.lastModified ?? record.mtime
            )
        } else if normalizedMetaClass != normalizedRecordClass {
            // Update storageClass without bumping contentVersion so fileproviderd keeps the cached file.
            updated = try store.updateMetadata(
                id: id,
                mtime: record.mtime,
                storageClass: normalizedMetaClass,
                updateStorageClass: true
            )
        }
        return (destination, updated)
    }

    // MARK: - Create

    func create(
        parentID: String,
        name: String,
        isFolder: Bool,
        contents: URL?,
        contentType: String?,
        mtime: Date?,
        mayOverwrite: Bool,
        progress: Progress
    ) async throws -> ItemRecord {
        try ensureWritable()
        guard let parent = try store.item(id: parentID), !parent.isDeleted, parent.isFolder else {
            throw S3Error.notFound("parent \(parentID)")
        }
        if profile.isMultiBucket && parent.isRoot {
            throw S3Error.accessDenied("Create or manage buckets in your provider console; drop files inside a bucket folder.")
        }
        let key = PathMapper.childKey(parentKey: parent.s3Key, name: name, isFolder: isFolder)
        let existing = try store.activeItem(forKey: key)
        let target = try resolveTarget(forRelativeKey: key)

        if isFolder {
            if let existing { return existing }
            try await target.client.createFolderMarker(key: target.objectKey)
            return try store.createItem(parentID: parentID, name: name, isFolder: true, mtime: mtime)
        }

        if existing != nil && !mayOverwrite { throw NSFileProviderError(.filenameCollision) }
        let fileSize = contents.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value
        } ?? 0
        let meta = try await activity.track(
            kind: .upload,
            itemName: name,
            s3Key: target.objectKey,
            totalBytes: fileSize,
            progress: progress
        ) {
            try await upload(client: target.client, contents: contents, key: target.objectKey, contentType: contentType, progress: progress)
        }
        let effectiveMtime = mtime ?? meta.lastModified
        if let existing {
            return try store.updateContent(
                id: existing.itemID,
                size: meta.size,
                etag: meta.etag,
                storageClass: meta.storageClass,
                mtime: effectiveMtime
            )
        }
        return try store.createItem(
            parentID: parentID, name: name, isFolder: false,
            size: meta.size, etag: meta.etag, storageClass: meta.storageClass, mtime: effectiveMtime
        )
    }

    private func upload(
        client targetClient: S3Client,
        contents: URL?,
        key: String,
        contentType: String?,
        ifMatchETag: String? = nil,
        progress: Progress
    ) async throws -> S3ObjectMetadata {
        if let contents {
            return try await targetClient.uploadObject(
                key: key,
                from: contents,
                contentType: contentType,
                ifMatchETag: ifMatchETag,
                progress: progress
            )
        }
        // No payload supplied → empty file.
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: empty) }
        return try await targetClient.uploadObject(
            key: key,
            from: empty,
            contentType: contentType,
            ifMatchETag: ifMatchETag,
            progress: progress
        )
    }

    // MARK: - Modify (rename / move / content / conflict detection / atomic save)

    struct ModifyOutcome: Sendable {
        let record: ItemRecord
        let shouldFetchContent: Bool
    }

    func modify(
        id: String,
        baseETag: String?,
        newParentID: String?,
        newName: String?,
        contents: URL?,
        contentType: String?,
        newMtime: Date?,
        mayOverwrite: Bool,
        progress: Progress
    ) async throws -> ModifyOutcome {
        try ensureWritable()
        guard var current = try store.item(id: id), !current.isDeleted, !current.isRoot else {
            throw S3Error.notFound(id)
        }
        if isBucketRootFolder(current) {
            throw S3Error.accessDenied("Buckets cannot be renamed or moved from Finder.")
        }
        let targetParentID = newParentID ?? current.parentID
        let targetName = newName ?? current.name
        let isMoving = (targetParentID != current.parentID || targetName != current.name)
        if isMoving && profile.isMultiBucket && targetParentID == Self.rootID {
            throw S3Error.accessDenied("Items cannot be moved directly to the account root.")
        }

        // Combined move/rename + content replacement on a file (common in macOS Atomic Save):
        // upload new bytes directly to the destination key, then delete the old key without a redundant CopyObject.
        if isMoving, let contents, !current.isFolder {
            guard let parent = try store.item(id: targetParentID), !parent.isDeleted, parent.isFolder else {
                throw S3Error.notFound("parent \(targetParentID)")
            }
            let newKey = PathMapper.childKey(parentKey: parent.s3Key, name: targetName, isFolder: false)
            if let clash = try store.activeItem(forKey: newKey), clash.itemID != id, !(mayOverwrite && !clash.isFolder) {
                throw NSFileProviderError(.filenameCollision)
            }
            let oldTarget = try resolveTarget(forRelativeKey: current.s3Key)
            let newTarget = try resolveTarget(forRelativeKey: newKey)
            let expectedETag = S3ObjectEntry.cleanETag(baseETag ?? current.etag)
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: contents.path)[.size] as? NSNumber)?.int64Value ?? 0

            // Conflict check on the source key before deleting it: if another machine updated `oldTarget`,
            // preserve it instead of deleting their newer version.
            var sourceModifiedRemotely = false
            let sameRemoteObject = (oldTarget.bucket == newTarget.bucket && oldTarget.objectKey == newTarget.objectKey)
            if profile.conflictPolicy == .keepBoth, let expectedETag, !sameRemoteObject {
                if let remoteOld = try? await oldTarget.client.headObject(key: oldTarget.objectKey),
                   let remoteETag = remoteOld.etag, remoteETag != expectedETag {
                    sourceModifiedRemotely = true
                }
            }

            let meta = try await activity.track(
                kind: .upload,
                itemName: targetName,
                s3Key: newTarget.objectKey,
                totalBytes: fileSize,
                progress: progress
            ) {
                try await newTarget.client.uploadObject(key: newTarget.objectKey, from: contents, contentType: contentType, progress: progress)
            }
            if !sameRemoteObject && !sourceModifiedRemotely {
                try? await oldTarget.client.deleteObject(key: oldTarget.objectKey)
            } else if sourceModifiedRemotely {
                activity.recordCompleted(
                    kind: .conflict,
                    itemName: current.name,
                    s3Key: oldTarget.objectKey,
                    detail: "Remote file changed before rename+save — preserved original “\(current.name)” on S3"
                )
            }
            current = try store.moveItem(id: id, newParentID: targetParentID, newName: targetName, overwriteExisting: mayOverwrite)
            current = try store.updateContent(
                id: id,
                size: meta.size,
                etag: meta.etag,
                storageClass: meta.storageClass,
                mtime: newMtime ?? meta.lastModified
            )
            return ModifyOutcome(record: current, shouldFetchContent: false)
        }

        if isMoving {
            guard let parent = try store.item(id: targetParentID), !parent.isDeleted, parent.isFolder else {
                throw S3Error.notFound("parent \(targetParentID)")
            }
            let newKey = PathMapper.childKey(parentKey: parent.s3Key, name: targetName, isFolder: current.isFolder)
            if let clash = try store.activeItem(forKey: newKey), clash.itemID != id,
               !(mayOverwrite && !current.isFolder && !clash.isFolder) {
                throw NSFileProviderError(.filenameCollision)
            }
            let newTarget = try resolveTarget(forRelativeKey: newKey)
            try await activity.track(
                kind: .move,
                itemName: targetName,
                s3Key: newTarget.objectKey,
                totalBytes: current.size,
                progress: progress
            ) {
                try await moveRemote(current, toKey: newKey, progress: progress)
            }
            current = try store.moveItem(id: id, newParentID: targetParentID, newName: targetName, overwriteExisting: mayOverwrite)
        }

        if let contents, !current.isFolder {
            let target = try resolveTarget(forRelativeKey: current.s3Key)
            let expectedETag = S3ObjectEntry.cleanETag(baseETag ?? current.etag)
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: contents.path)[.size] as? NSNumber)?.int64Value ?? 0
            var remoteExists = true

            // Layer 1: Pre-flight HeadObject conflict check (universal across B2, R2, AWS S3, MinIO & multipart).
            if profile.conflictPolicy == .keepBoth, let expectedETag {
                do {
                    let remoteMeta = try await target.client.headObject(key: target.objectKey)
                    if let remoteETag = remoteMeta.etag, remoteETag != expectedETag {
                        return try await resolveConflictByKeepingBoth(
                            original: current,
                            remoteMeta: remoteMeta,
                            localContents: contents,
                            contentType: contentType,
                            localSize: fileSize,
                            progress: progress
                        )
                    }
                } catch S3Error.notFound {
                    // Remote object was deleted while edited locally; upload without If-Match to preserve work.
                    remoteExists = false
                }
            }

            // Layer 2: Conditional If-Match on single-part PUT (AWS S3 / R2 / MinIO) catches mid-flight races.
            let conditionalETag = (profile.conflictPolicy == .keepBoth && remoteExists) ? expectedETag : nil
            do {
                let meta = try await activity.track(
                    kind: .upload,
                    itemName: current.name,
                    s3Key: target.objectKey,
                    totalBytes: fileSize,
                    progress: progress
                ) {
                    try await target.client.uploadObject(
                        key: target.objectKey,
                        from: contents,
                        contentType: contentType,
                        ifMatchETag: conditionalETag,
                        progress: progress
                    )
                }
                current = try store.updateContent(
                    id: id,
                    size: meta.size,
                    etag: meta.etag,
                    storageClass: meta.storageClass,
                    mtime: newMtime ?? meta.lastModified
                )
            } catch S3Error.conflict where profile.conflictPolicy == .keepBoth {
                let remoteMeta = try? await target.client.headObject(key: target.objectKey)
                return try await resolveConflictByKeepingBoth(
                    original: current,
                    remoteMeta: remoteMeta,
                    localContents: contents,
                    contentType: contentType,
                    localSize: fileSize,
                    progress: progress
                )
            }
        } else if let newMtime, current.mtime != newMtime {
            // Preserve macOS app metadata touches (Preview, Pages, Word, VS Code) so mtime doesn't bounce back.
            current = try store.updateMetadata(id: id, mtime: newMtime)
        }
        return ModifyOutcome(record: current, shouldFetchContent: false)
    }

    private func resolveConflictByKeepingBoth(
        original: ItemRecord,
        remoteMeta: S3ObjectMetadata?,
        localContents: URL,
        contentType: String?,
        localSize: Int64,
        progress: Progress
    ) async throws -> ModifyOutcome {
        let siblings = Set(((try? store.children(of: original.parentID)) ?? []).map(\.name))
        let conflictName = ConflictResolver.conflictFilename(
            originalName: original.name,
            existingNames: siblings
        )
        let parentKey = (try? store.item(id: original.parentID))?.s3Key ?? ""
        let conflictRelativeKey = PathMapper.childKey(parentKey: parentKey, name: conflictName, isFolder: false)
        let conflictTarget = try resolveTarget(forRelativeKey: conflictRelativeKey)

        let conflictMeta = try await activity.track(
            kind: .conflict,
            itemName: conflictName,
            s3Key: conflictTarget.objectKey,
            totalBytes: localSize,
            progress: progress
        ) {
            try await conflictTarget.client.uploadObject(
                key: conflictTarget.objectKey,
                from: localContents,
                contentType: contentType,
                progress: progress
            )
        }

        _ = try? store.createItem(
            parentID: original.parentID,
            name: conflictName,
            isFolder: false,
            size: conflictMeta.size,
            etag: conflictMeta.etag,
            storageClass: conflictMeta.storageClass,
            mtime: conflictMeta.lastModified ?? Date()
        )

        let updatedOriginal: ItemRecord
        if let remoteMeta {
            updatedOriginal = try store.updateContent(
                id: original.itemID,
                size: remoteMeta.size,
                etag: remoteMeta.etag,
                storageClass: remoteMeta.storageClass,
                mtime: remoteMeta.lastModified ?? original.mtime
            )
        } else {
            updatedOriginal = original
        }

        let originalTarget = try? resolveTarget(forRelativeKey: original.s3Key)
        activity.recordCompleted(
            kind: .conflict,
            itemName: original.name,
            s3Key: originalTarget?.objectKey ?? original.s3Key,
            detail: "Remote file changed — saved local copy as “\(conflictName)”"
        )
        signalWorkingSet()

        // Telling fileproviderd `shouldFetchContent = true` refreshes the original item with the newer remote version
        // while keeping the user's local edits intact in the sibling conflict copy.
        return ModifyOutcome(record: updatedOriginal, shouldFetchContent: true)
    }

    private func moveRemote(_ record: ItemRecord, toKey newKey: String, progress: Progress) async throws {
        let oldTarget = try resolveTarget(forRelativeKey: record.s3Key)
        let newTarget = try resolveTarget(forRelativeKey: newKey)

        guard record.isFolder else {
            _ = try await newTarget.client.copyObject(
                fromBucket: oldTarget.bucket,
                sourceKey: oldTarget.objectKey,
                to: newTarget.objectKey,
                sizeHint: record.size
            )
            try await oldTarget.client.deleteObject(key: oldTarget.objectKey)
            return
        }

        let entries = try await oldTarget.client.listAllKeys(under: oldTarget.objectKey)
        if entries.isEmpty {
            try await newTarget.client.createFolderMarker(key: newTarget.objectKey)
            return
        }
        progress.totalUnitCount = Int64(entries.count)

        // Copy everything first; only delete the originals once every copy succeeded.
        for chunk in entries.chunked(into: 8) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for entry in chunk {
                    let destination = newTarget.objectKey + entry.key.dropFirst(oldTarget.objectKey.count)
                    group.addTask { [destClient = newTarget.client, srcBucket = oldTarget.bucket] in
                        _ = try await destClient.copyObject(
                            fromBucket: srcBucket,
                            sourceKey: entry.key,
                            to: destination,
                            sizeHint: entry.size
                        )
                    }
                }
                try await group.waitForAll()
            }
            progress.completedUnitCount += Int64(chunk.count)
        }
        try await deleteKeys(entries.map(\.key), using: oldTarget.client)
    }

    // MARK: - Delete

    func delete(id: String, recursive: Bool) async throws {
        try ensureWritable()
        guard let record = try store.item(id: id), !record.isDeleted, !record.isRoot else { return }
        if isBucketRootFolder(record) {
            throw S3Error.accessDenied("Buckets cannot be deleted from Finder.")
        }

        let target = try resolveTarget(forRelativeKey: record.s3Key)
        try await activity.track(kind: .delete, itemName: record.name, s3Key: target.objectKey) {
            if record.isFolder {
                let entries = try await target.client.listAllKeys(under: target.objectKey)
                let hasRealChildren = entries.contains { entry in
                    entry.key != target.objectKey && !ExclusionFilter.isExcluded(key: entry.key)
                }
                if hasRealChildren && !recursive { throw NSFileProviderError(.directoryNotEmpty) }

                if profile.deleteBehavior == .permanentDeleteAllVersions,
                   let versions = try await listVersionsOrFallback(using: target.client, under: target.objectKey, exactKey: nil),
                   !versions.isEmpty {
                    try await deleteVersionTargets(
                        versions.map { S3VersionDeleteTarget(key: $0.key, versionId: $0.versionId) },
                        using: target.client
                    )
                } else {
                    try await deleteKeys(entries.map(\.key), using: target.client)
                }
            } else {
                if profile.deleteBehavior == .permanentDeleteAllVersions,
                   let versions = try await listVersionsOrFallback(using: target.client, under: target.objectKey, exactKey: target.objectKey),
                   !versions.isEmpty {
                    try await deleteVersionTargets(
                        versions.map { S3VersionDeleteTarget(key: $0.key, versionId: $0.versionId) },
                        using: target.client
                    )
                } else {
                    try await target.client.deleteObject(key: target.objectKey)
                }
            }
        }
        try store.deleteItem(id: id)

        // Keep an implicit parent folder alive if we just deleted its last child (skip top-level bucket folders).
        if let parent = try store.item(id: record.parentID),
           !parent.isRoot, !parent.isDeleted, parent.isImplicitFolder, !isBucketRootFolder(parent),
           try store.children(of: parent.itemID).isEmpty,
           let parentTarget = try? resolveTarget(forRelativeKey: parent.s3Key) {
            try? await parentTarget.client.createFolderMarker(key: parentTarget.objectKey)
        }
    }

    /// Lists versions for permanent delete, falling back to `nil` (standard delete) on providers
    /// that do not implement `ListObjectVersions` (e.g. Cloudflare R2 HTTP 501) or keys lacking `ListBucketVersions`.
    private func listVersionsOrFallback(using targetClient: S3Client, under prefix: String, exactKey: String?) async throws -> [S3ObjectVersion]? {
        do {
            return try await targetClient.listAllVersions(under: prefix, exactKey: exactKey)
        } catch S3Error.httpError(statusCode: 501, _, _), S3Error.accessDenied {
            return nil
        }
    }

    private func deleteVersionTargets(_ targets: [S3VersionDeleteTarget], using targetClient: S3Client) async throws {
        for batch in targets.chunked(into: 1000) {
            let failures = try await targetClient.deleteObjectVersions(targets: batch)
            if let first = failures.first {
                throw S3Error.httpError(statusCode: 500, code: first.code, message: "\(first.key): \(first.message)")
            }
        }
    }

    // MARK: - URL Sharing, Version Deep Links & Thumbnails

    func versionHistoryDeepLink(forItemID itemID: String) throws -> URL {
        guard let record = try store.item(id: itemID), !record.isDeleted, !record.isFolder else {
            throw S3Error.notFound(itemID)
        }
        let target = try resolveTarget(forRelativeKey: record.s3Key)
        var components = URLComponents()
        components.scheme = S3FinderConstants.urlScheme
        components.host = "versions"
        var queryItems = [
            URLQueryItem(name: "domain", value: profile.domainIdentifier),
            URLQueryItem(name: "key", value: target.objectKey)
        ]
        if profile.isMultiBucket {
            queryItems.append(URLQueryItem(name: "bucket", value: target.bucket))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw S3Error.invalidConfiguration("Failed to build version history URL")
        }
        return url
    }

    func generateShareURLs(actionIdentifier: String, itemIDs: [String]) throws -> (urls: [URL], label: String, itemName: String, s3Key: String) {
        var urls: [URL] = []
        var firstName = ""
        var firstKey = ""

        let label: String
        let builder: (ResolvedTarget) throws -> URL?

        switch actionIdentifier {
        case S3FinderConstants.CustomActionID.copyPresigned1h:
            label = "Copied Presigned URL (1h)"
            builder = { try $0.client.presignedGetURL(key: $0.objectKey, expiry: .oneHour) }
        case S3FinderConstants.CustomActionID.copyPresigned24h:
            label = "Copied Presigned URL (24h)"
            builder = { try $0.client.presignedGetURL(key: $0.objectKey, expiry: .oneDay) }
        case S3FinderConstants.CustomActionID.copyPresigned7d:
            label = "Copied Presigned URL (7d)"
            builder = { try $0.client.presignedGetURL(key: $0.objectKey, expiry: .sevenDays) }
        case S3FinderConstants.CustomActionID.copyPublicURL:
            label = "Copied Public URL"
            builder = { self.profile.publicURL(forFullS3Key: $0.objectKey) }
        default:
            throw CocoaError(.featureUnsupported)
        }

        for id in itemIDs {
            guard let record = try store.item(id: id), !record.isDeleted, !record.isFolder else { continue }
            let target = try resolveTarget(forRelativeKey: record.s3Key)
            if firstName.isEmpty {
                firstName = record.name
                firstKey = target.objectKey
            }
            if let url = try builder(target) {
                urls.append(url)
            }
        }

        guard !urls.isEmpty else {
            throw S3Error.invalidConfiguration("No shareable URL available for the selected item(s).")
        }
        let summaryName = urls.count == 1 ? firstName : "\(firstName) +\(urls.count - 1)"
        return (urls, label, summaryName, firstKey)
    }

    func fetchThumbnail(id: String, requestedSize: CGSize) async throws -> Data? {
        guard let record = try store.item(id: id), !record.isDeleted else { return nil }
        return try await thumbnails.thumbnailData(for: record, requestedSize: requestedSize)
    }

    private func deleteKeys(_ keys: [String], using targetClient: S3Client) async throws {
        for batch in keys.chunked(into: 1000) {
            let failures = try await targetClient.deleteObjects(keys: batch)
            if let first = failures.first {
                throw S3Error.httpError(statusCode: 500, code: first.code, message: "\(first.key): \(first.message)")
            }
        }
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

// MARK: - Error mapping

enum FileProviderErrors {
    static func map(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == NSFileProviderErrorDomain || ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError {
            return error
        }
        if error is CancellationError { return CocoaError(.userCancelled) }
        guard let s3 = error as? S3Error else { return NSFileProviderError(.cannotSynchronize) }
        switch s3 {
        case .notFound: return NSFileProviderError(.noSuchItem)
        case .authenticationFailed: return NSFileProviderError(.notAuthenticated)
        case .accessDenied: return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        case .networkError: return NSFileProviderError(.serverUnreachable)
        case .conflict: return NSFileProviderError(.filenameCollision)
        case .archivedObject:
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.cannotSynchronize.rawValue,
                userInfo: [NSLocalizedDescriptionKey: s3.localizedDescription]
            )
        case .cancelled: return CocoaError(.userCancelled)
        default: return NSFileProviderError(.cannotSynchronize)
        }
    }
}
