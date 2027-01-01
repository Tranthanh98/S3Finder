import Foundation

/// Exponential backoff retry policy for transient S3 / network failures.
public struct RetryPolicy: Sendable, Equatable {
    public let maxAttempts: Int
    public let baseDelay: TimeInterval
    public let maxDelay: TimeInterval
    public let jitterRatio: Double

    public static let `default` = RetryPolicy(maxAttempts: 4, baseDelay: 0.4, maxDelay: 8.0, jitterRatio: 0.25)
    public static let none = RetryPolicy(maxAttempts: 1, baseDelay: 0, maxDelay: 0, jitterRatio: 0)

    public init(
        maxAttempts: Int = 4,
        baseDelay: TimeInterval = 0.4,
        maxDelay: TimeInterval = 8.0,
        jitterRatio: Double = 0.25
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelay = max(0, baseDelay)
        self.maxDelay = max(0, maxDelay)
        self.jitterRatio = min(max(0, jitterRatio), 1)
    }

    /// Returns `true` for transient errors (network blips, 408, 429, 5xx, SlowDown).
    public static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let s3 = error as? S3Error else { return false }
        switch s3 {
        case .networkError:
            return true
        case .httpError(let statusCode, let code, _):
            // 501 NotImplemented is permanent (e.g. Cloudflare R2 GET ?versions) — never retry.
            if statusCode == 501 {
                return false
            }
            if statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode) {
                return true
            }
            if let code, ["SlowDown", "RequestTimeout", "ServiceUnavailable", "InternalError"].contains(code) {
                return true
            }
            return false
        default:
            return false
        }
    }

    /// Delay before retry `attempt` (1-indexed: 1 = after first failure).
    public func delay(forAttempt attempt: Int) -> TimeInterval {
        guard baseDelay > 0 else { return 0 }
        let exp = baseDelay * pow(2.0, Double(max(0, attempt - 1)))
        let capped = min(maxDelay, exp)
        guard jitterRatio > 0 else { return capped }
        let jitter = capped * jitterRatio * Double.random(in: -1.0...1.0)
        return max(0, capped + jitter)
    }

    public func execute<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                guard attempt < maxAttempts, Self.isRetryable(error) else {
                    throw error
                }
                let wait = delay(forAttempt: attempt)
                attempt += 1
                if wait > 0 {
                    try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                }
            }
        }
    }
}
