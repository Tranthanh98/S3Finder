import CoreFoundation
import Foundation

public enum ActivityKind: String, Codable, CaseIterable, Hashable, Sendable {
    case download
    case upload
    case move
    case delete
    case refresh
    case link
    case conflict
    case restore

    public var displayName: String {
        switch self {
        case .download: "Download"
        case .upload: "Upload"
        case .move: "Move"
        case .delete: "Delete"
        case .refresh: "Refresh"
        case .link: "Copy Link"
        case .conflict: "Conflict Copy"
        case .restore: "Restore Version"
        }
    }

    public var symbolName: String {
        switch self {
        case .download: "arrow.down.circle"
        case .upload: "arrow.up.circle"
        case .move: "arrow.right.circle"
        case .delete: "trash.circle"
        case .refresh: "arrow.clockwise.circle"
        case .link: "link.circle"
        case .conflict: "exclamationmark.2"
        case .restore: "clock.arrow.circlepath"
        }
    }
}

public enum ActivityState: String, Codable, CaseIterable, Hashable, Sendable {
    case inProgress
    case completed
    case failed
    case cancelled
}

public struct TransferActivity: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var domainID: String
    public var bucketName: String
    public var kind: ActivityKind
    public var state: ActivityState
    public var itemName: String
    public var s3Key: String
    public var bytesCompleted: Int64
    public var bytesTotal: Int64
    public var bytesPerSecond: Double
    public var errorMessage: String?
    public var startedAt: Date
    public var updatedAt: Date
    public var finishedAt: Date?

    public init(
        id: String = UUID().uuidString,
        domainID: String,
        bucketName: String,
        kind: ActivityKind,
        state: ActivityState = .inProgress,
        itemName: String,
        s3Key: String,
        bytesCompleted: Int64 = 0,
        bytesTotal: Int64 = 0,
        bytesPerSecond: Double = 0,
        errorMessage: String? = nil,
        startedAt: Date = Date(),
        updatedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.domainID = domainID
        self.bucketName = bucketName
        self.kind = kind
        self.state = state
        self.itemName = itemName
        self.s3Key = s3Key
        self.bytesCompleted = max(0, bytesCompleted)
        self.bytesTotal = max(0, bytesTotal)
        self.bytesPerSecond = max(0, bytesPerSecond)
        self.errorMessage = errorMessage
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
    }

    public var fractionCompleted: Double {
        guard bytesTotal > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(bytesCompleted) / Double(bytesTotal)))
    }

    public var isActive: Bool {
        state == .inProgress
    }
}

/// Lightweight cross-process ping using Darwin notifications so the main app refreshes on activity changes
/// without continuous polling when idle.
public enum ActivityNotifier {
    public static func post() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let name = CFNotificationName(S3FinderConstants.activityDarwinNotificationName as CFString)
        CFNotificationCenterPostNotification(center, name, nil, nil, true)
    }

    public static func addObserver(_ observer: UnsafeRawPointer, callback: @escaping CFNotificationCallback) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            observer,
            callback,
            S3FinderConstants.activityDarwinNotificationName as CFString,
            nil,
            .coalesce
        )
    }

    public static func removeObserver(_ observer: UnsafeRawPointer) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveObserver(
            center,
            observer,
            CFNotificationName(S3FinderConstants.activityDarwinNotificationName as CFString),
            nil
        )
    }
}

/// Shared SQLite WAL store in the App Group container recording live transfers and recent errors
/// across all File Provider extension instances and the main app.
public final class ActivityStore: @unchecked Sendable {
    private let db: SQLiteDatabase
    private let lock = NSLock()
    private let historyLimit: Int
    private let postNotifications: Bool

    public init(
        path: String?,
        historyLimit: Int = S3FinderConstants.activityHistoryLimit,
        postNotifications: Bool = true
    ) throws {
        self.db = try SQLiteDatabase(path: path ?? ":memory:")
        self.historyLimit = max(1, historyLimit)
        self.postNotifications = postNotifications
        try migrate()
    }

    public convenience init(
        url: URL,
        historyLimit: Int = S3FinderConstants.activityHistoryLimit,
        postNotifications: Bool = true
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try self.init(path: url.path, historyLimit: historyLimit, postNotifications: postNotifications)
    }

    private func migrate() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS activities (
                id               TEXT PRIMARY KEY,
                domain_id        TEXT NOT NULL,
                bucket_name      TEXT NOT NULL,
                kind             TEXT NOT NULL,
                state            TEXT NOT NULL,
                item_name        TEXT NOT NULL,
                s3_key           TEXT NOT NULL,
                bytes_completed  INTEGER NOT NULL DEFAULT 0,
                bytes_total      INTEGER NOT NULL DEFAULT 0,
                bytes_per_second REAL NOT NULL DEFAULT 0,
                error_message    TEXT,
                started_at       REAL NOT NULL,
                updated_at       REAL NOT NULL,
                finished_at      REAL
            )
            """)
        try db.execute("CREATE INDEX IF NOT EXISTS idx_activities_state_updated ON activities(state, updated_at DESC)")
        try db.execute("CREATE INDEX IF NOT EXISTS idx_activities_started ON activities(started_at DESC)")
    }

    // MARK: - Writes

    public func upsert(_ activity: TransferActivity) throws {
        try lock.withLock {
            try db.execute("""
                INSERT INTO activities(
                    id, domain_id, bucket_name, kind, state, item_name, s3_key,
                    bytes_completed, bytes_total, bytes_per_second, error_message,
                    started_at, updated_at, finished_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    domain_id = excluded.domain_id,
                    bucket_name = excluded.bucket_name,
                    kind = excluded.kind,
                    state = excluded.state,
                    item_name = excluded.item_name,
                    s3_key = excluded.s3_key,
                    bytes_completed = excluded.bytes_completed,
                    bytes_total = excluded.bytes_total,
                    bytes_per_second = excluded.bytes_per_second,
                    error_message = excluded.error_message,
                    updated_at = excluded.updated_at,
                    finished_at = excluded.finished_at
                """,
                [
                    .text(activity.id),
                    .text(activity.domainID),
                    .text(activity.bucketName),
                    .text(activity.kind.rawValue),
                    .text(activity.state.rawValue),
                    .text(activity.itemName),
                    .text(activity.s3Key),
                    .int(activity.bytesCompleted),
                    .int(activity.bytesTotal),
                    .double(activity.bytesPerSecond),
                    SQLiteValue(activity.errorMessage),
                    .double(activity.startedAt.timeIntervalSince1970),
                    .double(activity.updatedAt.timeIntervalSince1970),
                    SQLiteValue(activity.finishedAt?.timeIntervalSince1970)
                ]
            )
            if activity.state != .inProgress {
                try pruneFinishedLocked()
            }
        }
        if postNotifications {
            ActivityNotifier.post()
        }
    }

    public func updateProgress(
        id: String,
        bytesCompleted: Int64,
        bytesTotal: Int64,
        bytesPerSecond: Double,
        at date: Date = Date()
    ) throws {
        try lock.withLock {
            try db.execute("""
                UPDATE activities
                SET bytes_completed = ?, bytes_total = ?, bytes_per_second = ?, updated_at = ?
                WHERE id = ? AND state = 'inProgress'
                """,
                [
                    .int(max(0, bytesCompleted)),
                    .int(max(0, bytesTotal)),
                    .double(max(0, bytesPerSecond)),
                    .double(date.timeIntervalSince1970),
                    .text(id)
                ]
            )
        }
        if postNotifications {
            ActivityNotifier.post()
        }
    }

    /// Heartbeat that refreshes `updated_at` for long-running in-progress operations without posting UI noise.
    public func touch(id: String, at date: Date = Date()) throws {
        try lock.withLock {
            try db.execute("""
                UPDATE activities
                SET updated_at = ?
                WHERE id = ? AND state = 'inProgress'
                """,
                [.double(date.timeIntervalSince1970), .text(id)]
            )
        }
    }

    public func finish(
        id: String,
        state: ActivityState,
        bytesCompleted: Int64? = nil,
        bytesTotal: Int64? = nil,
        errorMessage: String? = nil,
        at date: Date = Date()
    ) throws {
        try lock.withLock {
            let ts = date.timeIntervalSince1970
            try db.execute("""
                UPDATE activities
                SET state = ?,
                    bytes_completed = COALESCE(?, bytes_completed),
                    bytes_total = COALESCE(?, bytes_total),
                    bytes_per_second = 0,
                    error_message = ?,
                    updated_at = ?,
                    finished_at = ?
                WHERE id = ?
                """,
                [
                    .text(state.rawValue),
                    bytesCompleted.map { .int(max(0, $0)) } ?? .null,
                    bytesTotal.map { .int(max(0, $0)) } ?? .null,
                    SQLiteValue(errorMessage),
                    .double(ts),
                    .double(ts),
                    .text(id)
                ]
            )
            try pruneFinishedLocked()
        }
        if postNotifications {
            ActivityNotifier.post()
        }
    }

    /// Marks stale `inProgress` rows (e.g. left behind after an extension restart/crash) as cancelled.
    @discardableResult
    public func markStaleInProgress(
        forDomainID domainID: String? = nil,
        olderThan cutoff: Date,
        reason: String = "Interrupted"
    ) throws -> Int {
        let changed: Int = try lock.withLock {
            let now = Date().timeIntervalSince1970
            if let domainID {
                try db.execute("""
                    UPDATE activities
                    SET state = 'cancelled', bytes_per_second = 0, error_message = ?, updated_at = ?, finished_at = ?
                    WHERE state = 'inProgress' AND domain_id = ? AND updated_at < ?
                    """,
                    [.text(reason), .double(now), .double(now), .text(domainID), .double(cutoff.timeIntervalSince1970)]
                )
            } else {
                try db.execute("""
                    UPDATE activities
                    SET state = 'cancelled', bytes_per_second = 0, error_message = ?, updated_at = ?, finished_at = ?
                    WHERE state = 'inProgress' AND updated_at < ?
                    """,
                    [.text(reason), .double(now), .double(now), .double(cutoff.timeIntervalSince1970)]
                )
            }
            return db.changesCount
        }
        if changed > 0 && postNotifications {
            ActivityNotifier.post()
        }
        return changed
    }

    public func clearFinished() throws {
        try lock.withLock {
            try db.execute("DELETE FROM activities WHERE state != 'inProgress'")
        }
        if postNotifications {
            ActivityNotifier.post()
        }
    }

    public func deleteAll(forDomainID domainID: String) throws {
        try lock.withLock {
            try db.execute("DELETE FROM activities WHERE domain_id = ?", [.text(domainID)])
        }
        if postNotifications {
            ActivityNotifier.post()
        }
    }

    // MARK: - Reads

    public func activeActivities(staleCutoff: Date? = nil) throws -> [TransferActivity] {
        try lock.withLock {
            if let staleCutoff {
                return try db.query("""
                    SELECT \(Self.columns) FROM activities
                    WHERE state = 'inProgress' AND updated_at >= ?
                    ORDER BY started_at DESC
                    """,
                    [.double(staleCutoff.timeIntervalSince1970)],
                    map: Self.rowToActivity
                )
            }
            return try db.query("""
                SELECT \(Self.columns) FROM activities
                WHERE state = 'inProgress'
                ORDER BY started_at DESC
                """,
                map: Self.rowToActivity
            )
        }
    }

    public func recentFinished(limit: Int = S3FinderConstants.activityHistoryLimit) throws -> [TransferActivity] {
        try lock.withLock {
            try db.query("""
                SELECT \(Self.columns) FROM activities
                WHERE state != 'inProgress'
                ORDER BY COALESCE(finished_at, updated_at) DESC
                LIMIT ?
                """,
                [.int(Int64(max(1, limit)))],
                map: Self.rowToActivity
            )
        }
    }

    public func allRecent(limit: Int = S3FinderConstants.activityHistoryLimit) throws -> [TransferActivity] {
        try lock.withLock {
            try db.query("""
                SELECT \(Self.columns) FROM activities
                ORDER BY CASE WHEN state = 'inProgress' THEN 0 ELSE 1 END,
                         COALESCE(finished_at, updated_at) DESC
                LIMIT ?
                """,
                [.int(Int64(max(1, limit)))],
                map: Self.rowToActivity
            )
        }
    }

    // MARK: - Helpers

    private func pruneFinishedLocked() throws {
        try db.execute("""
            DELETE FROM activities
            WHERE state != 'inProgress'
              AND id NOT IN (
                  SELECT id FROM activities
                  WHERE state != 'inProgress'
                  ORDER BY COALESCE(finished_at, updated_at) DESC
                  LIMIT ?
              )
            """,
            [.int(Int64(historyLimit))]
        )
    }

    private static let columns = """
        id, domain_id, bucket_name, kind, state, item_name, s3_key,
        bytes_completed, bytes_total, bytes_per_second, error_message,
        started_at, updated_at, finished_at
        """

    private static func rowToActivity(_ row: SQLiteRow) -> TransferActivity {
        TransferActivity(
            id: row.text(0),
            domainID: row.text(1),
            bucketName: row.text(2),
            kind: ActivityKind(rawValue: row.text(3)) ?? .download,
            state: ActivityState(rawValue: row.text(4)) ?? .completed,
            itemName: row.text(5),
            s3Key: row.text(6),
            bytesCompleted: row.int(7),
            bytesTotal: row.int(8),
            bytesPerSecond: row.double(9),
            errorMessage: row.optionalText(10),
            startedAt: Date(timeIntervalSince1970: row.double(11)),
            updatedAt: Date(timeIntervalSince1970: row.double(12)),
            finishedAt: row.optionalDouble(13).map { Date(timeIntervalSince1970: $0) }
        )
    }
}
