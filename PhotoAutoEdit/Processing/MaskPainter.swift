import CoreGraphics
import CoreImage

/// One finger stroke of the erase brush. Points are normalized 0...1 with the
/// origin at the bottom left; the width is a fraction of the photo's longer side.
struct BrushStroke: Equatable, Codable {
    var points: [CGPoint]
    var width: CGFloat
    /// An eraser stroke takes away what earlier strokes painted.
    var isEraser = false
    /// How strongly this stroke applies (0...1), for the smoothing brush.
    var strength: CGFloat = 1
}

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
        /// A soft-ended line through the points, `width` pixels thick.
        case line([CGPoint], width: CGFloat)
    }

    /// White where the brush strokes went, black elsewhere. Hard edged.
    func strokes(_ strokes: [BrushStroke]) -> CIImage {
        let width = max(1, Int(size.width * scale))
        let height = max(1, Int(size.height * scale))
        let empty = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return empty }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setStrokeColor(gray: 1, alpha: 1)
        context.setFillColor(gray: 1, alpha: 1)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        let w = CGFloat(width), h = CGFloat(height)
        for stroke in strokes where !stroke.points.isEmpty {
            let grey = stroke.isEraser ? 0 : max(0, min(1, stroke.strength))
            context.setStrokeColor(gray: grey, alpha: 1)
            context.setFillColor(gray: grey, alpha: 1)
            let line = stroke.width * max(w, h)
            let points = stroke.points.map { CGPoint(x: $0.x * w, y: $0.y * h) }
            if points.count == 1 {
                context.fillEllipse(in: CGRect(x: points[0].x - line / 2, y: points[0].y - line / 2, width: line, height: line))
            } else {
                context.setLineWidth(line)
                context.beginPath()
                context.addLines(between: points)
                context.strokePath()
            }
        }
        guard let cgImage = context.makeImage() else { return empty }
        return CIImage(cgImage: cgImage).scaled(to: size)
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
            case .line(let points, let width):
                guard points.count > 1 else { return }
                context.setLineWidth(width)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.setStrokeColor(gray: filling, alpha: 1)
                context.beginPath()
                context.addLines(between: points)
                context.strokePath()
            }
        }
        var filling: CGFloat = 1
        context.setFillColor(gray: 1, alpha: 1)
        shapes.forEach(draw)
        filling = 0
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

/// One finger push of the liquify tool: the picture under `from` is moved toward `to`.
/// Normalized photo coordinates (0...1, bottom-left origin); `radius` is a share of the longer side.
struct LiquifyPush: Equatable, Codable {
    var from: CGPoint
    var to: CGPoint
    var radius: CGFloat
    /// Reshape: moves whatever is under the finger (a thing in the room, a wall), not only the person.
    var anywhere: Bool? = nil
    /// Pushes of one finger drag share a number, so one undo takes back the whole drag.
    var drag: Int? = nil

    var movesAnything: Bool { anywhere == true }

    /// The body follows the finger: small pushes along the path. The pushes overlap (each reaches a
    /// brush around it), so each moves only a share of its step: together they move about as far as
    /// the finger did, gently, and never fold or tear.
    static func along(_ stroke: [CGPoint], radius: CGFloat, anywhere: Bool) -> [LiquifyPush] {
        guard stroke.count > 1 else { return [] }
        var list: [LiquifyPush] = []
        var start = stroke[0]
        func push(_ a: CGPoint, _ b: CGPoint) -> LiquifyPush {
            LiquifyPush(from: a, to: CGPoint(x: a.x + (b.x - a.x) * 0.3, y: a.y + (b.y - a.y) * 0.3),
                        radius: radius, anywhere: anywhere ? true : nil)
        }
        for point in stroke.dropFirst() where hypot(point.x - start.x, point.y - start.y) >= radius * 0.33 {
            list.append(push(start, point))
            start = point
        }
        if let last = stroke.last, hypot(last.x - start.x, last.y - start.y) > radius * 0.05 {
            list.append(push(start, last))
        }
        return list
    }

    /// The move as a warp, in photo pixels. Only on the person (a push that starts on the
    /// background does nothing), and never further than about half the brush, so it can't tear.
    func op(size: CGSize, mask: MaskBitmap?) -> WarpOp? {
        let start = CGPoint(x: from.x * size.width, y: from.y * size.height)
        let end = CGPoint(x: to.x * size.width, y: to.y * size.height)
        let r = max(4, radius * max(size.width, size.height))
        // On the body or just beside its edge (a finger is never exact): the person layer moves only the person.
        if !movesAnything { guard let mask, mask.contains(start) || mask.isNear(start, within: r * 0.6) else { return nil } }
        let d = CGVector(dx: end.x - start.x, dy: end.y - start.y)
        let length = hypot(d.dx, d.dy)
        guard length > 0.5 else { return nil }
        let shift = min(length, r * 0.5)
        return WarpOp.pull(start, toward: d, by: shift, inside: r, outside: r, along: r * 0.9)
    }
}
