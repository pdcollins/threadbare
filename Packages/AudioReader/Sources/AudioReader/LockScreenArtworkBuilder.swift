import Foundation
import ImageIO
import MediaPlayer
import UIKit

/// Builds crisp 512x512 Lock Screen `MPMediaItemArtwork` off the main thread:
/// 1. Cached hero image from the archived article's local folder (downsampled via ImageIO)
/// 2. Crisp 512x512 vector render of the Threadbare Retro Unix Thread Tree app icon
internal enum LockScreenArtworkBuilder {
    static func buildArtworkBundle(artworkDirectory: URL?, sourceDomain: String?) -> (image: UIImage, artwork: MPMediaItemArtwork) {
        let image = loadArticleHeroImage(from: artworkDirectory)
            ?? renderBrandIconArtwork()
        let size = image.size
        let artwork = MPMediaItemArtwork(boundsSize: size) { _ in image }
        return (image, artwork)
    }

    private static func loadArticleHeroImage(from directory: URL?) -> UIImage? {
        guard let directory else { return nil }
        let rasterExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif"]
        let searchDirectories = [
            directory,
            directory.appendingPathComponent("media", isDirectory: true)
        ]

        for dir in searchDirectories {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            let candidates = files
                .filter { rasterExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { lhs, rhs in
                    let leftIsHero = lhs.deletingPathExtension().lastPathComponent.lowercased().hasPrefix("hero")
                    let rightIsHero = rhs.deletingPathExtension().lastPathComponent.lowercased().hasPrefix("hero")
                    if leftIsHero != rightIsHero { return leftIsHero }
                    return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
                }

            for fileURL in candidates.prefix(12) {
                guard let image = downsampledImage(at: fileURL, maxPixelSize: 512),
                      image.size.width >= 120, image.size.height >= 100 else { continue }
                return squareCropped(image, targetDimension: 512)
            }
        }
        return nil
    }

    private static func downsampledImage(at url: URL, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private static func squareCropped(_ image: UIImage, targetDimension: CGFloat) -> UIImage {
        let targetSize = CGSize(width: targetDimension, height: targetDimension)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            let scale = max(targetDimension / max(1, image.size.width), targetDimension / max(1, image.size.height))
            let drawWidth = image.size.width * scale
            let drawHeight = image.size.height * scale
            let origin = CGPoint(x: (targetDimension - drawWidth) / 2, y: (targetDimension - drawHeight) / 2)
            image.draw(in: CGRect(origin: origin, size: CGSize(width: drawWidth, height: drawHeight)))
        }
    }

    /// Renders a native 512x512 vector copy of the Threadbare Retro Unix Thread Tree app icon.
    private static func renderBrandIconArtwork() -> UIImage {
        let size = CGSize(width: 512, height: 512)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cgCtx = ctx.cgContext
            UIColor(red: 0.122, green: 0.125, blue: 0.137, alpha: 1).setFill()
            cgCtx.fill(CGRect(origin: .zero, size: size))

            let scale: CGFloat = 0.5
            let radius: CGFloat = 43 * scale
            let hnOrange = UIColor(red: 1.0, green: 0.4, blue: 0.0, alpha: 1)
            let warmSilver = UIColor(red: 0.890, green: 0.878, blue: 0.851, alpha: 1)

            hnOrange.setFill()
            UIBezierPath(roundedRect: CGRect(x: 250 * scale, y: 250 * scale, width: 86 * scale, height: 524 * scale), cornerRadius: radius).fill()
            UIBezierPath(roundedRect: CGRect(x: 384 * scale, y: 469 * scale, width: 300 * scale, height: 86 * scale), cornerRadius: radius).fill()

            warmSilver.setFill()
            UIBezierPath(roundedRect: CGRect(x: 384 * scale, y: 294 * scale, width: 386 * scale, height: 86 * scale), cornerRadius: radius).fill()
            UIBezierPath(roundedRect: CGRect(x: 384 * scale, y: 644 * scale, width: 214 * scale, height: 86 * scale), cornerRadius: radius).fill()
        }
    }
}
