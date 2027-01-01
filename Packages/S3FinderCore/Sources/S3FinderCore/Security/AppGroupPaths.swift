import Foundation

public struct AppGroupPaths: Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    /// Resolves the shared App Group container using the `S3FinderAppGroupID` Info.plist entry
    /// (populated from `$(TeamIdentifierPrefix)com.thanhtran.s3finder.shared` at build time),
    /// falling back to `~/Library/Application Support/com.thanhtran.s3finder` when running unsigned/in tests.
    public static func resolveDefault(bundle: Bundle = .main) -> AppGroupPaths {
        if let groupID = bundle.object(forInfoDictionaryKey: S3FinderConstants.infoPlistAppGroupKey) as? String,
           !groupID.isEmpty,
           !groupID.contains("$("),
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
            return AppGroupPaths(baseDirectory: container)
        }

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return AppGroupPaths(
            baseDirectory: appSupport.appendingPathComponent(S3FinderConstants.appBundleID, isDirectory: true)
        )
    }

    public static func resolveKeychainAccessGroup(bundle: Bundle = .main) -> String? {
        if let accessGroup = bundle.object(forInfoDictionaryKey: S3FinderConstants.infoPlistKeychainGroupKey) as? String,
           !accessGroup.isEmpty,
           !accessGroup.contains("$(") {
            return accessGroup
        }
        return nil
    }

    public var profilesFileURL: URL {
        baseDirectory.appendingPathComponent("profiles.json", isDirectory: false)
    }

    public var databasesDirectoryURL: URL {
        baseDirectory.appendingPathComponent("Databases", isDirectory: true)
    }

    public var activityDatabaseURL: URL {
        baseDirectory.appendingPathComponent("activity.sqlite", isDirectory: false)
    }

    public var thumbnailsDirectoryURL: URL {
        baseDirectory
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("Thumbnails", isDirectory: true)
    }

    public func thumbnailCacheDirectoryURL(forDomainID domainID: String) -> URL {
        let sanitized = domainID.replacingOccurrences(of: "/", with: "_")
        return thumbnailsDirectoryURL.appendingPathComponent(sanitized, isDirectory: true)
    }

    public func databaseURL(forDomainID domainID: String) -> URL {
        let sanitized = domainID.replacingOccurrences(of: "/", with: "_")
        return databasesDirectoryURL.appendingPathComponent("\(sanitized).sqlite", isDirectory: false)
    }

    public func ensureDirectoriesExist() throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: databasesDirectoryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbnailsDirectoryURL, withIntermediateDirectories: true)
    }
}
