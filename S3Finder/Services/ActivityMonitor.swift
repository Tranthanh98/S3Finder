import CoreFoundation
import Foundation
import Observation
import S3FinderCore

/// Observes the shared App Group `ActivityStore` via Darwin notifications and exposes live transfers
/// and recent errors to SwiftUI views. Uses zero background polling when idle.
@Observable
final class ActivityMonitor {
    private(set) var activeTransfers: [TransferActivity] = []
    private(set) var recentHistory: [TransferActivity] = []
    private(set) var unseenErrorCount: Int = 0

    private let store: ActivityStore?
    private let paths: AppGroupPaths
    private var lastSeenErrorTimestamp: Date = Date()
    private var debounceTask: Task<Void, Never>?
    private var activeTickerTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var isObservingDarwin = false

    init(paths: AppGroupPaths = AppGroupPaths.resolveDefault()) {
        self.paths = paths
        try? paths.ensureDirectoriesExist()
        self.store = try? ActivityStore(url: paths.activityDatabaseURL, postNotifications: false)
        startObserving()
        refresh()
    }

    deinit {
        debounceTask?.cancel()
        activeTickerTask?.cancel()
        if isObservingDarwin {
            let ptr = Unmanaged.passUnretained(self).toOpaque()
            ActivityNotifier.removeObserver(ptr)
        }
    }

    var hasActiveTransfers: Bool {
        !activeTransfers.isEmpty
    }

    var recentErrors: [TransferActivity] {
        recentHistory.filter { $0.state == .failed }
    }

    var totalBytesPerSecond: Double {
        activeTransfers.reduce(0) { $0 + $1.bytesPerSecond }
    }

    func refresh() {
        guard let store else { return }
        // Extension heartbeats active operations every 15s; 120s safely recovers crashed/orphaned tasks.
        let staleCutoff = Date().addingTimeInterval(-120)
        _ = try? store.markStaleInProgress(olderThan: staleCutoff, reason: "Interrupted")

        let active = (try? store.activeActivities(staleCutoff: staleCutoff)) ?? []
        let finished = (try? store.recentFinished(limit: S3FinderConstants.activityHistoryLimit)) ?? []

        activeTransfers = active
        recentHistory = finished
        unseenErrorCount = finished.filter {
            $0.state == .failed && ($0.finishedAt ?? $0.updatedAt) > lastSeenErrorTimestamp
        }.count

        updateActiveTicker()
    }

    func markErrorsSeen() {
        lastSeenErrorTimestamp = Date()
        unseenErrorCount = 0
    }

    func clearHistory() {
        try? store?.clearFinished()
        refresh()
    }

    // MARK: - Darwin Notification Observation

    private func startObserving() {
        guard !isObservingDarwin else { return }
        isObservingDarwin = true
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        ActivityNotifier.addObserver(ptr) { _, observer, _, _, _ in
            guard let observer else { return }
            let monitor = Unmanaged<ActivityMonitor>.fromOpaque(observer).takeUnretainedValue()
            Task { @MainActor in
                monitor.scheduleDebouncedRefresh()
            }
        }
    }

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    /// Runs a lightweight 1-second refresh loop only while transfers are active so speeds/ETAs stay fresh.
    private func updateActiveTicker() {
        if activeTransfers.isEmpty {
            activeTickerTask?.cancel()
            activeTickerTask = nil
            return
        }
        guard activeTickerTask == nil else { return }
        activeTickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                self?.refresh()
            }
        }
    }
}
