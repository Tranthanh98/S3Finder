import AppKit
import S3FinderCore
import SwiftUI

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(LaunchAtLoginController.self) private var launchAtLogin
    @Environment(ActivityMonitor.self) private var activity
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if activity.hasActiveTransfers || activity.unseenErrorCount > 0 {
                activityBanner
                Divider()
            }

            bucketSection
            Divider()
            footer
        }
        .frame(width: 340)
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("S3Finder")
                    .font(.headline)
                Text(statusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                openMainWindow(destination: nil)
            } label: {
                Image(systemName: "macwindow")
            }
            .buttonStyle(.borderless)
            .help("Open S3Finder")
            .accessibilityLabel("Open S3Finder window")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusSummary: String {
        if activity.hasActiveTransfers {
            let count = activity.activeTransfers.count
            let speed = activity.totalBytesPerSecond
            let speedText = speed > 0 ? " · \(formatSpeed(speed))" : ""
            return "\(count) active transfer\(count == 1 ? "" : "s")\(speedText)"
        }
        let mounted = model.profiles.filter { model.isMounted($0) }.count
        if model.profiles.isEmpty { return "No buckets configured" }
        return "\(mounted) of \(model.profiles.count) mounted"
    }

    // MARK: - Live Activity Strip

    private var activityBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !activity.activeTransfers.isEmpty {
                ForEach(activity.activeTransfers.prefix(3)) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: item.kind.symbolName)
                                .foregroundStyle(.blue)
                                .font(.caption)
                            Text(item.itemName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            if item.bytesPerSecond > 0 {
                                Text(formatSpeed(item.bytesPerSecond))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if item.bytesTotal > 0 {
                            ProgressView(value: item.fractionCompleted)
                                .controlSize(.small)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
            }

            if activity.unseenErrorCount > 0 {
                Button {
                    openMainWindow(destination: .activity)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text("\(activity.unseenErrorCount) recent transfer error\(activity.unseenErrorCount == 1 ? "" : "s")")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Text("Inspect")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.4))
    }

    // MARK: - Buckets

    private var bucketSection: some View {
        Group {
            if model.profiles.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.plus")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No buckets yet")
                        .font(.subheadline.weight(.medium))
                    Button("Add Bucket…") {
                        openMainWindow(destination: .newBucket)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(model.profiles) { profile in
                            MenuBarBucketRow(
                                profile: profile,
                                isMounted: model.isMounted(profile),
                                onOpenFinder: {
                                    dismiss()
                                    Task { await model.openInFinder(profile) }
                                },
                                onRefresh: {
                                    Task { await model.forceRefresh(profile) }
                                },
                                onToggleMount: { mounted in
                                    Task { await model.setMounted(profile, mounted) }
                                },
                                onSelect: {
                                    openMainWindow(destination: .bucket(profile.id))
                                }
                            )
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                }
                .frame(maxHeight: 280)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Launch at Login", isOn: Binding(
                get: { launchAtLogin.isEnabled },
                set: { launchAtLogin.setEnabled($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)
            .padding(.horizontal, 6)
            .padding(.bottom, 2)

            if launchAtLogin.requiresApproval {
                Button("Approve in Login Items Settings…") {
                    launchAtLogin.openSystemSettings()
                }
                .buttonStyle(.link)
                .font(.caption2)
                .padding(.horizontal, 6)
            }

            HStack {
                Button("Activity…") {
                    openMainWindow(destination: .activity)
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Text("·")
                    .foregroundStyle(.tertiary)

                Button("Settings…") {
                    openSettingsWindow()
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Spacer()

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    // MARK: - Window Helpers

    private func openMainWindow(destination: SidebarDestination?) {
        if let destination {
            model.selectedDestination = destination
        }
        dismiss()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openSettingsWindow() {
        dismiss()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func formatSpeed(_ bytesPerSecond: Double) -> String {
        let formatted = ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file)
        return "\(formatted)/s"
    }
}

private struct MenuBarBucketRow: View {
    let profile: S3Profile
    let isMounted: Bool
    let onOpenFinder: () -> Void
    let onRefresh: () -> Void
    let onToggleMount: (Bool) -> Void
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Image(systemName: isMounted ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                        .foregroundStyle(isMounted ? .green : .secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(profile.displayName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text("\(profile.provider.displayName) · \(profile.bucket)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                Button(action: onOpenFinder) {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .disabled(!isMounted)
                .help("Open in Finder")
                .accessibilityLabel("Open \(profile.displayName) in Finder")

                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(!isMounted)
                .help("Force Refresh")
                .accessibilityLabel("Force refresh \(profile.displayName)")

                Toggle("", isOn: Binding(
                    get: { isMounted },
                    set: { onToggleMount($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("Mount \(profile.displayName)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .onHover { isHovered = $0 }
    }
}
