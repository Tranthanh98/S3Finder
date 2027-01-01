import AppKit
import Foundation
import Observation
import S3FinderCore

enum SidebarDestination: Hashable {
    case activity
    case bucket(UUID)
    case newBucket
}

struct VersionHistoryRequest: Identifiable, Hashable {
    let id = UUID()
    let profileID: UUID
    let bucketOverride: String?
    let initialPrefix: String
}

@Observable
final class AppModel {
    var profiles: [S3Profile] = []
    var mountedIDs: Set<String> = []
    var selectedDestination: SidebarDestination?
    var versionHistoryRequest: VersionHistoryRequest?
    var errorMessage: String?
    var hideDockWhenClosed: Bool {
        didSet {
            UserDefaults.standard.set(hideDockWhenClosed, forKey: AppDelegate.hideDockDefaultsKey)
            (NSApp.delegate as? AppDelegate)?.syncActivationPolicy()
        }
    }

    private let profileStore = ProfileStore()
    private let credentialsStore = KeychainCredentialsStore()
    private let domains = DomainController()

    init() {
        if UserDefaults.standard.object(forKey: AppDelegate.hideDockDefaultsKey) == nil {
            UserDefaults.standard.set(true, forKey: AppDelegate.hideDockDefaultsKey)
        }
        self.hideDockWhenClosed = UserDefaults.standard.bool(forKey: AppDelegate.hideDockDefaultsKey)
        Task { @MainActor [weak self] in
            await self?.reload()
        }
    }

    func reload() async {
        do {
            try profileStore.paths.ensureDirectoriesExist()
            profiles = try profileStore.loadProfiles()
        } catch {
            errorMessage = error.localizedDescription
        }
        mountedIDs = await domains.mountedDomainIdentifiers()
    }

    func isMounted(_ profile: S3Profile) -> Bool {
        mountedIDs.contains(profile.domainIdentifier)
    }

    func credentials(for profile: S3Profile) -> S3Credentials? {
        try? credentialsStore.load(for: profile.id)
    }

    func save(_ profile: S3Profile, credentials: S3Credentials, isNew: Bool = false) async throws {
        var profile = profile
        profile.updatedAt = Date()
        let previous = profiles.first(where: { $0.id == profile.id })
        let namespaceChanged = previous.map {
            $0.bucket != profile.bucket
                || $0.normalizedRootPrefix != profile.normalizedRootPrefix
                || $0.endpointURL != profile.endpointURL
        } ?? false
        let wasMounted = isMounted(profile)

        // If switching between single-bucket <-> all-buckets or changing bucket/prefix/endpoint,
        // unmount first so the extension releases its SQLite WAL handles before deleting stale cache files.
        if namespaceChanged {
            if wasMounted {
                try? await domains.unmount(profile)
            }
            removeDomainCacheFiles(forDomainID: profile.domainIdentifier)
        }

        try credentialsStore.save(credentials, for: profile.id)
        profiles = try profileStore.upsert(profile)

        if isNew && profile.isEnabled {
            try? await domains.mount(profile)
        } else if wasMounted {
            if namespaceChanged {
                try await domains.mount(profile)
            } else {
                try await domains.remount(profile)
            }
        }
        mountedIDs = await domains.mountedDomainIdentifiers()
    }

    func delete(_ profile: S3Profile) async {
        do {
            if isMounted(profile) { try await domains.unmount(profile) }
            try credentialsStore.delete(for: profile.id)
            profiles = try profileStore.delete(profileID: profile.id)
            removeDomainCacheFiles(forDomainID: profile.domainIdentifier)
            if let activityStore = try? ActivityStore(url: profileStore.paths.activityDatabaseURL) {
                try? activityStore.deleteAll(forDomainID: profile.domainIdentifier)
            }
            if selectedDestination == .bucket(profile.id) {
                selectedDestination = nil
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        mountedIDs = await domains.mountedDomainIdentifiers()
    }

    private func removeDomainCacheFiles(forDomainID domainID: String) {
        let fm = FileManager.default
        let dbURL = profileStore.paths.databaseURL(forDomainID: domainID)
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: dbURL.path + suffix)
        }
        try? fm.removeItem(at: profileStore.paths.thumbnailCacheDirectoryURL(forDomainID: domainID))
    }

    func thumbnailCacheTotalBytes() -> Int64 {
        let root = profileStore.paths.thumbnailsDirectoryURL
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               vals.isRegularFile == true {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }

    func clearAllThumbnailCaches() {
        let fm = FileManager.default
        let root = profileStore.paths.thumbnailsDirectoryURL
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func setMounted(_ profile: S3Profile, _ mounted: Bool) async {
        do {
            if mounted { try await domains.mount(profile) } else { try await domains.unmount(profile) }
        } catch {
            errorMessage = error.localizedDescription
        }
        mountedIDs = await domains.mountedDomainIdentifiers()
    }

    func forceRefresh(_ profile: S3Profile) async {
        do { try await domains.signalRefresh(profile) } catch { errorMessage = error.localizedDescription }
    }

    func openInFinder(_ profile: S3Profile) async {
        do {
            if let url = try await domains.userVisibleRootURL(for: profile) {
                NSWorkspace.shared.open(url)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func testConnection(_ profile: S3Profile, credentials: S3Credentials) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let client = S3Client(
            profile: profile,
            credentials: credentials,
            session: session,
            retryPolicy: .none
        )
        if profile.isMultiBucket {
            _ = try await client.listBuckets()
        } else {
            try await client.headBucket()
        }
    }

    func fetchBuckets(_ profile: S3Profile, credentials: S3Credentials) async throws -> [S3BucketSummary] {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let client = S3Client(
            profile: profile,
            credentials: credentials,
            session: session,
            retryPolicy: .none
        )
        return try await client.listBuckets()
    }

    func makeClient(for profile: S3Profile) throws -> S3Client {
        guard let creds = credentials(for: profile) else {
            throw S3Error.authenticationFailed("Missing Keychain credentials for \(profile.displayName).")
        }
        return S3Client(profile: profile, credentials: creds)
    }

    func openVersionHistory(for profile: S3Profile, bucketOverride: String? = nil, prefix: String = "") {
        selectedDestination = .bucket(profile.id)
        versionHistoryRequest = VersionHistoryRequest(
            profileID: profile.id,
            bucketOverride: bucketOverride,
            initialPrefix: prefix
        )
    }

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == S3FinderConstants.urlScheme,
              url.host?.lowercased() == "versions",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return
        }
        let query = Dictionary(
            (components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { first, _ in first }
        )
        guard let domainID = query["domain"], !domainID.isEmpty else { return }
        let fullKey = query["key"] ?? ""
        let rawBucket = query["bucket"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        Task {
            if profiles.isEmpty {
                await reload()
            }
            guard let profile = profiles.first(where: { $0.domainIdentifier == domainID }) else { return }

            let effectiveOverride: String?
            if profile.isMultiBucket {
                // Multi-bucket profiles require a strictly validated bucket name (blocks SSRF / host injection).
                guard let candidate = rawBucket, S3Profile.isValidBucketName(candidate) else { return }
                effectiveOverride = candidate
            } else {
                // Single-bucket profiles ignore external `bucket` overrides to preserve bucket & rootPrefix isolation.
                effectiveOverride = nil
            }

            let scoped = effectiveOverride.map { profile.scopedToBucket($0) } ?? profile
            let relative = scoped.relativeKey(fromFullS3Key: fullKey) ?? fullKey
            openVersionHistory(for: profile, bucketOverride: effectiveOverride, prefix: relative)
        }
    }
}
