#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// What the Finder would show of a file, made small enough to send.
enum FilePicture {
    static func jpeg(of path: String, side: Int) async -> Data? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var about = stat()
        // Looking into a file that is only in the cloud would fetch all of it.
        guard stat(url.path, &about) == 0, about.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let side = min(max(side, 32), 2048)
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: 1, representationTypes: .thumbnail)
        guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage else { return nil }
        return encode(image)
    }

    /// JPEG knows no transparency; what shows through becomes white.
    private static func encode(_ image: CGImage) -> Data? {
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(frame)
        context.draw(image, in: frame)
        let out = NSMutableData()
        guard let flat = context.makeImage(), let to = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, flat, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(to) ? out as Data : nil
    }
}
#endif
