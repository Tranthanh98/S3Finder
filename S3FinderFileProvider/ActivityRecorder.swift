import Foundation
import S3FinderCore

/// Records File Provider operations into the shared App Group `ActivityStore` with throttled progress updates.
/// All writes are best-effort so logging never breaks actual file synchronization.
final class ActivityRecorder: @unchecked Sendable {
    private let store: ActivityStore?
    private let domainID: String
    private let bucketName: String
    private let provider: S3Provider

    init(store: ActivityStore?, profile: S3Profile) {
        self.store = store
        self.domainID = profile.domainIdentifier
        self.bucketName = profile.displayName
        self.provider = profile.provider
        // Recover any orphaned transfers from a prior extension process crash/termination.
        _ = try? store?.markStaleInProgress(
            forDomainID: profile.domainIdentifier,
            olderThan: Date().addingTimeInterval(-15)
        )
    }

    /// Tracks an async operation with optional `Progress` observation and throttled SQLite updates (every 400ms).
    func track<T>(
        kind: ActivityKind,
        itemName: String,
        s3Key: String,
        totalBytes: Int64 = 0,
        progress: Progress? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        guard let store else { return try await operation() }

        let id = UUID().uuidString
        let now = Date()
        let initial = TransferActivity(
            id: id,
            domainID: domainID,
            bucketName: bucketName,
            kind: kind,
            state: .inProgress,
            itemName: itemName,
            s3Key: s3Key,
            bytesCompleted: 0,
            bytesTotal: max(0, totalBytes),
            startedAt: now,
            updatedAt: now
        )
        try? store.upsert(initial)

        let tracker = progress.map { ProgressTracker(store: store, activityID: id, knownTotalBytes: totalBytes, progress: $0) }
        // Periodic heartbeat keeps long-running moves, deletes, and slow multipart uploads alive
        // so the main app's stale-transfer sweep never misclassifies them as interrupted.
        let heartbeat = Task.detached(priority: .utility) { [store] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if Task.isCancelled { break }
                try? store.touch(id: id)
            }
        }
        defer {
            heartbeat.cancel()
            tracker?.stop()
        }

        do {
            let result = try await operation()
            heartbeat.cancel()
            tracker?.stop()
            let finalTotal = max(totalBytes, tracker?.latestTotalBytes ?? 0)
            try? store.finish(
                id: id,
                state: .completed,
                bytesCompleted: finalTotal,
                bytesTotal: finalTotal
            )
            return result
        } catch {
            heartbeat.cancel()
            tracker?.stop()
            if isCancellation(error) {
                try? store.finish(id: id, state: .cancelled, errorMessage: "Cancelled")
            } else {
                try? store.finish(id: id, state: .failed, errorMessage: formatError(error))
            }
            throw error
        }
    }

    func recordCompleted(kind: ActivityKind, itemName: String, s3Key: String, detail: String? = nil) {
        guard let store else { return }
        let now = Date()
        try? store.upsert(TransferActivity(
            domainID: domainID,
            bucketName: bucketName,
            kind: kind,
            state: .completed,
            itemName: itemName,
            s3Key: s3Key,
            errorMessage: detail,
            startedAt: now,
            updatedAt: now,
            finishedAt: now
        ))
    }

    func recordFailure(kind: ActivityKind, itemName: String, s3Key: String, error: Error) {
        guard let store, !isCancellation(error) else { return }
        let now = Date()
        try? store.upsert(TransferActivity(
            domainID: domainID,
            bucketName: bucketName,
            kind: kind,
            state: .failed,
            itemName: itemName,
            s3Key: s3Key,
            errorMessage: formatError(error),
            startedAt: now,
            updatedAt: now,
            finishedAt: now
        ))
    }

    // MARK: - Helpers

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case S3Error.cancelled = error { return true }
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError
    }

    private func formatError(_ error: Error) -> String {
        var text = error.localizedDescription
        if let s3Error = error as? S3Error, let hint = provider.troubleshootingHint(for: s3Error) {
            text += " — " + hint
        }
        return text
    }
}

/// Observes a `Progress` instance and throttles rate-smoothed updates into `ActivityStore`.
private final class ProgressTracker: @unchecked Sendable {
    private let store: ActivityStore
    private let activityID: String
    private let knownTotalBytes: Int64
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?
    private var lastWriteTime: Date = .distantPast
    private var lastSampleTime: Date = Date()
    private var lastSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0
    private var _latestTotalBytes: Int64

    var latestTotalBytes: Int64 {
        lock.withLock { _latestTotalBytes }
    }

    init(store: ActivityStore, activityID: String, knownTotalBytes: Int64, progress: Progress) {
        self.store = store
        self.activityID = activityID
        self.knownTotalBytes = knownTotalBytes
        self._latestTotalBytes = max(0, knownTotalBytes)
        self.observation = progress.observe(\.completedUnitCount, options: [.new]) { [weak self] prog, _ in
            self?.handleProgress(prog)
        }
    }

    func stop() {
        lock.withLock {
            observation?.invalidate()
            observation = nil
        }
    }

    private func handleProgress(_ progress: Progress) {
        let now = Date()
        let fraction = min(1.0, max(0.0, progress.fractionCompleted))

        let totalBytes: Int64
        let completedBytes: Int64
        if knownTotalBytes > 0 {
            totalBytes = knownTotalBytes
            completedBytes = Int64(Double(knownTotalBytes) * fraction)
        } else if progress.totalUnitCount > 100 {
            totalBytes = progress.totalUnitCount
            completedBytes = min(progress.completedUnitCount, totalBytes)
        } else {
            totalBytes = 0
            completedBytes = 0
        }

        let update: (Int64, Int64, Double)? = lock.withLock {
            _latestTotalBytes = max(_latestTotalBytes, totalBytes)
            let elapsedSinceWrite = now.timeIntervalSince(lastWriteTime)
            guard elapsedSinceWrite >= 0.4 else { return nil }

            let dt = now.timeIntervalSince(lastSampleTime)
            if dt > 0.05 && completedBytes >= lastSampleBytes {
                let instant = Double(completedBytes - lastSampleBytes) / dt
                smoothedSpeed = smoothedSpeed == 0 ? instant : (smoothedSpeed * 0.6 + instant * 0.4)
                lastSampleBytes = completedBytes
                lastSampleTime = now
            }
            lastWriteTime = now
            return (completedBytes, totalBytes, smoothedSpeed)
        }

        if let (done, total, speed) = update {
            try? store.updateProgress(
                id: activityID,
                bytesCompleted: done,
                bytesTotal: total,
                bytesPerSecond: speed,
                at: now
            )
        }
    }
}
