import S3FinderCore
import SwiftUI

struct ProfileEditorView: View {
    @Environment(AppModel.self) private var model

    let existing: S3Profile?
    let isNew: Bool
    var onSaved: ((S3Profile) -> Void)?

    @State private var id = UUID()
    @State private var displayName = ""
    @State private var provider: S3Provider = .backblazeB2
    @State private var endpoint = ""
    @State private var regionOverride = ""
    @State private var bucket = ""
    @State private var rootPrefix = ""
    @State private var addressing: S3AddressingStyle = .pathStyle
    @State private var isReadOnly = false
    @State private var pollIntervalSeconds = S3FinderConstants.defaultPollIntervalSeconds
    @State private var publicBaseURL = ""
    @State private var generateThumbnails = true
    @State private var accessKey = ""
    @State private var secretKey = ""
    @State private var sessionToken = ""

    @State private var testResult: TestResult?
    @State private var isTesting = false
    @State private var isBusy = false
    @State private var loaded = false

    enum TestResult {
        case success
        case failure(String)
    }

    init(profile: S3Profile?, isNew: Bool, onSaved: ((S3Profile) -> Void)? = nil) {
        self.existing = profile
        self.isNew = isNew
        self.onSaved = onSaved
    }

    var body: some View {
        Form {
            Section("Bucket") {
                TextField("Display name", text: $displayName, prompt: Text("B2 - Media"))
                Picker("Provider", selection: $provider) {
                    ForEach(S3Provider.allCases) { Text($0.displayName).tag($0) }
                }
                .onChange(of: provider) { _, newValue in
                    guard loaded else { return }
                    addressing = newValue.defaultAddressingStyle
                    regionOverride = ""
                }
                TextField("Endpoint", text: $endpoint, prompt: Text(provider.endpointPlaceholder))
                Text(provider.helperText).font(.caption).foregroundStyle(.secondary)
                TextField("Bucket name", text: $bucket)
                Toggle("Read-only", isOn: $isReadOnly)
            }

            Section {
                DisclosureGroup("Advanced") {
                    TextField("Region", text: $regionOverride, prompt: Text("Auto: \(detectedRegion)"))
                    Text("Leave empty to detect the region from the endpoint. Only change it if the provider requires a specific signing region.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Root prefix", text: $rootPrefix, prompt: Text("photos/"))
                    Picker("Addressing style", selection: $addressing) {
                        ForEach(S3AddressingStyle.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    Picker("Background refresh", selection: $pollIntervalSeconds) {
                        Text("Manual only").tag(0)
                        Text("Every 30 seconds").tag(30)
                        Text("Every 1 minute").tag(60)
                        Text("Every 5 minutes").tag(300)
                        Text("Every 15 minutes").tag(900)
                    }
                    Text("How often opened folders check S3 for remote changes. Choose Manual only to minimize API calls.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField("Public domain URL", text: $publicBaseURL, prompt: Text("https://cdn.example.com"))
                    if let preview = publicURLPreview {
                        Text("Enables “Copy Public URL” in Finder → \(preview)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else {
                        Text("Optional custom domain (e.g. Cloudflare R2 Custom Domain or CDN) for “Copy Public URL” in Finder.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("Generate Finder thumbnails", isOn: $generateThumbnails)
                    Text("Fetches images and PDFs up to 25 MB on demand for Finder previews without downloading them locally.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Credentials (stored in Keychain)") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("How to get your \(provider.displayName) keys")
                        .font(.subheadline.weight(.semibold))
                    ForEach(Array(provider.credentialsSteps.enumerated()), id: \.offset) { index, step in
                        Text("\(index + 1). \(step)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        if let url = provider.credentialsConsoleURL {
                            Link(provider.credentialsConsoleTitle, destination: url)
                        }
                        Link("Documentation", destination: provider.credentialsDocsURL)
                    }
                    .font(.caption)
                }
                TextField("Access key ID", text: $accessKey)
                if let warning = provider.credentialWarning(accessKeyId: accessKey) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                SecureField("Secret access key", text: $secretKey)
                SecureField("Session token (optional)", text: $sessionToken)
            }

            Section {
                HStack {
                    Button("Test Connection") { Task { await test() } }
                        .disabled(!isValid || isTesting)
                    if isTesting { ProgressView().controlSize(.small) }
                    switch testResult {
                    case .success:
                        Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failure(let message):
                        Label(message, systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    case nil:
                        EmptyView()
                    }
                }
            }

            if let existing {
                Section("Finder") {
                    Toggle("Show in Finder sidebar", isOn: Binding(
                        get: { model.isMounted(existing) },
                        set: { value in Task { await model.setMounted(existing, value) } }
                    ))
                    HStack {
                        Button("Open in Finder") { Task { await model.openInFinder(existing) } }
                            .disabled(!model.isMounted(existing))
                        Button("Force Refresh") { Task { await model.forceRefresh(existing) } }
                            .disabled(!model.isMounted(existing))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await save() }
                } label: {
                    Text(isNew ? "Add" : "Save")
                        .fontWeight(.semibold)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(!isValid || isBusy)
            }
        }
        .navigationTitle(isNew ? "New Bucket" : displayName)
        .onAppear(perform: load)
    }

    // MARK: - Logic

    /// Region detected from the endpoint (B2 / AWS) or the provider default (R2 = auto, MinIO = us-east-1).
    private var detectedRegion: String {
        provider.inferRegion(from: endpoint) ?? provider.defaultRegion
    }

    private var effectiveRegion: String {
        let manual = regionOverride.trimmingCharacters(in: .whitespaces)
        return manual.isEmpty ? detectedRegion : manual
    }

    private var normalizedPublicBaseURL: URL? {
        let trimmed = publicBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return S3Profile.normalizePublicBaseURL(trimmed)
    }

    private var publicURLPreview: String? {
        guard let base = normalizedPublicBaseURL else { return nil }
        let prefix = S3Profile.normalizePrefix(rootPrefix)
        let baseStr = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(baseStr)/\(prefix)example.png"
    }

    private var isValid: Bool {
        let publicOK = publicBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || normalizedPublicBaseURL != nil
        return !displayName.trimmingCharacters(in: .whitespaces).isEmpty
            && S3Profile.normalizeEndpoint(endpoint) != nil
            && !bucket.trimmingCharacters(in: .whitespaces).isEmpty
            && !accessKey.isEmpty && !secretKey.isEmpty
            && publicOK
    }

    private func load() {
        guard !loaded else { return }
        if let existing {
            id = existing.id
            displayName = existing.displayName
            provider = existing.provider
            endpoint = existing.endpointURL.absoluteString
            let detected = existing.provider.inferRegion(from: existing.endpointURL.absoluteString)
                ?? existing.provider.defaultRegion
            regionOverride = existing.region == detected ? "" : existing.region
            bucket = existing.bucket
            rootPrefix = existing.rootPrefix
            addressing = existing.addressingStyle
            isReadOnly = existing.isReadOnly
            pollIntervalSeconds = existing.pollIntervalSeconds
            publicBaseURL = existing.publicBaseURL?.absoluteString ?? ""
            generateThumbnails = existing.generateThumbnails
            if let creds = model.credentials(for: existing) {
                accessKey = creds.accessKeyId
                secretKey = creds.secretAccessKey
                sessionToken = creds.sessionToken ?? ""
            }
        } else {
            addressing = provider.defaultAddressingStyle
        }
        loaded = true
    }

    private func draftProfile() -> S3Profile? {
        guard let url = S3Profile.normalizeEndpoint(endpoint) else { return nil }
        return S3Profile(
            id: id,
            displayName: displayName.trimmingCharacters(in: .whitespaces),
            provider: provider,
            endpointURL: url,
            region: effectiveRegion,
            bucket: bucket,
            rootPrefix: rootPrefix,
            addressingStyle: addressing,
            isReadOnly: isReadOnly,
            isEnabled: true,
            pollIntervalSeconds: pollIntervalSeconds,
            publicBaseURL: normalizedPublicBaseURL,
            generateThumbnails: generateThumbnails,
            createdAt: existing?.createdAt ?? Date()
        )
    }

    private func draftCredentials() -> S3Credentials {
        S3Credentials(accessKeyId: accessKey, secretAccessKey: secretKey, sessionToken: sessionToken)
    }

    private func test() async {
        guard let profile = draftProfile() else { return }
        isTesting = true
        testResult = nil
        defer { isTesting = false }
        do {
            try await model.testConnection(profile, credentials: draftCredentials())
            testResult = .success
        } catch {
            var message = error.localizedDescription
            if let s3Error = error as? S3Error, let hint = provider.troubleshootingHint(for: s3Error) {
                message += "\n" + hint
            }
            testResult = .failure(message)
        }
    }

    private func save() async {
        guard let profile = draftProfile() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await model.save(profile, credentials: draftCredentials(), isNew: isNew)
            onSaved?(profile)
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}
