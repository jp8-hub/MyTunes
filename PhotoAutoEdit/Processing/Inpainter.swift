import CoreGraphics
import CoreImage
import Foundation

/// Erases an area of a photo and fills it with matching texture from the rest of the
/// picture (content-aware fill). It copies small patches of real background (sky, sea,
/// sand, wall, street …) into the hole using the PatchMatch method, coarse to fine,
/// so the filled area keeps the grain and structure of its surroundings.
enum Inpainter {
    /// - Parameters:
    ///   - hole: white where the picture should be erased.
    ///   - protect: white where nothing may be painted over or copied from (the main person).
    ///   - avoid: white where nothing may be copied from (people), so no body parts end up in the fill.
    static func fill(_ image: CIImage, hole: CIImage, protect: CIImage? = nil, avoid: CIImage? = nil) -> CIImage {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 8, height > 8 else { return image }

        // 1. The hole, grown a little so outlines and shadows go too, minus the protected person.
        let maxSide = CGFloat(max(width, height))
        let grow = max(2, maxSide * 0.004)
        var holeImage = hole.cropped(to: extent)
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: grow])
        if let protect {
            let keep = protect.cropped(to: extent).applyingFilter("CIColorInvert")
            holeImage = holeImage.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: keep])
        }
        holeImage = holeImage.cropped(to: extent)
        guard let holeFull = GrayBitmap(holeImage, extent: extent) else { return image }
        let protectFull = protect.flatMap { GrayBitmap($0.cropped(to: extent), extent: extent) }
        let avoidFull = avoid.flatMap {
            GrayBitmap($0.cropped(to: extent).applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: grow]).cropped(to: extent),
                       extent: extent)
        }

        // 2. Work in a box around the hole only.
        guard let box = holeFull.bounds(threshold: 100) else { return image }
        let margin = Int(CGFloat(max(box.width, box.height)) * 0.8) + 24
        let crop = box.insetBy(dx: CGFloat(-margin), dy: CGFloat(-margin))
            .intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral
        let cx = Int(crop.minX), cy = Int(crop.minY), cw = Int(crop.width), ch = Int(crop.height)
        // `crop` is in top-left rows; Core Image needs bottom-left.
        let ciCrop = CGRect(x: extent.minX + crop.minX, y: extent.minY + CGFloat(height) - crop.maxY,
                            width: crop.width, height: crop.height)
        guard let cropBitmap = RGBABitmap(image: image, extent: ciCrop) else { return image }

        var cropHole = [Bool](repeating: false, count: cw * ch)
        var cropProtect = [Bool](repeating: false, count: cw * ch)
        for y in 0..<ch {
            for x in 0..<cw {
                let i = (cy + y) * width + (cx + x)
                cropHole[y * cw + x] = holeFull.pixels[i] > 100
                if let protectFull { cropProtect[y * cw + x] = protectFull.pixels[i] > 100 }
                if let avoidFull, avoidFull.pixels[i] > 100 { cropProtect[y * cw + x] = true }
            }
        }

        // 3. Fill at a working size, then bring the detail back at full size.
        let filled = PatchMatchFill.run(rgba: cropBitmap.pixels, width: cw, height: ch,
                                        hole: cropHole, protect: cropProtect, workingSide: 420)
        let patch = RGBABitmap(width: cw, height: ch, pixels: filled).ciImage(at: ciCrop.origin)

        // 4. Blend in with a soft edge.
        let edge = holeImage.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(1, grow * 0.6)))
            .cropped(to: extent)
        return patch.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: edge
        ]).cropped(to: image.extent)
    }
}

/// One-channel mask in memory, row 0 at the top.
struct GrayBitmap {
    var width: Int
    var height: Int
    var pixels: [UInt8]

    init?(_ image: CIImage, extent: CGRect) {
        width = Int(extent.width)
        height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }
        pixels = [UInt8](repeating: 0, count: width * height)
        let w = width
        pixels.withUnsafeMutableBytes { buffer in
            PhotoEditor.context.render(image, toBitmap: buffer.baseAddress!, rowBytes: w,
                                       bounds: extent, format: .L8, colorSpace: nil)
        }
    }

    /// Smallest box (top-left rows) around pixels brighter than `threshold`.
    func bounds(threshold: UInt8) -> CGRect? {
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where pixels[row + x] > threshold {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
}

/// Multi-scale PatchMatch inpainting (Barnes et al. 2009, Wexler et al. 2007).
enum PatchMatchFill {
    private static let radius = 3   // 7×7 patches

    private struct Level {
        var w: Int
        var h: Int
        var img: [Float]      // RGB
        var hole: [Bool]
        var blocked: [Bool]   // pixels that may not be copied from
    }

    /// Returns the RGBA pixels with the hole filled.
    static func run(rgba: [UInt8], width: Int, height: Int, hole: [Bool], protect: [Bool], workingSide: Int) -> [UInt8] {
        guard hole.contains(true) else { return rgba }
        let scale = min(1, Double(workingSide) / Double(max(width, height)))
        let w = max(8, Int((Double(width) * scale).rounded()))
        let h = max(8, Int((Double(height) * scale).rounded()))

        // Working copy.
        var base = Level(w: w, h: h, img: [Float](repeating: 0, count: w * h * 3),
                         hole: [Bool](repeating: false, count: w * h), blocked: [Bool](repeating: false, count: w * h))
        let sx = Double(width) / Double(w), sy = Double(height) / Double(h)
        for y in 0..<h {
            let y0 = Int(Double(y) * sy), y1 = max(y0 + 1, min(height, Int(Double(y + 1) * sy)))
            for x in 0..<w {
                let x0 = Int(Double(x) * sx), x1 = max(x0 + 1, min(width, Int(Double(x + 1) * sx)))
                var r: Float = 0, g: Float = 0, b: Float = 0, n: Float = 0
                var anyHole = false, anyProtect = false
                for yy in y0..<y1 {
                    for xx in x0..<x1 {
                        let i = yy * width + xx
                        if hole[i] { anyHole = true; continue }
                        if protect[i] { anyProtect = true }
                        r += Float(rgba[i * 4]); g += Float(rgba[i * 4 + 1]); b += Float(rgba[i * 4 + 2]); n += 1
                    }
                }
                let o = y * w + x
                base.hole[o] = anyHole
                base.blocked[o] = anyHole || anyProtect
                if n > 0 { base.img[o * 3] = r / n; base.img[o * 3 + 1] = g / n; base.img[o * 3 + 2] = b / n }
            }
        }

        // Pyramid, fine to coarse.
        var levels = [base]
        while let last = levels.last, min(last.w, last.h) / 2 >= 14, levels.count < 8 {
            let next = downsample(last)
            // Stop when there is too little left to copy from at the smaller size.
            let holeCount = next.hole.filter { $0 }.count
            guard validSources(next).list.count >= max(120, holeCount) else { break }
            levels.append(next)
        }

        // Coarsest level: rough fill, then refine.
        var nnf: [Int32] = []
        for index in stride(from: levels.count - 1, through: 0, by: -1) {
            var level = levels[index]
            if index == levels.count - 1 {
                roughFill(&level)
                nnf = randomNNF(level)
                onionPeel(&level, nnf: &nnf)
            } else {
                nnf = upsampleNNF(nnf, from: levels[index + 1], to: level)
                vote(&level, nnf: nnf)
            }
            let emIterations = index == levels.count - 1 ? 12 : (index == 0 ? 3 : (index == 1 ? 4 : 6))
            for _ in 0..<emIterations {
                patchMatch(level, nnf: &nnf, iterations: 2)
                vote(&level, nnf: nnf)
            }
            levels[index] = level
        }

        let work = levels[0]
        var out = rgba
        if w == width && h == height {
            for i in 0..<(w * h) where hole[i] {
                out[i * 4] = clampByte(work.img[i * 3]); out[i * 4 + 1] = clampByte(work.img[i * 3 + 1])
                out[i * 4 + 2] = clampByte(work.img[i * 3 + 2]); out[i * 4 + 3] = 255
            }
            return out
        }

        // Full size: copy real pixels using the matches found at working size, so the
        // fill keeps full detail instead of looking blurry.
        let fx = Double(w) / Double(width), fy = Double(h) / Double(height)
        for y in 0..<height {
            for x in 0..<width where hole[y * width + x] {
                let qx = (Double(x) + 0.5) * fx - 0.5, qy = (Double(y) + 0.5) * fy - 0.5
                let x0 = max(0, min(w - 1, Int(floor(qx)))), y0 = max(0, min(h - 1, Int(floor(qy))))
                let tx = max(0, min(1, qx - Double(x0))), ty = max(0, min(1, qy - Double(y0)))
                var acc = [Double](repeating: 0, count: 3)
                var weightSum = 0.0
                for (dx, dy, wgt) in [(0, 0, (1 - tx) * (1 - ty)), (1, 0, tx * (1 - ty)), (0, 1, (1 - tx) * ty), (1, 1, tx * ty)] {
                    let gx = min(w - 1, x0 + dx), gy = min(h - 1, y0 + dy)
                    let t = gy * w + gx
                    guard wgt > 0, nnf[t] >= 0 else { continue }
                    let s = Int(nnf[t])
                    let offX = Double(s % w - gx) / fx, offY = Double(s / w - gy) / fy
                    let px = max(0, min(width - 1, Int((Double(x) + offX).rounded())))
                    let py = max(0, min(height - 1, Int((Double(y) + offY).rounded())))
                    let i = py * width + px
                    let src: (Double, Double, Double)
                    if hole[i] {
                        let wi = s * 3
                        src = (Double(work.img[wi]), Double(work.img[wi + 1]), Double(work.img[wi + 2]))
                    } else {
                        src = (Double(rgba[i * 4]), Double(rgba[i * 4 + 1]), Double(rgba[i * 4 + 2]))
                    }
                    acc[0] += src.0 * wgt; acc[1] += src.1 * wgt; acc[2] += src.2 * wgt
                    weightSum += wgt
                }
                let o = (y * width + x) * 4
                if weightSum > 0 {
                    out[o] = clampByte(Float(acc[0] / weightSum)); out[o + 1] = clampByte(Float(acc[1] / weightSum))
                    out[o + 2] = clampByte(Float(acc[2] / weightSum))
                } else {
                    let wi = (y0 * w + x0) * 3
                    out[o] = clampByte(work.img[wi]); out[o + 1] = clampByte(work.img[wi + 1]); out[o + 2] = clampByte(work.img[wi + 2])
                }
                out[o + 3] = 255
            }
        }
        return out
    }

    @inline(__always) private static func clampByte(_ v: Float) -> UInt8 { UInt8(max(0, min(255, v + 0.5))) }

    private static func downsample(_ fine: Level) -> Level {
        let w = max(1, fine.w / 2), h = max(1, fine.h / 2)
        var level = Level(w: w, h: h, img: [Float](repeating: 0, count: w * h * 3),
                          hole: [Bool](repeating: false, count: w * h), blocked: [Bool](repeating: false, count: w * h))
        for y in 0..<h {
            for x in 0..<w {
                var r: Float = 0, g: Float = 0, b: Float = 0, n: Float = 0
                var anyHole = false, anyBlocked = false
                for dy in 0..<2 {
                    for dx in 0..<2 {
                        let fxp = min(fine.w - 1, x * 2 + dx), fyp = min(fine.h - 1, y * 2 + dy)
                        let i = fyp * fine.w + fxp
                        if fine.hole[i] { anyHole = true; continue }
                        if fine.blocked[i] { anyBlocked = true }
                        r += fine.img[i * 3]; g += fine.img[i * 3 + 1]; b += fine.img[i * 3 + 2]; n += 1
                    }
                }
                let o = y * w + x
                level.hole[o] = anyHole
                level.blocked[o] = anyHole || anyBlocked
                if n > 0 { level.img[o * 3] = r / n; level.img[o * 3 + 1] = g / n; level.img[o * 3 + 2] = b / n }
            }
        }
        return level
    }

    /// Coarsest level: fills the hole ring by ring from its edge inwards. Each pixel
    /// takes the centre of the patch that best matches what is already known around it,
    /// so structure (a horizon, a wall edge) continues into the hole.
    private static func onionPeel(_ level: inout Level, nnf: inout [Int32]) {
        let w = level.w, h = level.h, r = radius
        let (valid, list) = validSources(level)
        guard !list.isEmpty else { return }
        var rng = SplitMix(seed: 5)
        var known = level.hole.map { !$0 }
        var remaining = level.hole.filter { $0 }.count
        let reach = Float(max(w, h)) * 0.25
        let nearness = Float(3 * 100) / (reach * reach)
        while remaining > 0 {
            // This ring: hole pixels that touch something known.
            var ring: [Int] = []
            for y in 0..<h {
                for x in 0..<w where !known[y * w + x] {
                    var touches = false
                    for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                        let nx = x + dx, ny = y + dy
                        if nx >= 0, ny >= 0, nx < w, ny < h, known[ny * w + nx] { touches = true; break }
                    }
                    if touches { ring.append(y * w + x) }
                }
            }
            if ring.isEmpty { break }
            for t in ring {
                let tx = t % w, ty = t / w
                var best = -1
                var bestCost = Float.infinity
                // Candidates: what the already-filled neighbours copied (shifted), nearby
                // sources, and a random sample from everywhere.
                var candidates: [Int] = []
                for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, 1), (-1, 1), (1, -1)] {
                    let nx = tx + dx, ny = ty + dy
                    guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                    let n = Int(nnf[ny * w + nx])
                    guard known[ny * w + nx], level.hole[ny * w + nx], n >= 0 else { continue }
                    let sx = n % w - dx, sy = n / w - dy
                    if sx >= 0, sy >= 0, sx < w, sy < h, valid[sy * w + sx] { candidates.append(sy * w + sx) }
                }
                for _ in 0..<60 { candidates.append(Int(list[Int(rng.next() % UInt64(list.count))])) }
                let local = max(4, max(w, h) / 6)
                for _ in 0..<40 {
                    let sx = tx + Int(rng.next() % UInt64(2 * local + 1)) - local
                    let sy = ty + Int(rng.next() % UInt64(2 * local + 1)) - local
                    if sx >= 0, sy >= 0, sx < w, sy < h, valid[sy * w + sx] { candidates.append(sy * w + sx) }
                }
                for s in candidates {
                    let sx = s % w, sy = s / w
                    var sum: Float = 0, count: Float = 0
                    for dy in -r...r {
                        let py = ty + dy
                        guard py >= 0, py < h else { continue }
                        for dx in -r...r {
                            let px = tx + dx
                            guard px >= 0, px < w, known[py * w + px] else { continue }
                            let ti = (py * w + px) * 3, si = ((sy + dy) * w + (sx + dx)) * 3
                            let a = level.img[ti] - level.img[si], b = level.img[ti + 1] - level.img[si + 1]
                            let c = level.img[ti + 2] - level.img[si + 2]
                            sum += a * a + b * b + c * c
                            count += 1
                        }
                    }
                    guard count > 0 else { continue }
                    // Up or down costs much more than sideways: scenes are layered (sky, sea, sand), and
                    // copying from another height makes sand climb into the sea.
                    let cost = sum / count + nearness * Float((sx - tx) * (sx - tx) + 6 * (sy - ty) * (sy - ty))
                    if cost < bestCost { bestCost = cost; best = s }
                }
                if best >= 0 {
                    level.img[t * 3] = level.img[best * 3]
                    level.img[t * 3 + 1] = level.img[best * 3 + 1]
                    level.img[t * 3 + 2] = level.img[best * 3 + 2]
                    nnf[t] = Int32(best)
                }
            }
            for t in ring { known[t] = true }
            remaining -= ring.count
        }
    }

    /// Fills the hole from its edges inwards with the average of known neighbours.
    private static func roughFill(_ level: inout Level) {
        let w = level.w, h = level.h
        var known = level.hole.map { !$0 }
        var remaining = known.filter { !$0 }.count
        while remaining > 0 {
            var next = known
            var changed = 0
            for y in 0..<h {
                for x in 0..<w where !known[y * w + x] {
                    var r: Float = 0, g: Float = 0, b: Float = 0, n: Float = 0
                    for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, 1), (-1, 1), (1, -1)] {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h, known[ny * w + nx] else { continue }
                        let i = (ny * w + nx) * 3
                        r += level.img[i]; g += level.img[i + 1]; b += level.img[i + 2]; n += 1
                    }
                    if n > 0 {
                        let o = (y * w + x) * 3
                        level.img[o] = r / n; level.img[o + 1] = g / n; level.img[o + 2] = b / n
                        next[y * w + x] = true
                        changed += 1
                    }
                }
            }
            known = next
            remaining -= changed
            if changed == 0 { break }
        }
    }

    /// Patch centres that may be copied from: completely inside the picture and away from the hole.
    private static func validSources(_ level: Level) -> (isValid: [Bool], list: [Int32]) {
        let w = level.w, h = level.h, r = radius
        // Summed-area table of blocked pixels.
        var sat = [Int32](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var rowSum: Int32 = 0
            for x in 0..<w {
                rowSum += level.blocked[y * w + x] ? 1 : 0
                sat[(y + 1) * (w + 1) + (x + 1)] = sat[y * (w + 1) + (x + 1)] + rowSum
            }
        }
        var valid = [Bool](repeating: false, count: w * h)
        var list: [Int32] = []
        guard w > 2 * r, h > 2 * r else { return (valid, list) }
        for y in r..<(h - r) {
            for x in r..<(w - r) {
                let x0 = x - r, y0 = y - r, x1 = x + r + 1, y1 = y + r + 1
                let blocked = sat[y1 * (w + 1) + x1] - sat[y0 * (w + 1) + x1] - sat[y1 * (w + 1) + x0] + sat[y0 * (w + 1) + x0]
                if blocked == 0 {
                    valid[y * w + x] = true
                    list.append(Int32(y * w + x))
                }
            }
        }
        return (valid, list)
    }

    /// Pixels whose patch touches the hole.
    private static func targets(_ level: Level) -> [Bool] {
        let w = level.w, h = level.h, r = radius
        var result = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w where level.hole[y * w + x] {
                for yy in max(0, y - r)...min(h - 1, y + r) {
                    for xx in max(0, x - r)...min(w - 1, x + r) { result[yy * w + xx] = true }
                }
            }
        }
        return result
    }

    private static func randomNNF(_ level: Level) -> [Int32] {
        let (_, list) = validSources(level)
        let isTarget = targets(level)
        var nnf = [Int32](repeating: -1, count: level.w * level.h)
        guard !list.isEmpty else { return nnf }
        var rng = SplitMix(seed: 7)
        for i in 0..<nnf.count where isTarget[i] { nnf[i] = list[Int(rng.next() % UInt64(list.count))] }
        return nnf
    }

    private static func upsampleNNF(_ coarseNNF: [Int32], from coarse: Level, to fine: Level) -> [Int32] {
        let (valid, list) = validSources(fine)
        let isTarget = targets(fine)
        var nnf = [Int32](repeating: -1, count: fine.w * fine.h)
        guard !list.isEmpty else { return nnf }
        var rng = SplitMix(seed: 11)
        for y in 0..<fine.h {
            for x in 0..<fine.w where isTarget[y * fine.w + x] {
                let cxp = min(coarse.w - 1, x / 2), cyp = min(coarse.h - 1, y / 2)
                let c = Int(coarseNNF[cyp * coarse.w + cxp])
                var chosen = -1
                if c >= 0 {
                    let sx = (c % coarse.w) * 2 + (x - cxp * 2), sy = (c / coarse.w) * 2 + (y - cyp * 2)
                    if sx >= 0, sy >= 0, sx < fine.w, sy < fine.h, valid[sy * fine.w + sx] { chosen = sy * fine.w + sx }
                }
                nnf[y * fine.w + x] = chosen >= 0 ? Int32(chosen) : list[Int(rng.next() % UInt64(list.count))]
            }
        }
        return nnf
    }

    /// Patch distance: target patch (clamped at the picture's border) against a source patch.
    @inline(__always)
    private static func distance(_ img: UnsafePointer<Float>, w: Int, h: Int, tx: Int, ty: Int,
                                 sx: Int, sy: Int, limit: Float) -> Float {
        let r = radius
        var sum: Float = 0
        for dy in -r...r {
            let ty2 = min(max(ty + dy, 0), h - 1)
            let sRow = (sy + dy) * w
            let tRow = ty2 * w
            for dx in -r...r {
                let tx2 = min(max(tx + dx, 0), w - 1)
                let ti = (tRow + tx2) * 3, si = (sRow + sx + dx) * 3
                let a = img[ti] - img[si], b = img[ti + 1] - img[si + 1], c = img[ti + 2] - img[si + 2]
                sum += a * a + b * b + c * c
            }
            if sum > limit { return sum }
        }
        return sum
    }

    private static func patchMatch(_ level: Level, nnf: inout [Int32], iterations: Int) {
        let w = level.w, h = level.h
        let (valid, list) = validSources(level)
        guard !list.isEmpty else { return }
        let isTarget = targets(level)
        var order: [Int] = []
        for i in 0..<(w * h) where isTarget[i] { order.append(i) }
        var dist = [Float](repeating: .infinity, count: w * h)
        var rng = SplitMix(seed: 23)
        // Prefer copying from nearby: far-away patches pay a small extra cost, as if
        // each colour value were ~10 levels off when a quarter of the picture away.
        let reach = Float(max(w, h)) * 0.25
        let nearness = Float((2 * radius + 1) * (2 * radius + 1) * 3) * 100 / (reach * reach)

        level.img.withUnsafeBufferPointer { imgBuffer in
            let img = imgBuffer.baseAddress!
            for t in order where nnf[t] >= 0 {
                let s = Int(nnf[t])
                let ddx = s % w - t % w, ddy = s / w - t / w
                dist[t] = distance(img, w: w, h: h, tx: t % w, ty: t / w, sx: s % w, sy: s / w, limit: .infinity)
                    + nearness * Float(ddx * ddx + 6 * ddy * ddy)
            }
            for iteration in 0..<iterations {
                let forward = iteration % 2 == 0
                let step = forward ? -1 : 1
                for k in 0..<order.count {
                    let t = order[forward ? k : order.count - 1 - k]
                    let tx = t % w, ty = t / w
                    var best = Int(nnf[t])
                    var bestDist = dist[t]

                    func consider(_ sx: Int, _ sy: Int) {
                        guard sx >= 0, sy >= 0, sx < w, sy < h else { return }
                        let s = sy * w + sx
                        guard valid[s], s != best else { return }
                        let penalty = nearness * Float((sx - tx) * (sx - tx) + 6 * (sy - ty) * (sy - ty))
                        guard penalty < bestDist else { return }
                        let d = distance(img, w: w, h: h, tx: tx, ty: ty, sx: sx, sy: sy, limit: bestDist - penalty) + penalty
                        if d < bestDist { bestDist = d; best = s }
                    }

                    // Propagation from the neighbours already visited.
                    let nx = tx + step, ny = ty + step
                    if nx >= 0, nx < w, nnf[ty * w + nx] >= 0 {
                        let s = Int(nnf[ty * w + nx]); consider(s % w - step, s / w)
                    }
                    if ny >= 0, ny < h, nnf[ny * w + tx] >= 0 {
                        let s = Int(nnf[ny * w + tx]); consider(s % w, s / w - step)
                    }
                    // Random search around the best match, in shrinking windows.
                    var searchRadius = max(w, h)
                    while searchRadius >= 1 {
                        let bx = best >= 0 ? best % w : tx, by = best >= 0 ? best / w : ty
                        let rx = bx + Int(rng.next() % UInt64(2 * searchRadius + 1)) - searchRadius
                        let ry = by + Int(rng.next() % UInt64(2 * searchRadius + 1)) - searchRadius
                        consider(rx, ry)
                        searchRadius /= 2
                    }
                    // A few completely random tries help escape bad areas.
                    let s = Int(list[Int(rng.next() % UInt64(list.count))])
                    consider(s % w, s / w)

                    nnf[t] = Int32(best)
                    dist[t] = bestDist
                }
            }
        }
    }

    /// Every hole pixel becomes the weighted average of what the overlapping patches say it should be.
    private static func vote(_ level: inout Level, nnf: [Int32]) {
        let w = level.w, h = level.h, r = radius
        let patchArea = Float((2 * r + 1) * (2 * r + 1))
        // Weigh good matches more, so the fill stays sharp.
        var distances: [Float] = []
        let isTarget = targets(level)
        let snapshot = level.img
        snapshot.withUnsafeBufferPointer { imgBuffer in
            let img = imgBuffer.baseAddress!
            for t in 0..<(w * h) where isTarget[t] && nnf[t] >= 0 {
                let s = Int(nnf[t])
                distances.append(distance(img, w: w, h: h, tx: t % w, ty: t / w, sx: s % w, sy: s / w, limit: .infinity) / patchArea)
            }
        }
        guard !distances.isEmpty else { return }
        let sortedDistances = distances.sorted()
        let sigma2 = max(1, sortedDistances[Int(Double(sortedDistances.count - 1) * 0.25)])

        var acc = [Float](repeating: 0, count: w * h * 3)
        var weights = [Float](repeating: 0, count: w * h)
        var k = 0
        for t in 0..<(w * h) where isTarget[t] && nnf[t] >= 0 {
            let s = Int(nnf[t])
            let weight = expf(-distances[k] / (2 * sigma2))
            k += 1
            let tx = t % w, ty = t / w, sx = s % w, sy = s / w
            for dy in -r...r {
                let py = ty + dy
                guard py >= 0, py < h else { continue }
                for dx in -r...r {
                    let px = tx + dx
                    guard px >= 0, px < w else { continue }
                    let p = py * w + px
                    guard level.hole[p] else { continue }
                    let si = ((sy + dy) * w + (sx + dx)) * 3
                    acc[p * 3] += snapshot[si] * weight
                    acc[p * 3 + 1] += snapshot[si + 1] * weight
                    acc[p * 3 + 2] += snapshot[si + 2] * weight
                    weights[p] += weight
                }
            }
        }
        for p in 0..<(w * h) where level.hole[p] && weights[p] > 0 {
            level.img[p * 3] = acc[p * 3] / weights[p]
            level.img[p * 3 + 1] = acc[p * 3 + 1] / weights[p]
            level.img[p * 3 + 2] = acc[p * 3 + 2] / weights[p]
        }
    }
}

/// Small, fast, repeatable random numbers.
struct SplitMix {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49EB_1331_11EB
        return z ^ (z >> 31)
    }
}
