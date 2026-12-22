import AppKit
import QuickLookThumbnailing

/// Provides Finder icons for 3MF files.
final class ThumbnailProvider: QLThumbnailProvider {
    /// Thumbnail extensions have little memory, so larger models without an image keep the generic icon.
    private static let maxRenderedModelSize = 150_000_000

    override func provideThumbnail(for request: QLFileThumbnailRequest,
                                   _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        do {
            let image = try thumbnail(for: request)
            let imageSize = CGSize(width: image.width, height: image.height)
            let limit = request.maximumSize
            let scale = min(limit.width / imageSize.width, limit.height / imageSize.height)
            let size = CGSize(width: max(1, imageSize.width * scale), height: max(1, imageSize.height * scale))
            handler(QLThumbnailReply(contextSize: size) { () -> Bool in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(origin: .zero, size: size))
                return true
            }, nil)
        } catch {
            handler(nil, error)
        }
    }

    private func thumbnail(for request: QLFileThumbnailRequest) throws -> CGImage {
        let package = try ThreeMFPackage(url: request.fileURL)
        if let image = ThumbnailImage.embedded(in: package) { return image }

        let side = min(max(request.maximumSize.width, request.maximumSize.height) * request.scale, 1024)
        let rendered = try ModelScene(url: request.fileURL, maxModelSize: Self.maxRenderedModelSize,
                                      showsGrid: false)
            .image(size: CGSize(width: side, height: side))
        guard let image = rendered.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw ThreeMFError.noGeometry
        }
        return image
    }
}
