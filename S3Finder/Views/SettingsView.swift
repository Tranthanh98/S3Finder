import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(LaunchAtLoginController.self) private var launchAtLogin

    @State private var cacheBytes: Int64 = 0

    var body: some View {
        @Bindable var bindableModel = model

        Form {
            Section("General") {
                Toggle("Launch S3Finder at login", isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                ))

                if launchAtLogin.requiresApproval {
                    HStack(spacing: 8) {
                        Label("Requires approval in macOS Login Items.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Settings") {
                            launchAtLogin.openSystemSettings()
                        }
                        .controlSize(.small)
                    }
                }

                if let error = launchAtLogin.errorMessage {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Toggle("Hide Dock icon when main window is closed", isOn: $bindableModel.hideDockWhenClosed)
                Text("S3Finder stays running in the Menu Bar so you can mount buckets, refresh, and view transfer status anytime.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Thumbnails Cache") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local thumbnail cache")
                        Text(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Clear Cache") {
                        model.clearAllThumbnailCaches()
                        cacheBytes = model.thumbnailCacheTotalBytes()
                    }
                    .disabled(cacheBytes == 0)
                }
                Text("Cached JPEG thumbnails (max 100 MB) avoid re-downloading images and PDFs from S3 when browsing Finder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 310)
        .onAppear {
            launchAtLogin.refresh()
            cacheBytes = model.thumbnailCacheTotalBytes()
        }
    }
}
