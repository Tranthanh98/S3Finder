import AppKit
import S3FinderCore
import SwiftUI

struct VersionHistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let profile: S3Profile
    let initialPrefix: String

    @State private var prefixQuery: String
    @State private var versioningStatus: S3BucketVersioningStatus = .unknown
    @State private var versions: [S3ObjectVersion] = []
    @State private var isLoading = false
    @State private var statusBanner: StatusBanner?
    @State private var pendingPermanentDelete: S3ObjectVersion?

    enum StatusBanner {
        case info(String)
        case error(String)
    }

    init(profile: S3Profile, initialPrefix: String = "") {
        self.profile = profile
        self.initialPrefix = initialPrefix
        self._prefixQuery = State(initialValue: initialPrefix)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            searchBar
            if let statusBanner {
                bannerView(statusBanner)
            }
            Divider()
            content
        }
        .frame(minWidth: 720, minHeight: 500)
        .task {
            await loadVersions()
        }
        .confirmationDialog(
            "Permanently delete this version?",
            isPresented: Binding(
                get: { pendingPermanentDelete != nil },
                set: { if !$0 { pendingPermanentDelete = nil } }
            ),
            presenting: pendingPermanentDelete
        ) { target in
            Button("Delete Permanently", role: .destructive) {
                Task { await permanentlyDelete(target) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("Version \(target.versionId ?? "null") of “\(displayKey(target.key))” will be permanently removed from \(profile.bucket) and cannot be recovered.")
        }
    }

    // MARK: - Subviews

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("Version History — \(profile.displayName)")
                        .font(.headline)
                    versioningBadge
                }
                Text("\(profile.provider.displayName) · \(profile.bucket)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var versioningBadge: some View {
        let (label, color): (String, Color) = switch versioningStatus {
        case .enabled: ("Versioning Enabled", .green)
        case .suspended: ("Versioning Suspended", .orange)
        case .disabled: ("Versioning Off", .secondary)
        case .unknown: ("Checking…", .secondary)
        }
        return Text(label)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            TextField("Filter by key prefix (e.g. docs/report.pdf)", text: $prefixQuery)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    Task { await loadVersions() }
                }
            Button("Load", systemImage: "arrow.clockwise") {
                Task { await loadVersions() }
            }
            .disabled(isLoading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func bannerView(_ banner: StatusBanner) -> some View {
        switch banner {
        case .info(let text):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(text)
                    .font(.caption)
                Spacer()
                Button("Dismiss", systemImage: "xmark") { statusBanner = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.green.opacity(0.1))
        case .error(let text):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                Spacer()
                Button("Dismiss", systemImage: "xmark") { statusBanner = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.red.opacity(0.1))
        }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && versions.isEmpty {
            ProgressView("Loading versions…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if versions.isEmpty {
            ContentUnavailableView(
                "No versions found",
                systemImage: "clock.arrow.circlepath",
                description: Text("No object versions or delete markers matched this filter.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(versions) { version in
                    VersionRow(
                        displayKey: displayKey(version.key),
                        version: version,
                        isReadOnly: profile.isReadOnly,
                        onRestore: { Task { await restore(version) } },
                        onDownload: { Task { await downloadCopy(version) } },
                        onRestoreGlacier: { Task { await requestGlacierRestore(version) } },
                        onDeletePermanently: { pendingPermanentDelete = version }
                    )
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: - Actions

    private func displayKey(_ fullKey: String) -> String {
        profile.relativeKey(fromFullS3Key: fullKey) ?? fullKey
    }

    private func loadVersions() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let client = try model.makeClient(for: profile)
            async let statusTask = (try? await client.getBucketVersioning()) ?? .unknown
            let trimmed = prefixQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let fullPrefix = profile.fullS3Key(forRelativeKey: trimmed)
            let page = try await client.listObjectVersions(prefix: fullPrefix, maxKeys: 200)
            versioningStatus = await statusTask
            versions = page.versions
                .filter { !$0.key.hasSuffix("/") }
                .sorted { lhs, rhs in
                    if lhs.key != rhs.key { return lhs.key < rhs.key }
                    if lhs.isLatest != rhs.isLatest { return lhs.isLatest }
                    return (lhs.lastModified ?? .distantPast) > (rhs.lastModified ?? .distantPast)
                }
        } catch {
            statusBanner = .error(error.localizedDescription)
        }
    }

    private func restore(_ version: S3ObjectVersion) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let client = try model.makeClient(for: profile)
            if version.isDeleteMarker {
                // Deleting the Delete Marker undeletes the object so the prior version becomes latest.
                guard let versionId = version.versionId else {
                    throw S3Error.invalidConfiguration("Delete marker is missing a VersionId.")
                }
                try await client.deleteObject(key: version.key, versionId: versionId)
                statusBanner = .info("Undeleted “\(displayKey(version.key))” by removing its delete marker.")
            } else {
                guard let versionId = version.versionId else {
                    throw S3Error.invalidConfiguration("Version is missing a VersionId.")
                }
                _ = try await client.restoreObjectVersion(key: version.key, versionId: versionId)
                statusBanner = .info("Restored version \(shortVersionID(versionId)) of “\(displayKey(version.key))” as latest.")
            }
            if model.isMounted(profile) {
                await model.forceRefresh(profile)
            }
            await loadVersions()
        } catch {
            statusBanner = .error(error.localizedDescription)
        }
    }

    private func downloadCopy(_ version: S3ObjectVersion) async {
        let panel = NSSavePanel()
        let filename = (displayKey(version.key) as NSString).lastPathComponent
        panel.nameFieldStringValue = filename.isEmpty ? "downloaded-version" : filename
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        isLoading = true
        defer { isLoading = false }
        do {
            let client = try model.makeClient(for: profile)
            _ = try await client.downloadObject(key: version.key, versionId: version.versionId, to: destination)
            statusBanner = .info("Saved copy to “\(destination.lastPathComponent)”.")
        } catch {
            statusBanner = .error(error.localizedDescription)
        }
    }

    private func requestGlacierRestore(_ version: S3ObjectVersion) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let client = try model.makeClient(for: profile)
            try await client.restoreArchivedObject(key: version.key, versionId: version.versionId, days: 7, tier: .standard)
            statusBanner = .info("Requested Glacier restore (7 days, Standard tier) for “\(displayKey(version.key))”.")
        } catch {
            statusBanner = .error(error.localizedDescription)
        }
    }

    private func permanentlyDelete(_ version: S3ObjectVersion) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let client = try model.makeClient(for: profile)
            try await client.deleteObject(key: version.key, versionId: version.versionId)
            statusBanner = .info("Permanently deleted version \(shortVersionID(version.versionId)) of “\(displayKey(version.key))”.")
            if model.isMounted(profile) {
                await model.forceRefresh(profile)
            }
            await loadVersions()
        } catch {
            statusBanner = .error(error.localizedDescription)
        }
    }

    private func shortVersionID(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "null" }
        return id.count > 12 ? String(id.prefix(12)) + "…" : id
    }
}

private struct VersionRow: View {
    let displayKey: String
    let version: S3ObjectVersion
    let isReadOnly: Bool
    let onRestore: () -> Void
    let onDownload: () -> Void
    let onRestoreGlacier: () -> Void
    let onDeletePermanently: () -> Void

    var body: some View {
        let isArchived = S3StorageClass.isArchived(version.storageClass)

        HStack(spacing: 10) {
            Image(systemName: version.isDeleteMarker ? "trash.circle.fill" : (isArchived ? "snowflake.circle.fill" : "doc.circle"))
                .foregroundStyle(version.isDeleteMarker ? .red : (isArchived ? .cyan : (version.isLatest ? .green : .secondary)))
                .font(.title3)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayKey)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if version.isDeleteMarker {
                        badge("Deleted", color: .red)
                    } else if version.isLatest {
                        badge("Latest", color: .green)
                    }
                    if isArchived {
                        badge(S3StorageClass.displayName(for: version.storageClass), color: .cyan)
                    }
                }

                HStack(spacing: 8) {
                    if let modified = version.lastModified {
                        Text(modified.formatted(date: .abbreviated, time: .shortened))
                    }
                    if !version.isDeleteMarker {
                        Text("·")
                        Text(ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
                            .monospacedDigit()
                    }
                    if let vid = version.versionId {
                        Text("·")
                        Text("v: \(vid.prefix(14))")
                            .monospaced()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                if version.isDeleteMarker {
                    Button("Undelete", action: onRestore)
                        .controlSize(.small)
                        .disabled(isReadOnly || version.versionId == nil)
                } else {
                    if isArchived {
                        Button("Request Restore", action: onRestoreGlacier)
                            .controlSize(.small)
                            .disabled(isReadOnly)
                    }
                    Button("Download…", action: onDownload)
                        .controlSize(.small)
                    if !version.isLatest {
                        Button("Restore", action: onRestore)
                            .controlSize(.small)
                            .disabled(isReadOnly || version.versionId == nil)
                    }
                }

                Button("Delete Permanently", systemImage: "trash", action: onDeletePermanently)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                    .disabled(isReadOnly)
                    .help("Permanently delete this version")
            }
        }
        .padding(.vertical, 4)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}
