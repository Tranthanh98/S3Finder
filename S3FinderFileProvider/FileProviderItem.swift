import FileProvider
import Foundation
import S3FinderCore
import UniformTypeIdentifiers

final class FileProviderItem: NSObject, NSFileProviderItem {
    private let record: ItemRecord
    private let readOnly: Bool
    private let hasPublicURL: Bool
    private let displayName: String

    init(record: ItemRecord, profile: S3Profile, rootName: String) {
        self.record = record
        self.readOnly = profile.isReadOnly
        self.hasPublicURL = profile.publicBaseURL != nil
        self.displayName = record.isRoot ? rootName : record.name
    }

    var itemIdentifier: NSFileProviderItemIdentifier {
        DomainContext.identifier(forRecordID: record.itemID)
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        record.isRoot ? .rootContainer : DomainContext.identifier(forRecordID: record.parentID)
    }

    var filename: String { displayName }

    var contentType: UTType {
        if record.isFolder { return .folder }
        let ext = (record.name as NSString).pathExtension
        return UTType(filenameExtension: ext) ?? .data
    }

    var capabilities: NSFileProviderItemCapabilities {
        if readOnly {
            return record.isFolder ? [.allowsReading, .allowsContentEnumerating] : [.allowsReading]
        }
        if record.isRoot { return [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems] }
        var caps: NSFileProviderItemCapabilities = [.allowsReading, .allowsRenaming, .allowsReparenting, .allowsDeleting]
        if record.isFolder {
            caps.formUnion([.allowsContentEnumerating, .allowsAddingSubItems])
        } else {
            caps.insert(.allowsWriting)
        }
        return caps
    }

    var documentSize: NSNumber? {
        record.isFolder ? nil : NSNumber(value: record.size)
    }

    var creationDate: Date? { record.mtime }
    var contentModificationDate: Date? { record.mtime }

    /// Content version tracks the ETag; metadata version tracks rename/move (kept separate on purpose).
    var itemVersion: NSFileProviderItemVersion {
        let content = "\(record.contentVersion):\(record.etag ?? "")"
        return NSFileProviderItemVersion(
            contentVersion: Data(content.utf8),
            metadataVersion: Data("\(record.metadataVersion)".utf8)
        )
    }

    /// Exposed to `NSExtensionFileProviderActionActivationRule` predicates in Finder's context menu.
    var userInfo: [AnyHashable: Any]? {
        [
            "isFile": !record.isFolder,
            "hasPublicURL": hasPublicURL
        ]
    }
}
