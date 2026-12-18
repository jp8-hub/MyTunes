import CoreGraphics
import CoreImage

/// Draws soft white-on-black masks (for example "just the eyes") that limit
/// where an edit is applied. Coordinates are image pixels, bottom-left origin.
struct MaskPainter {
    let size: CGSize
    /// Masks are drawn smaller than the photo for speed, then scaled up.
    private let scale: CGFloat

    init(size: CGSize) {
        self.size = size
        self.scale = min(1, 1024 / max(size.width, size.height))
    }

    enum Shape {
        case ellipse(CGRect)
        case polygon([CGPoint])
    }

    /// White inside the shapes, black outside, with edges softened by `feather` pixels.
    func mask(_ shapes: [Shape], cutouts: [Shape] = [], feather: CGFloat) -> CIImage {
        let width = max(1, Int(size.width * scale))
        let height = max(1, Int(size.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        }
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))

        func draw(_ shape: Shape) {
            switch shape {
            case .ellipse(let rect):
                context.fillEllipse(in: rect)
            case .polygon(let points):
                guard points.count > 2 else { return }
                context.beginPath()
                context.addLines(between: points)
                context.closePath()
                context.fillPath()
            }
        }
        context.setFillColor(gray: 1, alpha: 1)
        shapes.forEach(draw)
        context.setFillColor(gray: 0, alpha: 1)
        cutouts.forEach(draw)

        guard let cgImage = context.makeImage() else {
            return CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        }
        let extent = CGRect(origin: .zero, size: size)
        return CIImage(cgImage: cgImage)
            .scaled(to: size)
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(feather, 0.5)))
            .cropped(to: extent)
    }
}

extension Array where Element == CGPoint {
    var center: CGPoint {
        guard !isEmpty else { return .zero }
        let sum = reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(count), y: sum.y / CGFloat(count))
    }

    var boundingBox: CGRect {
        guard let first else { return .zero }
        var rect = CGRect(origin: first, size: .zero)
        for point in dropFirst() { rect = rect.union(CGRect(origin: point, size: .zero)) }
        return rect
    }
}

extension CGRect {
    func grown(by factor: CGFloat) -> CGRect {
        insetBy(dx: -width * (factor - 1) / 2, dy: -height * (factor - 1) / 2)
    }

    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
