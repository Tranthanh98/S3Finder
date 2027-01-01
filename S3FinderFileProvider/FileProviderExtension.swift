import FileProvider
import Foundation
import S3FinderCore
import UniformTypeIdentifiers

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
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
        let overwrite = options.contains(.mayAlreadyExist)
        let progress = Progress(totalUnitCount: 100)

        return run(progress) {
            do {
                let record = try await context.create(
                    parentID: parentID, name: name, isFolder: isFolder,
                    contents: url, contentType: mime, mayOverwrite: overwrite, progress: progress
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
        let mime = Self.mimeType(forFilename: item.filename, contentType: item.contentType)
        let progress = Progress(totalUnitCount: 100)

        return run(progress) {
            do {
                let record = try await context.modify(
                    id: id, newParentID: newParent, newName: newName,
                    contents: contents, contentType: mime, progress: progress
                )
                completionHandler(context.item(for: record), [], false, nil)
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
}
