import S3FinderCore
import SwiftUI

/// Popover content explaining how to create access keys for a provider.
struct CredentialsHelpView: View {
    let provider: S3Provider

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderIconView(provider: provider, size: 20)
                Text("How to get your \(provider.displayName) keys")
                    .font(.headline)
            }
            ForEach(Array(provider.credentialsSteps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). \(step)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 12) {
                if let url = provider.credentialsConsoleURL {
                    Link(provider.credentialsConsoleTitle, destination: url)
                }
                Link("Documentation", destination: provider.credentialsDocsURL)
            }
            .font(.callout)
        }
        .padding(16)
        .frame(width: 360)
    }
}
