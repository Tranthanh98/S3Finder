import AppKit
import Foundation
import Observation
import S3FinderCore

@Observable
final class AppModel {
    var profiles: [S3Profile] = []
    var mountedIDs: Set<String> = []
    var errorMessage: String?

    private let profileStore = ProfileStore()
    private let credentialsStore = KeychainCredentialsStore()
    private let domains = DomainController()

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
        try credentialsStore.save(credentials, for: profile.id)
        profiles = try profileStore.upsert(profile)
        if isNew && profile.isEnabled {
            try? await domains.mount(profile)
        } else if isMounted(profile) {
            try await domains.remount(profile)
        }
        mountedIDs = await domains.mountedDomainIdentifiers()
    }

    func delete(_ profile: S3Profile) async {
        do {
            if isMounted(profile) { try await domains.unmount(profile) }
            try credentialsStore.delete(for: profile.id)
            profiles = try profileStore.delete(profileID: profile.id)
            try? FileManager.default.removeItem(at: profileStore.paths.databaseURL(forDomainID: profile.domainIdentifier))
        } catch {
            errorMessage = error.localizedDescription
        }
        mountedIDs = await domains.mountedDomainIdentifiers()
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
        try await client.headBucket()
    }
}
