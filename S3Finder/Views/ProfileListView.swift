import S3FinderCore
import SwiftUI

struct ProfileListView: View {
    @Environment(AppModel.self) private var model
    @Environment(ActivityMonitor.self) private var activity
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var bindableModel = model

        NavigationSplitView {
            List(selection: $bindableModel.selectedDestination) {
                Section("Monitor") {
                    HStack {
                        Label("Activity", systemImage: "arrow.up.arrow.down.circle")
                        Spacer()
                        if activity.hasActiveTransfers {
                            Text("\(activity.activeTransfers.count)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.blue, in: Capsule())
                                .foregroundStyle(.white)
                        } else if activity.unseenErrorCount > 0 {
                            Text("\(activity.unseenErrorCount)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.red, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    .tag(SidebarDestination.activity)
                }

                Section("Buckets") {
                    if model.profiles.isEmpty {
                        Text("No buckets yet")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.profiles) { profile in
                            ProfileRow(profile: profile)
                                .tag(SidebarDestination.bucket(profile.id))
                                .contextMenu {
                                    Button(model.isMounted(profile) ? "Unmount" : "Mount") {
                                        Task { await model.setMounted(profile, !model.isMounted(profile)) }
                                    }
                                    Button("Open in Finder") {
                                        Task { await model.openInFinder(profile) }
                                    }
                                    .disabled(!model.isMounted(profile))
                                    Divider()
                                    Button("Delete", role: .destructive) {
                                        Task { await model.delete(profile) }
                                    }
                                }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 8) {
                        Button {
                            model.selectedDestination = .newBucket
                        } label: {
                            Label("Add Bucket", systemImage: "plus")
                                .font(.callout)
                        }
                        .buttonStyle(.borderless)
                        .help("Add Bucket")

                        Spacer()

                        Button {
                            openSettings()
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .buttonStyle(.borderless)
                        .help("Settings")
                        .accessibilityLabel("Settings")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }
                .background(.bar)
            }
        } detail: {
            switch model.selectedDestination {
            case .activity:
                ActivityView()
            case .bucket(let id):
                if let profile = model.profiles.first(where: { $0.id == id }) {
                    ProfileEditorView(profile: profile, isNew: false)
                        .id(profile.id)
                } else {
                    ContentUnavailableView("Select a bucket", systemImage: "externaldrive")
                }
            case .newBucket:
                ProfileEditorView(profile: nil, isNew: true) { saved in
                    model.selectedDestination = .bucket(saved.id)
                }
                .id("new")
            case nil:
                if model.profiles.isEmpty {
                    ContentUnavailableView {
                        Label("No buckets", systemImage: "externaldrive.badge.plus")
                    } description: {
                        Text("Add a Backblaze B2, Cloudflare R2, AWS S3 or MinIO bucket.")
                    } actions: {
                        Button("Add Bucket") {
                            model.selectedDestination = .newBucket
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    ContentUnavailableView("Select a bucket", systemImage: "externaldrive")
                }
            }
        }
        .onAppear {
            if let delegate = NSApp.delegate as? AppDelegate {
                delegate.openMainWindowHandler = { openWindow(id: "main") }
                delegate.openURLHandler = { url in model.handleIncomingURL(url) }
            }
        }
        .sheet(item: $bindableModel.versionHistoryRequest) { request in
            if let base = model.profiles.first(where: { $0.id == request.profileID }) {
                let effectiveProfile = request.bucketOverride.map { base.scopedToBucket($0) } ?? base
                VersionHistoryView(profile: effectiveProfile, initialPrefix: request.initialPrefix)
                    .environment(model)
            }
        }
        .alert(
            "Error",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

private struct ProfileRow: View {
    @Environment(AppModel.self) private var model
    let profile: S3Profile

    var body: some View {
        HStack(spacing: 8) {
            ProviderIconView(provider: profile.provider, isMounted: model.isMounted(profile), size: 18)
                .frame(width: 22)
            VStack(alignment: .leading) {
                Text(profile.displayName).lineLimit(1)
                Text("\(profile.provider.displayName) · \(profile.isMultiBucket ? "All buckets" : profile.bucket)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
