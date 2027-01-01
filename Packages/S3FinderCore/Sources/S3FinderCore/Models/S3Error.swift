import Foundation

public enum S3Error: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case authenticationFailed(String)
    case accessDenied(String)
    case notFound(String)
    case conflict(String)
    case archivedObject(storageClass: String, restoreInProgress: Bool)
    case networkError(String)
    case httpError(statusCode: Int, code: String?, message: String?)
    case xmlParseError(String)
    case fileIOError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg):
            return "Invalid S3 configuration: \(msg)"
        case .authenticationFailed(let msg):
            return "Authentication failed: \(msg)"
        case .accessDenied(let msg):
            return "Access denied: \(msg)"
        case .notFound(let msg):
            return "Object or bucket not found: \(msg)"
        case .conflict(let msg):
            return "Conflict: \(msg)"
        case .archivedObject(let storageClass, let restoreInProgress):
            if restoreInProgress {
                return "Object is archived (\(storageClass)) and a restore is currently in progress. Try opening again once restore finishes."
            }
            return "Object is archived in \(storageClass) storage and must be restored before it can be opened."
        case .networkError(let msg):
            return "Network error: \(msg)"
        case .httpError(let statusCode, let code, let message):
            let details = [code, message].compactMap { $0 }.joined(separator: ": ")
            return details.isEmpty ? "HTTP error \(statusCode)" : "HTTP \(statusCode) (\(details))"
        case .xmlParseError(let msg):
            return "Failed to parse S3 XML response: \(msg)"
        case .fileIOError(let msg):
            return "File I/O error: \(msg)"
        case .cancelled:
            return "Operation was cancelled."
        }
    }
}
