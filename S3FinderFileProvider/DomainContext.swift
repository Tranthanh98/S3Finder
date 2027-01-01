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
        self.reconciler = FolderReconciler(store: store, client: client)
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
                _ = try await reconciler.reconcile(folderID: id, force: false)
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
        let key = fullKey(record.s3Key)
        let meta = try await activity.track(
            kind: .download,
            itemName: record.name,
            s3Key: key,
            totalBytes: record.size,
            progress: progress
        ) {
            try await client.downloadObject(key: key, to: destination, progress: progress)
        }
        var updated = record
        if meta.etag != record.etag || meta.size != record.size {
            updated = try store.updateContent(id: id, size: meta.size, etag: meta.etag, mtime: meta.lastModified ?? record.mtime)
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
        mayOverwrite: Bool,
        progress: Progress
    ) async throws -> ItemRecord {
        try ensureWritable()
        guard let parent = try store.item(id: parentID), !parent.isDeleted, parent.isFolder else {
            throw S3Error.notFound("parent \(parentID)")
        }
        let key = PathMapper.childKey(parentKey: parent.s3Key, name: name, isFolder: isFolder)
        let existing = try store.activeItem(forKey: key)

        if isFolder {
            if let existing { return existing }
            try await client.createFolderMarker(key: fullKey(key))
            return try store.createItem(parentID: parentID, name: name, isFolder: true)
        }

        if existing != nil && !mayOverwrite { throw NSFileProviderError(.filenameCollision) }
        let full = fullKey(key)
        let fileSize = contents.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value
        } ?? 0
        let meta = try await activity.track(
            kind: .upload,
            itemName: name,
            s3Key: full,
            totalBytes: fileSize,
            progress: progress
        ) {
            try await upload(contents: contents, key: full, contentType: contentType, progress: progress)
        }
        if let existing {
            return try store.updateContent(id: existing.itemID, size: meta.size, etag: meta.etag, mtime: meta.lastModified)
        }
        return try store.createItem(
            parentID: parentID, name: name, isFolder: false,
            size: meta.size, etag: meta.etag, mtime: meta.lastModified
        )
    }

    private func upload(contents: URL?, key: String, contentType: String?, progress: Progress) async throws -> S3ObjectMetadata {
        if let contents {
            return try await client.uploadObject(key: key, from: contents, contentType: contentType, progress: progress)
        }
        // No payload supplied → empty file.
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: empty) }
        return try await client.uploadObject(key: key, from: empty, contentType: contentType, progress: progress)
    }

    // MARK: - Modify (rename / move / content)

    func modify(
        id: String,
        newParentID: String?,
        newName: String?,
        contents: URL?,
        contentType: String?,
        progress: Progress
    ) async throws -> ItemRecord {
        try ensureWritable()
        guard var current = try store.item(id: id), !current.isDeleted, !current.isRoot else {
            throw S3Error.notFound(id)
        }
        let targetParentID = newParentID ?? current.parentID
        let targetName = newName ?? current.name

        if targetParentID != current.parentID || targetName != current.name {
            guard let parent = try store.item(id: targetParentID), !parent.isDeleted, parent.isFolder else {
                throw S3Error.notFound("parent \(targetParentID)")
            }
            let newKey = PathMapper.childKey(parentKey: parent.s3Key, name: targetName, isFolder: current.isFolder)
            if let clash = try store.activeItem(forKey: newKey), clash.itemID != id {
                throw NSFileProviderError(.filenameCollision)
            }
            try await activity.track(
                kind: .move,
                itemName: targetName,
                s3Key: fullKey(newKey),
                totalBytes: current.size,
                progress: progress
            ) {
                try await moveRemote(current, toKey: newKey, progress: progress)
            }
            current = try store.moveItem(id: id, newParentID: targetParentID, newName: targetName)
        }

        if let contents, !current.isFolder {
            let full = fullKey(current.s3Key)
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: contents.path)[.size] as? NSNumber)?.int64Value ?? 0
            let meta = try await activity.track(
                kind: .upload,
                itemName: current.name,
                s3Key: full,
                totalBytes: fileSize,
                progress: progress
            ) {
                try await client.uploadObject(
                    key: full, from: contents, contentType: contentType, progress: progress
                )
            }
            current = try store.updateContent(id: id, size: meta.size, etag: meta.etag, mtime: meta.lastModified)
        }
        return current
    }

    private func moveRemote(_ record: ItemRecord, toKey newKey: String, progress: Progress) async throws {
        let oldFull = fullKey(record.s3Key)
        let newFull = fullKey(newKey)

        guard record.isFolder else {
            _ = try await client.copyObject(from: oldFull, to: newFull, sizeHint: record.size)
            try await client.deleteObject(key: oldFull)
            return
        }

        let entries = try await client.listAllKeys(under: oldFull)
        if entries.isEmpty {
            try await client.createFolderMarker(key: newFull)
            return
        }
        progress.totalUnitCount = Int64(entries.count)

        // Copy everything first; only delete the originals once every copy succeeded.
        for chunk in entries.chunked(into: 8) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for entry in chunk {
                    let destination = newFull + entry.key.dropFirst(oldFull.count)
                    group.addTask { [client] in
                        _ = try await client.copyObject(from: entry.key, to: destination, sizeHint: entry.size)
                    }
                }
                try await group.waitForAll()
            }
            progress.completedUnitCount += Int64(chunk.count)
        }
        try await deleteKeys(entries.map(\.key))
    }

    // MARK: - Delete

    func delete(id: String, recursive: Bool) async throws {
        try ensureWritable()
        guard let record = try store.item(id: id), !record.isDeleted, !record.isRoot else { return }

        let full = fullKey(record.s3Key)
        try await activity.track(kind: .delete, itemName: record.name, s3Key: full) {
            if record.isFolder {
                let entries = try await client.listAllKeys(under: full)
                let hasRealChildren = entries.contains { entry in
                    entry.key != full && !ExclusionFilter.isExcluded(key: entry.key)
                }
                if hasRealChildren && !recursive { throw NSFileProviderError(.directoryNotEmpty) }
                try await deleteKeys(entries.map(\.key))
            } else {
                try await client.deleteObject(key: full)
            }
        }
        try store.deleteItem(id: id)

        // Keep an implicit parent folder alive if we just deleted its last child.
        if let parent = try store.item(id: record.parentID),
           !parent.isRoot, !parent.isDeleted, parent.isImplicitFolder,
           try store.children(of: parent.itemID).isEmpty {
            try? await client.createFolderMarker(key: fullKey(parent.s3Key))
        }
    }

    // MARK: - URL Sharing & Thumbnails

    func generateShareURLs(actionIdentifier: String, itemIDs: [String]) throws -> (urls: [URL], label: String, itemName: String, s3Key: String) {
        var urls: [URL] = []
        var firstName = ""
        var firstKey = ""

        let label: String
        let builder: (String) throws -> URL?

        switch actionIdentifier {
        case S3FinderConstants.CustomActionID.copyPresigned1h:
            label = "Copied Presigned URL (1h)"
            builder = { try self.client.presignedGetURL(key: $0, expiry: .oneHour) }
        case S3FinderConstants.CustomActionID.copyPresigned24h:
            label = "Copied Presigned URL (24h)"
            builder = { try self.client.presignedGetURL(key: $0, expiry: .oneDay) }
        case S3FinderConstants.CustomActionID.copyPresigned7d:
            label = "Copied Presigned URL (7d)"
            builder = { try self.client.presignedGetURL(key: $0, expiry: .sevenDays) }
        case S3FinderConstants.CustomActionID.copyPublicURL:
            label = "Copied Public URL"
            builder = { self.profile.publicURL(forFullS3Key: $0) }
        default:
            throw CocoaError(.featureUnsupported)
        }

        for id in itemIDs {
            guard let record = try store.item(id: id), !record.isDeleted, !record.isFolder else { continue }
            let key = fullKey(record.s3Key)
            if firstName.isEmpty {
                firstName = record.name
                firstKey = key
            }
            if let url = try builder(key) {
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

    private func deleteKeys(_ keys: [String]) async throws {
        for batch in keys.chunked(into: 1000) {
            let failures = try await client.deleteObjects(keys: batch)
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
        case .cancelled: return CocoaError(.userCancelled)
        default: return NSFileProviderError(.cannotSynchronize)
        }
    }
}
