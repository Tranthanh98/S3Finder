import CoreGraphics
import Foundation
import ImageIO
import S3FinderCore
import UniformTypeIdentifiers

/// Downloads and renders lightweight JPEG thumbnails for images and PDFs without materializing
/// files into Finder's replicated working set. Results are cached on disk via `ThumbnailCache`.
final class ThumbnailGenerator: Sendable {
    private let client: S3Client
    private let profile: S3Profile
    private let cache: ThumbnailCache

    init(client: S3Client, profile: S3Profile, cache: ThumbnailCache) {
        self.client = client
        self.profile = profile
        self.cache = cache
    }

    /// Returns JPEG thumbnail data for `record`, or `nil` when thumbnails are disabled, unsupported,
    /// or the remote file exceeds `S3FinderConstants.maxThumbnailSourceBytes`.
    func thumbnailData(for record: ItemRecord, requestedSize: CGSize) async throws -> Data? {
        guard profile.generateThumbnails,
              !record.isFolder,
              !record.isDeleted,
              !record.isArchived,
              record.size > 0,
              record.size <= S3FinderConstants.maxThumbnailSourceBytes else {
            return nil
        }

        guard let kind = Self.supportedKind(forFilename: record.name) else {
            return nil
        }

        let maxDim = max(requestedSize.width, requestedSize.height)
        let targetPixel = min(512, max(64, Int(maxDim.rounded(.up))))
        let sizeBucket = ThumbnailCache.sizeBucket(forMaxPixelSize: CGFloat(targetPixel))
        let versionToken = "\(record.contentVersion):\(record.etag ?? "")"

        if let cached = cache.read(itemID: record.itemID, versionToken: versionToken, sizeBucket: sizeBucket) {
            return cached
        }

        try Task.checkCancellation()

        // Download to an ephemeral temp file so Finder does not materialize the object locally.
        let ext = (record.name as NSString).pathExtension
        let tempName = ext.isEmpty ? "thumb-\(UUID().uuidString)" : "thumb-\(UUID().uuidString).\(ext)"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(tempName)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let activeClient: S3Client
        let downloadKey: String
        if profile.isMultiBucket {
            guard let split = S3Profile.splitMultiBucketKey(record.s3Key), !split.objectKey.isEmpty else {
                return nil
            }
            activeClient = client.forBucket(split.bucket)
            downloadKey = split.objectKey
        } else {
            activeClient = client
            downloadKey = profile.fullS3Key(forRelativeKey: record.s3Key)
        }

        _ = try await activeClient.downloadObject(
            key: downloadKey,
            to: tempURL,
            progress: nil
        )

        try Task.checkCancellation()

        let jpegData: Data? = autoreleasepool {
            switch kind {
            case .image:
                return Self.renderImageThumbnail(at: tempURL, maxPixelSize: sizeBucket)
            case .pdf:
                return Self.renderPDFThumbnail(at: tempURL, maxPixelSize: CGFloat(sizeBucket))
            }
        }

        if let jpegData {
            cache.write(jpegData, itemID: record.itemID, versionToken: versionToken, sizeBucket: sizeBucket)
        }
        return jpegData
    }

    // MARK: - Supported Types

    private enum SupportedKind {
        case image
        case pdf
    }

    private static func supportedKind(forFilename filename: String) -> SupportedKind? {
        let ext = (filename as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .svg) || type.conforms(to: .rawImage) { return nil }
        if type.conforms(to: .image) { return .image }
        return nil
    }

    // MARK: - Rendering (ImageIO & CGPDFDocument)

    private static func renderImageThumbnail(at url: URL, maxPixelSize: Int) -> Data? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return encodeJPEG(cgImage)
    }

    private static func renderPDFThumbnail(at url: URL, maxPixelSize: CGFloat) -> Data? {
        guard let document = CGPDFDocument(url as CFURL),
              let page = document.page(at: 1) else {
            return nil
        }

        let mediaBox = page.getBoxRect(.mediaBox)
        guard mediaBox.width > 0, mediaBox.height > 0 else { return nil }

        let scale = min(maxPixelSize / mediaBox.width, maxPixelSize / mediaBox.height)
        let width = max(1, Int((mediaBox.width * scale).rounded()))
        let height = max(1, Int((mediaBox.height * scale).rounded()))
        let targetRect = CGRect(x: 0, y: 0, width: width, height: height)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(targetRect)

        let transform = page.getDrawingTransform(.mediaBox, rect: targetRect, rotate: 0, preserveAspectRatio: true)
        ctx.concatenate(transform)
        ctx.drawPDFPage(page)

        guard let cgImage = ctx.makeImage() else { return nil }
        return encodeJPEG(cgImage)
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.75
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
