import S3FinderCore
import SwiftUI

struct ProfileListView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: UUID?
    @State private var creatingNew = false

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(model.profiles) { profile in
                    ProfileRow(profile: profile)
                        .tag(profile.id)
                        .contextMenu {
                            Button("Delete", role: .destructive) {
                                Task { await model.delete(profile) }
                            }
                        }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .toolbar {
                ToolbarItem {
                    Button {
                        selection = nil
                        creatingNew = true
                    } label: {
                        Label("Add Bucket", systemImage: "plus")
                    }
                }
            }
            .overlay {
                if model.profiles.isEmpty {
                    ContentUnavailableView(
                        "No buckets",
                        systemImage: "externaldrive.badge.plus",
                        description: Text("Add a Backblaze B2, Cloudflare R2, AWS S3 or MinIO bucket.")
                    )
                }
            }
        } detail: {
            if let id = selection, let profile = model.profiles.first(where: { $0.id == id }) {
                ProfileEditorView(profile: profile, isNew: false)
                    .id(profile.id)
            } else if creatingNew {
                ProfileEditorView(profile: nil, isNew: true) { saved in
                    creatingNew = false
                    selection = saved.id
                }
                .id("new")
            } else {
                ContentUnavailableView("Select a bucket", systemImage: "externaldrive")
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
        HStack {
            Image(systemName: model.isMounted(profile) ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                .foregroundStyle(model.isMounted(profile) ? .green : .secondary)
            VStack(alignment: .leading) {
                Text(profile.displayName).lineLimit(1)
                Text("\(profile.provider.displayName) · \(profile.bucket)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
