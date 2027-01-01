import S3FinderCore
import SwiftUI

/// Brand glyph for a storage provider (Simple Icons, CC0), with an optional "mounted" status dot.
struct ProviderIconView: View {
    let provider: S3Provider
    var isMounted: Bool?
    var size: CGFloat = 18

    var body: some View {
        Image(provider.iconAssetName)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(isMounted == true ? Color.primary : Color.secondary)
            .overlay(alignment: .bottomTrailing) {
                if isMounted == true {
                    Circle()
                        .fill(.green)
                        .frame(width: size * 0.36, height: size * 0.36)
                        .overlay(Circle().stroke(.background, lineWidth: 1.5))
                        .offset(x: size * 0.14, y: size * 0.14)
                }
            }
            .accessibilityLabel(provider.displayName)
    }
}

extension S3Provider {
    var iconAssetName: String {
        switch self {
        case .backblazeB2: "provider-backblaze"
        case .cloudflareR2: "provider-cloudflare"
        case .awsS3: "provider-aws-s3"
        case .minioCustom: "provider-minio"
        }
    }
}
