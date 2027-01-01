import AppKit
import S3FinderCore
import SwiftUI

struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @Environment(ActivityMonitor.self) private var activity

    @State private var filter: Filter = .all
    @State private var selectedDomainID: String = "all"

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case active = "Active"
        case errors = "Errors"

        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()
            contentList
        }
        .navigationTitle("Activity")
        .toolbar {
            ToolbarItemGroup {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    activity.refresh()
                }
                Button("Clear History", systemImage: "trash") {
                    activity.clearHistory()
                }
                .disabled(activity.recentHistory.isEmpty)
            }
        }
        .onAppear {
            activity.refresh()
            activity.markErrorsSeen()
        }
        .onChange(of: activity.unseenErrorCount) { _, newValue in
            if newValue > 0 {
                activity.markErrorsSeen()
            }
        }
    }

    // MARK: - Filter Bar

    private var filterBar: some View {
        HStack(spacing: 10) {
            Picker("Filter", selection: $filter) {
                ForEach(Filter.allCases) { item in
                    Text(label(for: item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer(minLength: 8)

            if !model.profiles.isEmpty {
                Picker("Bucket", selection: $selectedDomainID) {
                    Text("All buckets").tag("all")
                    ForEach(model.profiles) { profile in
                        Text(profile.displayName).tag(profile.domainIdentifier)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func label(for filter: Filter) -> String {
        switch filter {
        case .all:
            return "All"
        case .active:
            let count = filteredActive.count
            return count > 0 ? "Active (\(count))" : "Active"
        case .errors:
            let count = filteredErrors.count
            return count > 0 ? "Errors (\(count))" : "Errors"
        }
    }

    // MARK: - Filtered Data

    private var filteredActive: [TransferActivity] {
        activity.activeTransfers.filter { matchesBucket($0) }
    }

    private var filteredHistory: [TransferActivity] {
        activity.recentHistory.filter { matchesBucket($0) }
    }

    private var filteredErrors: [TransferActivity] {
        filteredHistory.filter { $0.state == .failed }
    }

    private func matchesBucket(_ item: TransferActivity) -> Bool {
        selectedDomainID == "all" || item.domainID == selectedDomainID
    }

    // MARK: - List Content

    @ViewBuilder
    private var contentList: some View {
        let showActive = (filter == .all || filter == .active) && !filteredActive.isEmpty
        let historyItems: [TransferActivity] = switch filter {
        case .all: filteredHistory
        case .active: []
        case .errors: filteredErrors
        }

        if !showActive && historyItems.isEmpty {
            ContentUnavailableView(
                emptyTitle,
                systemImage: emptySymbol,
                description: Text(emptyDescription)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                if showActive {
                    Section("In Progress") {
                        ForEach(filteredActive) { item in
                            ActiveTransferRow(item: item)
                        }
                    }
                }

                if !historyItems.isEmpty {
                    Section(filter == .errors ? "Recent Errors" : "Recent Activity") {
                        ForEach(historyItems) { item in
                            HistoryActivityRow(item: item)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .all: "No activity yet"
        case .active: "No active transfers"
        case .errors: "No errors"
        }
    }

    private var emptySymbol: String {
        switch filter {
        case .all: "clock.arrow.circlepath"
        case .active: "checkmark.circle"
        case .errors: "checkmark.shield"
        }
    }

    private var emptyDescription: String {
        switch filter {
        case .all: "Uploads, downloads, link copies, and sync errors from Finder will appear here."
        case .active: "All file transfers are currently idle."
        case .errors: "No recent transfer or permission errors were recorded."
        }
    }
}

private struct ActiveTransferRow: View {
    let item: TransferActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: item.kind.symbolName)
                    .foregroundStyle(.blue)
                Text(item.itemName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(item.bucketName)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                Spacer()
                if item.bytesPerSecond > 0 {
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(item.bytesPerSecond), countStyle: .file))/s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if item.bytesTotal > 0 {
                ProgressView(value: item.fractionCompleted)
                HStack {
                    Text(item.s3Key)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text("\(formatBytes(item.bytesCompleted)) / \(formatBytes(item.bytesTotal))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                Text(item.s3Key)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 4)
    }

    private func formatBytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

private struct HistoryActivityRow: View {
    let item: TransferActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(iconColor)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.itemName)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        Text(item.bucketName)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    HStack(spacing: 6) {
                        Text(item.kind.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !item.s3Key.isEmpty {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(item.s3Key)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(item.finishedAt ?? item.updatedAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if item.bytesTotal > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: item.bytesTotal, countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    } else if item.state == .completed, let detail = item.errorMessage, !detail.isEmpty {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if item.state == .failed, let message = item.errorMessage, !message.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Copy Error", systemImage: "doc.on.doc") {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(message, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Copy error message")
                }
                .padding(8)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.vertical, 3)
    }

    private var iconName: String {
        switch item.state {
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        case .completed, .inProgress: item.kind.symbolName
        }
    }

    private var iconColor: Color {
        switch item.state {
        case .failed: .red
        case .cancelled: .orange
        case .completed: item.kind == .conflict ? .orange : .green
        case .inProgress: .blue
        }
    }
}
