import FileProvider
import Foundation
import S3FinderCore

/// Lists one folder. Each listing is reconciled into SQLite first so UUIDs stay stable.
final class FolderEnumerator: NSObject, NSFileProviderEnumerator {
    private let context: DomainContext
    private let folderID: String

    init(context: DomainContext, folderID: String) {
        self.context = context
        self.folderID = folderID
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let context = context
        let folderID = folderID
        Task {
            do {
                let cachedSnapshot: (children: [ItemRecord], anchor: Int64)? = try context.store.transaction { tx in
                    guard let folder = try tx.item(id: folderID), !folder.isDeleted, folder.isFolder else {
                        throw S3Error.notFound("folder \(folderID)")
                    }
                    guard try tx.lastSyncedAt(folderID: folderID) != nil else { return nil }
                    return (try tx.activeChildren(of: folderID), try tx.currentAnchor())
                }

                if let snapshot = cachedSnapshot {
                    // Stale-while-revalidate: serve cached SQLite items immediately so Finder opens instantly,
                    // then reconcile with S3 in the background (respecting pollIntervalSeconds; skipped in Manual-only mode).
                    observer.didEnumerate(snapshot.children.map { context.item(for: $0) })
                    observer.finishEnumerating(upTo: nil)

                    if context.profile.pollIntervalSeconds > 0 {
                        let anchorBefore = snapshot.anchor
                        Task.detached(priority: .utility) {
                            _ = try? await context.reconciler.reconcile(folderID: folderID, force: false)
                            if let anchorAfter = try? context.store.currentAnchor(), anchorAfter != anchorBefore {
                                context.signalWorkingSet()
                            }
                        }
                    }
                    return
                }

                let anchorBefore = try context.store.currentAnchor()
                let children = try await context.reconciler.reconcile(folderID: folderID, force: true)
                observer.didEnumerate(children.map { context.item(for: $0) })
                observer.finishEnumerating(upTo: nil)
                if try context.store.currentAnchor() != anchorBefore {
                    context.signalWorkingSet()
                }
            } catch {
                observer.finishEnumeratingWithError(FileProviderErrors.map(error))
            }
        }
    }

    // Changes are delivered through the working set enumerator.
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(nil)
    }
}

/// Feeds `fileproviderd` with everything that changed since the last sync anchor.
final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    private let context: DomainContext

    init(context: DomainContext) {
        self.context = context
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let context = context
        Task {
            guard let text = String(data: anchor.rawValue, encoding: .utf8), let since = Int64(text) else {
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                return
            }
            // S3 has no change feed: poll the folders the user has opened, then report the SQLite diff.
            await context.refreshKnownFolders()
            do {
                let changes = try context.store.changes(since: since)
                if !changes.updated.isEmpty {
                    observer.didUpdate(changes.updated.map { context.item(for: $0) })
                }
                if !changes.deletedIDs.isEmpty {
                    observer.didDeleteItems(withIdentifiers: changes.deletedIDs.map(DomainContext.identifier(forRecordID:)))
                }
                observer.finishEnumeratingChanges(upTo: Self.anchor(changes.newAnchor), moreComing: false)
            } catch {
                observer.finishEnumeratingWithError(FileProviderErrors.map(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler((try? context.store.currentAnchor()).map(Self.anchor))
    }

    static func anchor(_ value: Int64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(String(value).utf8))
    }
}

final class EmptyEnumerator: NSObject, NSFileProviderEnumerator {
    func invalidate() {}
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(nil)
    }
}
