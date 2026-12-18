import CoreImage
import Foundation

/// Crop shapes, as in other photo apps.
enum CropAspect: String, CaseIterable, Identifiable, Codable {
    case original, free, square, portrait, story

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "Original"
        case .free: return "Free"
        case .square: return "1:1"
        case .portrait: return "4:5"
        case .story: return "9:16"
        }
    }

    /// Width divided by height, or nil when any shape is allowed.
    var ratio: CGFloat? {
        switch self {
        case .original, .free: return nil
        case .square: return 1
        case .portrait: return 4.0 / 5.0
        case .story: return 9.0 / 16.0
        }
    }
}

/// Which part of the photo to keep. `rect` is in 0...1 of the photo's width and height,
/// with the origin at the top left, as on screen.
struct CropSettings: Equatable, Codable {
    var aspect: CropAspect = .original
    var rect = CGRect(x: 0, y: 0, width: 1, height: 1)

    var isCropped: Bool { aspect != .original && rect != CGRect(x: 0, y: 0, width: 1, height: 1) }

    /// The largest centred crop with this shape, for a photo of the given size.
    static func centred(_ aspect: CropAspect, imageSize: CGSize) -> CropSettings {
        guard let ratio = aspect.ratio, imageSize.width > 0, imageSize.height > 0 else {
            return CropSettings(aspect: aspect, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        // In 0...1 units, width/height must equal ratio * imageHeight / imageWidth.
        let unitRatio = ratio * imageSize.height / imageSize.width
        var width: CGFloat = 1, height: CGFloat = 1
        if unitRatio < 1 { width = unitRatio } else { height = 1 / unitRatio }
        return CropSettings(aspect: aspect, rect: CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height))
    }

    /// The crop rectangle in the pixels of an image with this extent (Core Image: origin bottom left).
    func pixelRect(in extent: CGRect) -> CGRect {
        var width = (rect.width * extent.width).rounded()
        var height = (rect.height * extent.height).rounded()
        // Fixed shapes stay exact after rounding (1:1 is really square).
        if let ratio = aspect.ratio {
            if (width / ratio).rounded() <= extent.height { height = (width / ratio).rounded() } else { width = (height * ratio).rounded() }
        }
        let x = min(max((extent.minX + rect.minX * extent.width).rounded(), extent.minX), extent.maxX - width)
        let y = min(max((extent.minY + (1 - rect.maxY) * extent.height).rounded(), extent.minY), extent.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func apply(to image: CIImage) -> CIImage {
        guard isCropped else { return image }
        let cropped = image.cropped(to: pixelRect(in: image.extent))
        return cropped.transformed(by: CGAffineTransform(translationX: -cropped.extent.minX, y: -cropped.extent.minY))
    }

    /// Moves or resizes the crop by a drag, keeping it inside the photo and keeping its shape.
    /// - Parameters:
    ///   - handle: which corner is dragged (0 top left, 1 top right, 2 bottom right, 3 bottom left), or nil to move.
    ///   - delta: drag distance in 0...1 units of the photo.
    ///   - start: the crop when the drag began.
    static func dragged(_ start: CropSettings, handle: Int?, delta: CGSize, imageSize: CGSize) -> CropSettings {
        var result = start
        let r = start.rect
        guard let handle else {
            let x = min(max(r.minX + delta.width, 0), 1 - r.width)
            let y = min(max(r.minY + delta.height, 0), 1 - r.height)
            result.rect = CGRect(x: x, y: y, width: r.width, height: r.height)
            return result
        }
        let minSize: CGFloat = 0.1
        // The corner that stays put.
        let anchor = [CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY),
                      CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY)][handle]
        let moving = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                      CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)][handle]
        var p = CGPoint(x: min(max(moving.x + delta.width, 0), 1), y: min(max(moving.y + delta.height, 0), 1))
        var width = max(abs(p.x - anchor.x), minSize)
        var height = max(abs(p.y - anchor.y), minSize)
        if let ratio = start.aspect.ratio, imageSize.width > 0, imageSize.height > 0 {
            let unitRatio = ratio * imageSize.height / imageSize.width
            // Follow the larger of the two drags, then fit inside the photo.
            if width / height > unitRatio { height = width / unitRatio } else { width = height * unitRatio }
            let maxWidth = p.x < anchor.x ? anchor.x : 1 - anchor.x
            let maxHeight = p.y < anchor.y ? anchor.y : 1 - anchor.y
            let scale = min(1, maxWidth / width, maxHeight / height)
            width *= scale
            height *= scale
        } else {
            width = min(width, p.x < anchor.x ? anchor.x : 1 - anchor.x)
            height = min(height, p.y < anchor.y ? anchor.y : 1 - anchor.y)
        }
        p = CGPoint(x: p.x < anchor.x ? anchor.x - width : anchor.x + width,
                    y: p.y < anchor.y ? anchor.y - height : anchor.y + height)
        result.rect = CGRect(x: min(p.x, anchor.x), y: min(p.y, anchor.y), width: width, height: height)
        return result
    }
}
