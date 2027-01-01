import S3FinderCore
import SwiftUI

/// Brand glyph for a storage provider (Simple Icons, CC0), tinted with each provider's brand color
/// and an optional "mounted" status dot.
struct ProviderIconView: View {
    let provider: S3Provider
    var isMounted: Bool?
    var size: CGFloat = 18

    var body: some View {
        let color = isMounted == false ? provider.brandColor.opacity(0.55) : provider.brandColor
        Image(provider.iconAssetName)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(color)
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

    var brandColor: Color {
        switch self {
        case .backblazeB2: Color(red: 0.89, green: 0.12, blue: 0.16)  // #E21E29 Backblaze Red
        case .cloudflareR2: Color(red: 0.95, green: 0.50, blue: 0.13) // #F38020 Cloudflare Orange
        case .awsS3: Color(red: 0.34, green: 0.60, blue: 0.19)        // #569A31 AWS S3 Green
        case .minioCustom: Color(red: 0.78, green: 0.18, blue: 0.29)  // #C72E49 MinIO Crimson
        }
    }
}
