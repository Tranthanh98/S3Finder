import AppKit
import FileProvider
import Foundation
import S3FinderCore
import UniformTypeIdentifiers

final class FileProviderExtension: NSObject,
    NSFileProviderReplicatedExtension,
    NSFileProviderCustomAction,
    NSFileProviderThumbnailing
{
    private let domain: NSFileProviderDomain
    private let setup: Result<DomainContext, Error>
    private var pollTimer: DispatchSourceTimer?

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.setup = Result { try DomainContext(domain: domain) }
        super.init()
        startPolling()
    }

    func invalidate() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    /// S3 can't push changes, so ask the system to re-run the working set enumerator periodically.
    /// Set `pollIntervalSeconds = 0` on a profile to disable periodic polling (manual refresh only).
    private func startPolling() {
        guard case .success(let context) = setup else { return }
        let interval = context.profile.pollIntervalSeconds
        guard interval > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { context.signalWorkingSet() }
        timer.resume()
        pollTimer = timer
    }

    // MARK: - Helpers

    private func withContext(_ fail: (Error) -> Void) -> DomainContext? {
        switch setup {
        case .success(let context): return context
        case .failure(let error):
            fail(FileProviderErrors.map(error))
            return nil
        }
    }

    /// Runs `work` as a cancellable task tied to the returned `Progress`.
    private func run(_ progress: Progress, _ work: @escaping @Sendable () async -> Void) -> Progress {
        let task = Task { await work() }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private static func mimeType(forFilename name: String, contentType: UTType?) -> String? {
        if let mime = contentType?.preferredMIMEType { return mime }
        return UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType
    }

    // MARK: - Item metadata

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        guard let context = withContext({ completionHandler(nil, $0) }) else { return Progress() }
        if identifier == .workingSet || identifier == .trashContainer {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }
        do {
            let id = DomainContext.recordID(for: identifier)
            guard let record = try context.store.item(id: id), !record.isDeleted else {
                completionHandler(nil, NSFileProviderError(.noSuchItem))
                return Progress()
            }
            completionHandler(context.item(for: record), nil)
        } catch {
            completionHandler(nil, FileProviderErrors.map(error))
        }
        return Progress()
    }

    // MARK: - Download

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        guard let context = withContext({ completionHandler(nil, nil, $0) }) else { return Progress() }
        let progress = Progress(totalUnitCount: 100)
        let id = DomainContext.recordID(for: itemIdentifier)
        return run(progress) {
            do {
                let (url, record) = try await context.download(id: id, progress: progress)
                completionHandler(url, context.item(for: record), nil)
            } catch {
                completionHandler(nil, nil, FileProviderErrors.map(error))
            }
        }
    }

    // MARK: - Create

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        guard let context = withContext({ completionHandler(nil, [], false, $0) }) else { return Progress() }

        let name = itemTemplate.filename
        let type = itemTemplate.contentType
        // Finder junk (.DS_Store, ._*) stays local-only and never reaches the bucket.
        if ExclusionFilter.isExcluded(name: name) || type?.conforms(to: .symbolicLink) == true {
            completionHandler(nil, [], false, NSFileProviderError(.excludedFromSync))
            return Progress()
        }

        let isFolder = type?.conforms(to: .directory) == true
        let parentID = DomainContext.recordID(for: itemTemplate.parentItemIdentifier)
        let mime = Self.mimeType(forFilename: name, contentType: type)
        let mtime = itemTemplate.contentModificationDate ?? nil
        let overwrite = options.contains(.mayAlreadyExist)
        let progress = Progress(totalUnitCount: 100)

        return run(progress) {
            do {
                let record = try await context.create(
                    parentID: parentID, name: name, isFolder: isFolder,
                    contents: url, contentType: mime, mtime: mtime, mayOverwrite: overwrite, progress: progress
                )
                completionHandler(context.item(for: record), [], false, nil)
            } catch {
                completionHandler(nil, [], false, FileProviderErrors.map(error))
            }
        }
    }

    // MARK: - Modify

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        guard let context = withContext({ completionHandler(nil, [], false, $0) }) else { return Progress() }

        let id = DomainContext.recordID(for: item.itemIdentifier)
        let renaming = changedFields.contains(.filename)
        let reparenting = changedFields.contains(.parentItemIdentifier)

        if item.parentItemIdentifier == .trashContainer {
            completionHandler(nil, [], false, NSFileProviderError(.cannotSynchronize))
            return Progress()
        }
        if renaming, ExclusionFilter.isExcluded(name: item.filename) {
            completionHandler(nil, [], false, NSFileProviderError(.excludedFromSync))
            return Progress()
        }

        let newName: String? = renaming ? item.filename : nil
        let newParent: String? = reparenting ? DomainContext.recordID(for: item.parentItemIdentifier) : nil
        let contents: URL? = changedFields.contains(.contents) ? newContents : nil
        let newMtime: Date? = changedFields.contains(.contentModificationDate) ? (item.contentModificationDate ?? nil) : nil
        let baseETag = ConflictResolver.parseETag(fromContentVersion: version.contentVersion)
        let mayOverwrite = options.contains(.mayAlreadyExist)
        let mime = Self.mimeType(forFilename: item.filename, contentType: item.contentType)
        let progress = Progress(totalUnitCount: 100)

        return run(progress) {
            do {
                let outcome = try await context.modify(
                    id: id,
                    baseETag: baseETag,
                    newParentID: newParent,
                    newName: newName,
                    contents: contents,
                    contentType: mime,
                    newMtime: newMtime,
                    mayOverwrite: mayOverwrite,
                    progress: progress
                )
                completionHandler(context.item(for: outcome.record), [], outcome.shouldFetchContent, nil)
            } catch {
                completionHandler(nil, [], false, FileProviderErrors.map(error))
            }
        }
    }

    // MARK: - Delete

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        guard let context = withContext({ completionHandler($0) }) else { return Progress() }
        let id = DomainContext.recordID(for: identifier)
        let recursive = options.contains(.recursive)
        return run(Progress(totalUnitCount: 1)) {
            do {
                try await context.delete(id: id, recursive: recursive)
                completionHandler(nil)
            } catch {
                completionHandler(FileProviderErrors.map(error))
            }
        }
    }

    // MARK: - Enumeration

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        let context = try setup.get()
        switch containerItemIdentifier {
        case .workingSet:
            return WorkingSetEnumerator(context: context)
        case .trashContainer:
            return EmptyEnumerator()
        default:
            return FolderEnumerator(context: context, folderID: DomainContext.recordID(for: containerItemIdentifier))
        }
    }

    // MARK: - Custom Finder Context Actions (Presigned / Public URL)

    func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        guard let context = withContext({ completionHandler($0) }) else { return Progress() }
        let progress = Progress(totalUnitCount: 1)
        let recordIDs = itemIdentifiers.map(DomainContext.recordID(for:))
        let actionRaw = actionIdentifier.rawValue
        let finishOnce = OnceErrorCompletion(completionHandler)

        let task = Task {
            do {
                try Task.checkCancellation()
                if actionRaw == S3FinderConstants.CustomActionID.viewVersions, let firstID = recordIDs.first {
                    let deepLink = try context.versionHistoryDeepLink(forItemID: firstID)
                    try Task.checkCancellation()
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        NSWorkspace.shared.open(deepLink)
                    }
                    progress.completedUnitCount = 1
                    finishOnce.complete(nil)
                    return
                }

                let result = try context.generateShareURLs(actionIdentifier: actionRaw, itemIDs: recordIDs)
                try Task.checkCancellation()
                let joined = result.urls.map(\.absoluteString).joined(separator: "\n")
                let copied = await MainActor.run { () -> Bool in
                    guard !Task.isCancelled else { return false }
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(joined, forType: .string)
                    return true
                }
                guard copied, !Task.isCancelled else {
                    finishOnce.complete(CocoaError(.userCancelled))
                    return
                }
                context.activity.recordCompleted(
                    kind: .link,
                    itemName: result.itemName,
                    s3Key: result.s3Key,
                    detail: result.label
                )
                progress.completedUnitCount = 1
                finishOnce.complete(nil)
            } catch {
                if !Task.isCancelled {
                    context.activity.recordFailure(
                        kind: .link,
                        itemName: actionRaw,
                        s3Key: "",
                        error: error
                    )
                }
                finishOnce.complete(FileProviderErrors.map(error))
            }
        }
        progress.cancellationHandler = {
            task.cancel()
            finishOnce.complete(CocoaError(.userCancelled))
        }
        return progress
    }

    // MARK: - Thumbnails

    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        guard let context = withContext({ completionHandler($0) }) else { return Progress() }
        guard !itemIdentifiers.isEmpty else {
            completionHandler(nil)
            return Progress()
        }

        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        let responder = ThumbnailBatchResponder(
            perThumbnail: perThumbnailCompletionHandler,
            completion: completionHandler
        )

        let task = Task {
            let maxConcurrency = 4
            await withTaskGroup(of: Void.self) { group in
                var index = 0
                let initial = min(maxConcurrency, itemIdentifiers.count)

                func enqueue(_ identifier: NSFileProviderItemIdentifier) {
                    group.addTask {
                        if Task.isCancelled { return }
                        let recordID = DomainContext.recordID(for: identifier)
                        do {
                            let data = try await context.fetchThumbnail(id: recordID, requestedSize: size)
                            if !Task.isCancelled {
                                responder.deliver(identifier, data: data, error: nil)
                            }
                        } catch {
                            if !Task.isCancelled {
                                // Per NSFileProviderThumbnailing docs, pass nil/nil when unsupported or transient failure shouldn't break UI.
                                responder.deliver(identifier, data: nil, error: nil)
                            }
                        }
                    }
                }

                while index < initial {
                    enqueue(itemIdentifiers[index])
                    index += 1
                }

                while await group.next() != nil {
                    progress.completedUnitCount += 1
                    if Task.isCancelled { break }
                    if index < itemIdentifiers.count {
                        enqueue(itemIdentifiers[index])
                        index += 1
                    }
                }
            }

            if Task.isCancelled {
                responder.finish(CocoaError(.userCancelled))
            } else {
                responder.finish(nil)
            }
        }

        progress.cancellationHandler = {
            task.cancel()
            responder.finish(CocoaError(.userCancelled))
        }
        return progress
    }
}

/// Ensures an extension completion handler is invoked at most once even under concurrent cancellation.
private final class OnceErrorCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((Error?) -> Void)?

    init(_ handler: @escaping (Error?) -> Void) {
        self.handler = handler
    }

    func complete(_ error: Error?) {
        let callback: ((Error?) -> Void)? = lock.withLock {
            let cb = handler
            handler = nil
            return cb
        }
        callback?(error)
    }
}

/// Coordinates `perThumbnailCompletionHandler` and final `completionHandler` without deadlocks:
/// - No `perThumbnailCompletionHandler` starts after `finish(_:)` is triggered.
/// - `completionHandler` waits for any already-executing `perThumbnailCompletionHandler` to return,
///   preserving Apple's `NSFileProviderThumbnailing` callback ordering contract.
private final class ThumbnailBatchResponder: @unchecked Sendable {
    private let lock = NSLock()
    private let perThumbnail: (NSFileProviderItemIdentifier, Data?, Error?) -> Void
    private var completion: ((Error?) -> Void)?
    private var isFinished = false
    private var inFlightDeliveries = 0
    private var deferredFinish: ((Error?) -> Void, Error?)?

    init(
        perThumbnail: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completion: @escaping (Error?) -> Void
    ) {
        self.perThumbnail = perThumbnail
        self.completion = completion
    }

    func deliver(_ identifier: NSFileProviderItemIdentifier, data: Data?, error: Error?) {
        let allowed: Bool = lock.withLock {
            guard !isFinished else { return false }
            inFlightDeliveries += 1
            return true
        }
        guard allowed else { return }

        perThumbnail(identifier, data, error)

        let pending: (((Error?) -> Void), Error?)? = lock.withLock {
            inFlightDeliveries -= 1
            guard inFlightDeliveries == 0, let deferred = deferredFinish else { return nil }
            deferredFinish = nil
            return deferred
        }
        pending?.0(pending?.1)
    }

    func finish(_ error: Error?) {
        let immediate: (((Error?) -> Void), Error?)? = lock.withLock {
            guard !isFinished else { return nil }
            isFinished = true
            guard let cb = completion else { return nil }
            completion = nil
            if inFlightDeliveries == 0 {
                return (cb, error)
            }
            deferredFinish = (cb, error)
            return nil
        }
        immediate?.0(immediate?.1)
    }
}
