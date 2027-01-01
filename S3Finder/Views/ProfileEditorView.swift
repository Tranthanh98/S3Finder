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
    @State private var mountAllBuckets = false
    @State private var bucket = ""
    @State private var fetchedBuckets: [S3BucketSummary] = []
    @State private var isFetchingBuckets = false
    @State private var fetchBucketsError: String?
    @State private var rootPrefix = ""
    @State private var addressing: S3AddressingStyle = .pathStyle
    @State private var isReadOnly = false
    @State private var pollIntervalSeconds = S3FinderConstants.defaultPollIntervalSeconds
    @State private var publicBaseURL = ""
    @State private var generateThumbnails = true
    @State private var conflictPolicy: S3ConflictPolicy = .keepBoth
    @State private var deleteBehavior: S3DeleteBehavior = .standard
    @State private var encryptionSelection: EncryptionSelection = .none
    @State private var kmsKeyID = ""
    @State private var accessKey = ""
    @State private var secretKey = ""
    @State private var sessionToken = ""

    enum EncryptionSelection: String, CaseIterable, Identifiable {
        case none
        case sseS3
        case sseKMS

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .none: "Bucket default (None)"
            case .sseS3: "SSE-S3 (AES-256)"
            case .sseKMS: "SSE-KMS"
            }
        }
    }

    @State private var testResult: TestResult?
    @State private var showCredentialsHelp = false
    @State private var showValidationErrors = false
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
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Display name", text: $displayName, prompt: Text("B2 - Media"))
                    if showValidationErrors, let error = displayNameError {
                        validationErrorText(error)
                    }
                }
                Picker("Provider", selection: $provider) {
                    ForEach(S3Provider.allCases) { Text($0.displayName).tag($0) }
                }
                .onChange(of: provider) { _, newValue in
                    guard loaded else { return }
                    addressing = newValue.defaultAddressingStyle
                    regionOverride = ""
                    fetchedBuckets = []
                    fetchBucketsError = nil
                }
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Endpoint", text: $endpoint, prompt: Text(provider.endpointPlaceholder))
                    if showValidationErrors, let error = endpointError {
                        validationErrorText(error)
                    }
                    Text(provider.helperText).font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Mount all buckets", isOn: $mountAllBuckets)
                if mountAllBuckets {
                    Text("Mounts every accessible bucket from this provider as a top-level folder in Finder. Requires ListBuckets permission.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            TextField("Bucket name", text: $bucket, prompt: Text("my-bucket"))
                            if isFetchingBuckets {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("Fetch Buckets") { Task { await fetchBuckets() } }
                            }
                        }
                        if showValidationErrors, let error = bucketError {
                            validationErrorText(error)
                        }
                    }
                    if !fetchedBuckets.isEmpty {
                        Menu("Choose from fetched buckets (\(fetchedBuckets.count))") {
                            ForEach(fetchedBuckets) { item in
                                Button(item.name) {
                                    bucket = item.name
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                    if let fetchBucketsError {
                        Text(fetchBucketsError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Toggle("Read-only", isOn: $isReadOnly)
            }

            Section {
                DisclosureGroup("Advanced") {
                    VStack(alignment: .leading, spacing: 12) {
                        advancedRow("Region", subtitle: "Leave empty to auto-detect from the endpoint.") {
                            TextField("", text: $regionOverride, prompt: Text("Auto: \(detectedRegion)"))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 200)
                        }

                        if !mountAllBuckets {
                            Divider()
                            advancedRow("Root prefix", subtitle: "Optional subfolder inside the bucket (e.g. photos/).") {
                                TextField("", text: $rootPrefix, prompt: Text("photos/"))
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 200)
                            }
                        }

                        Divider()
                        advancedRow("Addressing style", subtitle: "Path-style for B2/R2/MinIO; virtual-hosted for AWS S3.") {
                            Picker("", selection: $addressing) {
                                ForEach(S3AddressingStyle.allCases, id: \.self) { Text($0.displayName).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }

                        Divider()
                        advancedRow("Background refresh", subtitle: "Choose Manual only to minimize API calls.") {
                            Picker("", selection: $pollIntervalSeconds) {
                                Text("Manual only").tag(0)
                                Text("Every 30 seconds").tag(30)
                                Text("Every 1 minute").tag(60)
                                Text("Every 5 minutes").tag(300)
                                Text("Every 15 minutes").tag(900)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }

                        if !mountAllBuckets {
                            Divider()
                            advancedRow(
                                "Public domain URL",
                                subtitle: publicURLPreview.map { "Copy Public URL → \($0)" }
                                    ?? "Custom CDN/R2 domain for “Copy Public URL” in Finder."
                            ) {
                                TextField("", text: $publicBaseURL, prompt: Text("https://cdn.example.com"))
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 220)
                            }
                            if showValidationErrors, let error = publicBaseURLError {
                                validationErrorText(error)
                            }
                        }

                        Divider()
                        advancedRow("Finder thumbnails", subtitle: "Previews for images & PDFs ≤ 25 MB without local download.") {
                            Toggle("", isOn: $generateThumbnails)
                                .labelsHidden()
                                .toggleStyle(.switch)
                        }

                        Divider()
                        advancedRow("Conflict handling", subtitle: "Keep both saves local edits as a Conflicted Copy.") {
                            Picker("", selection: $conflictPolicy) {
                                ForEach(S3ConflictPolicy.allCases) { Text($0.displayName).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }

                        Divider()
                        advancedRow("Delete behavior", subtitle: "Permanent delete purges all versions on B2 / versioned S3.") {
                            Picker("", selection: $deleteBehavior) {
                                ForEach(S3DeleteBehavior.allCases) { Text($0.displayName).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }

                        Divider()
                        advancedRow("Server-side encryption", subtitle: "Use Bucket default for R2 and B2.") {
                            Picker("", selection: $encryptionSelection) {
                                ForEach(EncryptionSelection.allCases) { Text($0.displayName).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }

                        if encryptionSelection == .sseKMS {
                            advancedRow("KMS Key ID / ARN", subtitle: "Optional custom KMS key for SSE-KMS.") {
                                TextField("", text: $kmsKeyID, prompt: Text("alias/aws/s3"))
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 220)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }

            Section("Credentials (stored in Keychain)") {
                Button("How to get your \(provider.displayName) keys…") {
                    showCredentialsHelp = true
                }
                .buttonStyle(.link)
                .popover(isPresented: $showCredentialsHelp, arrowEdge: .bottom) {
                    CredentialsHelpView(provider: provider)
                }
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Access key ID", text: $accessKey)
                    if showValidationErrors, let error = accessKeyError {
                        validationErrorText(error)
                    }
                    if let warning = provider.credentialWarning(accessKeyId: accessKey) {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    SecureField("Secret access key", text: $secretKey)
                    if showValidationErrors, let error = secretKeyError {
                        validationErrorText(error)
                    }
                }
                SecureField("Session token (optional)", text: $sessionToken)
            }

            Section {
                HStack {
                    Button("Test Connection") { Task { await test() } }
                        .disabled(isTesting)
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
                        Button("Version History…") {
                            model.openVersionHistory(for: existing)
                        }
                        .disabled(existing.isMultiBucket)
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
                .disabled(isBusy)
            }
        }
        .navigationTitle(isNew ? "New Bucket" : displayName)
        .onAppear(perform: load)
    }

    // MARK: - Advanced Row Helper

    private func advancedRow<Control: View>(
        _ title: String,
        subtitle: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 12)
            control()
        }
    }

    private func validationErrorText(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .font(.caption)
            .foregroundStyle(.red)
    }

    // MARK: - Logic

    private var displayNameError: String? {
        displayName.trimmingCharacters(in: .whitespaces).isEmpty ? "Display name is required." : nil
    }

    private var endpointError: String? {
        if endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Endpoint URL is required."
        }
        return S3Profile.normalizeEndpoint(endpoint) == nil
            ? "Enter a valid http:// or https:// endpoint URL."
            : nil
    }

    private var bucketError: String? {
        guard !mountAllBuckets else { return nil }
        return bucket.trimmingCharacters(in: .whitespaces).isEmpty
            ? "Bucket name is required (or enable Mount all buckets)."
            : nil
    }

    private var publicBaseURLError: String? {
        guard !mountAllBuckets,
              !publicBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return normalizedPublicBaseURL == nil
            ? "Enter a valid Public domain URL (e.g. https://cdn.example.com)."
            : nil
    }

    private var accessKeyError: String? {
        accessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Access key ID is required." : nil
    }

    private var secretKeyError: String? {
        secretKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Secret access key is required." : nil
    }

    private var isValidForFetchBuckets: Bool {
        endpointError == nil && accessKeyError == nil && secretKeyError == nil
    }

    private var isValidForTest: Bool {
        endpointError == nil && bucketError == nil && accessKeyError == nil && secretKeyError == nil
    }

    private var isValidForSave: Bool {
        displayNameError == nil && isValidForTest && publicBaseURLError == nil
    }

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
            mountAllBuckets = existing.isMultiBucket
            bucket = existing.bucket
            rootPrefix = existing.rootPrefix
            addressing = existing.addressingStyle
            isReadOnly = existing.isReadOnly
            pollIntervalSeconds = existing.pollIntervalSeconds
            publicBaseURL = existing.publicBaseURL?.absoluteString ?? ""
            generateThumbnails = existing.generateThumbnails
            conflictPolicy = existing.conflictPolicy
            deleteBehavior = existing.deleteBehavior
            switch existing.encryptionMode {
            case .none:
                encryptionSelection = .none
                kmsKeyID = ""
            case .sseS3:
                encryptionSelection = .sseS3
                kmsKeyID = ""
            case .sseKMS(let key):
                encryptionSelection = .sseKMS
                kmsKeyID = key ?? ""
            }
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
            bucket: mountAllBuckets ? "" : bucket,
            rootPrefix: mountAllBuckets ? "" : rootPrefix,
            addressingStyle: addressing,
            isReadOnly: isReadOnly,
            isEnabled: true,
            pollIntervalSeconds: pollIntervalSeconds,
            publicBaseURL: mountAllBuckets ? nil : normalizedPublicBaseURL,
            generateThumbnails: generateThumbnails,
            conflictPolicy: conflictPolicy,
            deleteBehavior: deleteBehavior,
            encryptionMode: selectedEncryptionMode,
            createdAt: existing?.createdAt ?? Date()
        )
    }

    private var selectedEncryptionMode: S3EncryptionMode {
        switch encryptionSelection {
        case .none:
            return .none
        case .sseS3:
            return .sseS3
        case .sseKMS:
            let trimmed = kmsKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
            return .sseKMS(keyID: trimmed.isEmpty ? nil : trimmed)
        }
    }

    private func draftCredentials() -> S3Credentials {
        S3Credentials(accessKeyId: accessKey, secretAccessKey: secretKey, sessionToken: sessionToken)
    }

    private func fetchBuckets() async {
        showValidationErrors = true
        guard isValidForFetchBuckets, let url = S3Profile.normalizeEndpoint(endpoint) else {
            fetchBucketsError = "Enter Endpoint, Access key ID, and Secret access key first."
            return
        }
        isFetchingBuckets = true
        fetchBucketsError = nil
        defer { isFetchingBuckets = false }
        let tempProfile = S3Profile(
            displayName: displayName.isEmpty ? "Temp" : displayName,
            provider: provider,
            endpointURL: url,
            region: effectiveRegion,
            bucket: "",
            addressingStyle: addressing
        )
        do {
            let list = try await model.fetchBuckets(tempProfile, credentials: draftCredentials())
            fetchedBuckets = list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if fetchedBuckets.isEmpty {
                fetchBucketsError = "No buckets returned for these credentials. You can still type a bucket name manually."
            } else if bucket.trimmingCharacters(in: .whitespaces).isEmpty, let first = fetchedBuckets.first {
                bucket = first.name
            }
        } catch {
            fetchBucketsError = "Couldn’t list buckets (\(error.localizedDescription)). You can still type the bucket name manually."
        }
    }

    private func test() async {
        showValidationErrors = true
        guard isValidForTest, let profile = draftProfile() else {
            let missing = [endpointError, bucketError, accessKeyError, secretKeyError].compactMap { $0 }
            testResult = .failure(missing.joined(separator: "\n"))
            return
        }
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
        showValidationErrors = true
        guard isValidForSave, let profile = draftProfile() else { return }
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
