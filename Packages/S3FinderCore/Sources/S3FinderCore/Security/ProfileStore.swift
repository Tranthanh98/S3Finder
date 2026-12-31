import Foundation

public struct ProfileStore: Sendable {
    public let paths: AppGroupPaths

    public init(paths: AppGroupPaths = .resolveDefault()) {
        self.paths = paths
    }

    public func loadProfiles() throws -> [S3Profile] {
        let url = paths.profilesFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([S3Profile].self, from: data)
    }

    public func saveProfiles(_ profiles: [S3Profile]) throws {
        try paths.ensureDirectoriesExist()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(profiles)
        try data.write(to: paths.profilesFileURL, options: .atomic)
    }

    public func profile(forDomainID domainID: String) throws -> S3Profile? {
        guard let uuid = UUID(uuidString: domainID) else { return nil }
        return try loadProfiles().first(where: { $0.id == uuid })
    }

    public func upsert(_ profile: S3Profile) throws -> [S3Profile] {
        var profiles = try loadProfiles()
        var updated = profile
        updated.updatedAt = Date()
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = updated
        } else {
            profiles.append(updated)
        }
        try saveProfiles(profiles)
        return profiles
    }

    public func delete(profileID: UUID) throws -> [S3Profile] {
        var profiles = try loadProfiles()
        profiles.removeAll { $0.id == profileID }
        try saveProfiles(profiles)
        // Clean up per-domain SQLite files if present.
        let dbURL = paths.databaseURL(forDomainID: profileID.uuidString)
        for suffix in ["", "-wal", "-shm"] {
            let fileURL = URL(fileURLWithPath: dbURL.path + suffix)
            try? FileManager.default.removeItem(at: fileURL)
        }
        return profiles
    }
}
