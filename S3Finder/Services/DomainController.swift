import FileProvider
import Foundation
import S3FinderCore

/// Thin wrapper over `NSFileProviderManager` — one domain per profile (domain id == profile UUID).
struct DomainController {
    private func domain(for profile: S3Profile) -> NSFileProviderDomain {
        NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: profile.domainIdentifier),
            displayName: profile.displayName
        )
    }

    func mountedDomainIdentifiers() async -> Set<String> {
        guard let domains = try? await NSFileProviderManager.domains() else { return [] }
        return Set(domains.map { $0.identifier.rawValue })
    }

    func mount(_ profile: S3Profile) async throws {
        try await NSFileProviderManager.add(domain(for: profile))
    }

    func unmount(_ profile: S3Profile) async throws {
        try await NSFileProviderManager.remove(domain(for: profile))
    }

    /// Re-registers the domain so a renamed display name shows up in Finder's sidebar.
    func remount(_ profile: S3Profile) async throws {
        try? await unmount(profile)
        try await mount(profile)
    }

    func signalRefresh(_ profile: S3Profile) async throws {
        guard let manager = NSFileProviderManager(for: domain(for: profile)) else { return }
        try await manager.signalEnumerator(for: .workingSet)
    }

    func userVisibleRootURL(for profile: S3Profile) async throws -> URL? {
        guard let manager = NSFileProviderManager(for: domain(for: profile)) else { return nil }
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }
}
