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
}
