import Foundation
import Security

public protocol CredentialsStore: Sendable {
    func save(_ credentials: S3Credentials, for profileID: UUID) throws
    func load(for profileID: UUID) throws -> S3Credentials?
    func delete(for profileID: UUID) throws
}

public enum KeychainError: Error, LocalizedError, Sendable {
    case unhandledStatus(OSStatus)
    case encodingFailed
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .unhandledStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))"
        case .encodingFailed:
            return "Failed to encode credentials."
        case .decodingFailed:
            return "Failed to decode credentials from Keychain."
        }
    }
}

public struct KeychainCredentialsStore: CredentialsStore {
    public let service: String
    public let accessGroup: String?

    public init(
        service: String = S3FinderConstants.keychainService,
        accessGroup: String? = AppGroupPaths.resolveKeychainAccessGroup()
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func save(_ credentials: S3Credentials, for profileID: UUID) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(credentials)
        } catch {
            throw KeychainError.encodingFailed
        }

        // Delete existing entry first so updating attributes/group never collides.
        try delete(for: profileID)

        var query = baseQuery(for: profileID)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    public func load(for profileID: UUID) throws -> S3Credentials? {
        var query = baseQuery(for: profileID)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
        guard let data = result as? Data else {
            throw KeychainError.decodingFailed
        }
        do {
            return try JSONDecoder().decode(S3Credentials.self, from: data)
        } catch {
            throw KeychainError.decodingFailed
        }
    }

    public func delete(for profileID: UUID) throws {
        let query = baseQuery(for: profileID)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    private func baseQuery(for profileID: UUID) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString,
            kSecUseDataProtectionKeychain as String: true
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}

public final class InMemoryCredentialsStore: CredentialsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: S3Credentials] = [:]

    public init() {}

    public func save(_ credentials: S3Credentials, for profileID: UUID) throws {
        lock.withLock { storage[profileID] = credentials }
    }

    public func load(for profileID: UUID) throws -> S3Credentials? {
        lock.withLock { storage[profileID] }
    }

    public func delete(for profileID: UUID) throws {
        _ = lock.withLock { storage.removeValue(forKey: profileID) }
    }
}
