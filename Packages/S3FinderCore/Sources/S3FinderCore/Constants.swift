import Foundation

public enum S3FinderConstants {
    public static let appBundleID = "com.thanhtran.s3finder"
    public static let fileProviderBundleID = "com.thanhtran.s3finder.fileprovider"
    public static let appGroupSuffix = "com.thanhtran.s3finder.shared"
    public static let keychainService = "com.thanhtran.s3finder.credentials"
    public static let infoPlistAppGroupKey = "S3FinderAppGroupID"
    public static let infoPlistKeychainGroupKey = "S3FinderKeychainAccessGroup"
    public static let rootContainerIdentifier = "NSFileProviderRootContainerItemIdentifier"
    public static let workingSetContainerIdentifier = "NSFileProviderWorkingSetContainerItemIdentifier"
    public static let defaultMaxKeys = 1000
    public static let singlePartCopyLimitBytes: Int64 = 5 * 1024 * 1024 * 1024 // 5 GiB
    public static let multipartThresholdBytes: Int64 = 100 * 1024 * 1024 // 100 MiB
    public static let defaultMultipartPartSizeBytes: Int64 = 16 * 1024 * 1024 // 16 MiB
    public static let defaultMultipartConcurrency = 4
    public static let defaultPollIntervalSeconds = 60

    // Phase 5 — Presigned URLs, Thumbnails, Activity
    public static let maxPresignedURLExpirySeconds: Int = 7 * 24 * 60 * 60 // 604_800 (7 days)
    public static let maxThumbnailSourceBytes: Int64 = 25 * 1024 * 1024 // 25 MiB
    public static let thumbnailCacheLimitBytes: Int64 = 100 * 1024 * 1024 // 100 MiB
    public static let activityHistoryLimit: Int = 200
    public static let activityDarwinNotificationName = "com.thanhtran.s3finder.activity.updated"
    public static let urlScheme = "s3finder"

    public enum CustomActionID {
        public static let copyPresigned1h = "com.thanhtran.s3finder.action.copyPresigned1h"
        public static let copyPresigned24h = "com.thanhtran.s3finder.action.copyPresigned24h"
        public static let copyPresigned7d = "com.thanhtran.s3finder.action.copyPresigned7d"
        public static let copyPublicURL = "com.thanhtran.s3finder.action.copyPublicURL"
        public static let viewVersions = "com.thanhtran.s3finder.action.viewVersions"
    }
}
