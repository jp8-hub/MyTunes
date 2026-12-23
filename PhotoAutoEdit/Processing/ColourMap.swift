import CoreGraphics
import CoreImage

/// A small copy of the photo's colours (at most 640 px), kept with the analysis so shape tools can
/// find where an arm really ends when it lies in front of the body: the person's outline can't
/// tell the arm from the torso there, the colours (skin or sleeve against the top) can.
/// Row 0 is the top; lookups take bottom-left image pixels of `imageSize`.
struct ColourMap {
    var width: Int
    var height: Int
    var pixels: [UInt8]   // RGBA
    var imageSize: CGSize

    init?(_ cgImage: CGImage) {
        let scale = min(1, 640 / CGFloat(max(cgImage.width, cgImage.height)))
        width = max(1, Int(CGFloat(cgImage.width) * scale)); height = max(1, Int(CGFloat(cgImage.height) * scale))
        imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let w = width, h = height
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        pixels = data
    }

    /// Colour at a point (0...1 RGB), or nil outside the photo.
    func colour(at p: CGPoint) -> SIMD3<Float>? {
        let x = Int(p.x / imageSize.width * CGFloat(width)), y = Int((1 - p.y / imageSize.height) * CGFloat(height))
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let o = (y * width + x) * 4
        return SIMD3(Float(pixels[o]), Float(pixels[o + 1]), Float(pixels[o + 2])) / 255
    }

    /// Average colour in a small disc.
    func average(at p: CGPoint, radius: CGFloat) -> SIMD3<Float>? {
        var sum = SIMD3<Float>(repeating: 0), n: Float = 0
        for (dx, dy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1), (0.7, 0.7), (-0.7, -0.7), (0.7, -0.7), (-0.7, 0.7)] as [(CGFloat, CGFloat)] {
            if let c = colour(at: CGPoint(x: p.x + dx * radius, y: p.y + dy * radius)) { sum += c; n += 1 }
        }
        return n > 0 ? sum / n : nil
    }

    /// How different two colours look: brightness and colour (chroma) together.
    static func difference(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let la = (a.x * 0.3 + a.y * 0.59 + a.z * 0.11), lb = (b.x * 0.3 + b.y * 0.59 + b.z * 0.11)
        let ca = a - SIMD3(repeating: la), cb = b - SIMD3(repeating: lb)
        let d = ca - cb
        return abs(la - lb) + (d * d).sum().squareRoot() * 1.6
    }

    /// Walks from `start` along `direction` while the colour stays like the start's (the same arm,
    /// skin or sleeve) and returns where it clearly changes for good (two steps in a row), or nil
    /// when it doesn't change within `maxDistance` or the arm's colour can't be told from around it.
    func edge(from start: CGPoint, direction: CGVector, maxDistance: CGFloat, radius: CGFloat) -> CGPoint? {
        let len = hypot(direction.dx, direction.dy)
        guard len > 0, let reference = average(at: start, radius: radius) else { return nil }
        let ux = direction.dx / len, uy = direction.dy / len
        let step = max(1, imageSize.width / CGFloat(width))
        var distance: CGFloat = 0
        var firstOff: CGFloat?
        while distance < maxDistance {
            distance += step
            guard let c = colour(at: CGPoint(x: start.x + ux * distance, y: start.y + uy * distance)) else { return nil }
            if Self.difference(c, reference) > 0.16 {
                if let f = firstOff, distance - f >= step * 1.5 {
                    let d = f - step / 2
                    return CGPoint(x: start.x + ux * d, y: start.y + uy * d)
                }
                if firstOff == nil { firstOff = distance }
            } else {
                firstOff = nil
            }
        }
        return nil
    }
    /// Where the colour jumps along a line: the arm's real edge, not shading across it (a lit arm
    /// can drift far from the colour at its middle without any edge). The first clear jump counts,
    /// one at least half as strong as the strongest on the way, so a seam on the far body doesn't win.
    func sharpEdge(from start: CGPoint, direction: CGVector, minDistance: CGFloat = 0, maxDistance: CGFloat) -> CGPoint? {
        let len = hypot(direction.dx, direction.dy)
        guard len > 0 else { return nil }
        let ux = direction.dx / len, uy = direction.dy / len
        let step = max(1, imageSize.width / CGFloat(width))
        var samples: [SIMD3<Float>] = []
        var distance: CGFloat = 0
        while distance <= maxDistance + step * 2 {
            guard let c = average(at: CGPoint(x: start.x + ux * distance, y: start.y + uy * distance), radius: step * 0.7) else { break }
            samples.append(c); distance += step
        }
        guard samples.count > 4 else { return nil }
        var jumps = [Float](repeating: 0, count: samples.count)
        for i in 1..<(samples.count - 1) { jumps[i] = Self.difference(samples[i + 1], samples[i - 1]) }
        let first = max(1, Int(minDistance / step))
        let last = min(samples.count - 2, Int(maxDistance / step))
        guard first <= last else { return nil }
        let strongest = jumps[first...last].max() ?? 0
        guard strongest > 0.12 else { return nil }
        for i in first...last where jumps[i] >= max(0.12, strongest * 0.5) && jumps[i] >= jumps[i - 1] && jumps[i] >= jumps[i + 1] {
            let d = CGFloat(i) * step
            return CGPoint(x: start.x + ux * d, y: start.y + uy * d)
        }
        return nil
    }
}
