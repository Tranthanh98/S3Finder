import Foundation

/// One row of the `items` table: stable UUID <-> current S3 key mapping.
public struct ItemRecord: Equatable, Sendable {
    public var itemID: String
    public var parentID: String
    /// Key relative to the profile `rootPrefix`. Folders end with `/`; root is `""`.
    public var s3Key: String
    public var name: String
    public var isFolder: Bool
    /// `true` when the folder only exists because of a CommonPrefix (no explicit 0-byte marker known).
    public var isImplicitFolder: Bool
    public var size: Int64
    public var etag: String?
    public var storageClass: String?
    public var contentVersion: Int64
    public var metadataVersion: Int64
    public var mtime: Date?
    public var isDeleted: Bool
    public var updatedAnchor: Int64

    public var isRoot: Bool { itemID == S3FinderConstants.rootContainerIdentifier }
    public var isArchived: Bool { S3StorageClass.isArchived(storageClass) }

    public init(
        itemID: String = UUID().uuidString,
        parentID: String,
        s3Key: String,
        name: String? = nil,
        isFolder: Bool,
        isImplicitFolder: Bool = false,
        size: Int64 = 0,
        etag: String? = nil,
        storageClass: String? = nil,
        contentVersion: Int64 = 1,
        metadataVersion: Int64 = 1,
        mtime: Date? = nil,
        isDeleted: Bool = false,
        updatedAnchor: Int64 = 0
    ) {
        self.itemID = itemID
        self.parentID = parentID
        self.s3Key = s3Key
        self.name = name ?? PathMapper.name(ofKey: s3Key)
        self.isFolder = isFolder
        self.isImplicitFolder = isImplicitFolder
        self.size = size
        self.etag = etag
        self.storageClass = storageClass
        self.contentVersion = contentVersion
        self.metadataVersion = metadataVersion
        self.mtime = mtime
        self.isDeleted = isDeleted
        self.updatedAnchor = updatedAnchor
    }
}

public struct ItemChanges: Equatable, Sendable {
    public var updated: [ItemRecord]
    public var deletedIDs: [String]
    public var newAnchor: Int64
}
