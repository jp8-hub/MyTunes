import CoreGraphics
import CoreImage
import Foundation

/// One local "liquify" move. All positions are image pixels with the origin at the
/// bottom left (the same as Core Image).
struct WarpOp {
    enum Kind {
        /// Moves the picture around `center` by `shift` pixels along `direction`,
        /// fading out smoothly. Used to pull an outline in or push it out.
        case push(direction: CGVector, shift: CGFloat)
        /// Magnifies (positive) or shrinks (negative) the picture around `center`. `strength` -0.35...0.5.
        case magnify(strength: CGFloat)
    }

    var kind: Kind
    var center: CGPoint
    /// How far the move reaches along the move direction, on the inner side.
    var reachInside: CGFloat
    /// How far the move reaches along the move direction, on the outer side (behind the outline).
    var reachOutside: CGFloat
    /// How far the move reaches sideways (along the outline).
    var reachAlong: CGFloat

    /// Pull an outline point inwards (`direction` points into the body).
    static func pull(_ edge: CGPoint, toward direction: CGVector, by shift: CGFloat,
                     inside: CGFloat, outside: CGFloat, along: CGFloat) -> WarpOp {
        WarpOp(kind: .push(direction: direction.normalized, shift: shift), center: edge,
               reachInside: inside, reachOutside: outside, reachAlong: along)
    }

    /// Bounding box the move can affect, in bottom-left pixels.
    var bounds: CGRect {
        let r = max(reachInside, reachOutside, reachAlong) * 3
        return CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
    }
}

/// Stretches the legs: a vertical, row-by-row re-mapping that keeps the photo's size.
/// Rows between `footY` and `hipY` get taller; the space comes from above the head
/// and below the feet. Bottom-left pixels.
struct LegStretch {
    var footY: CGFloat
    var hipY: CGFloat
    var headTopY: CGFloat
    var amount: CGFloat   // 0...1

    /// For an output row, the source row to read (bottom-left).
    func sourceY(forOutput y: CGFloat, height: CGFloat) -> CGFloat {
        let legLength = hipY - footY
        guard legLength > 1 else { return y }
        let wanted = legLength * 0.12 * amount
        let fromTop = min(wanted, max(0, (height - headTopY) * 0.6))
        let fromBottom = min(wanted - fromTop, max(0, footY * 0.6))
        let gained = fromTop + fromBottom
        guard gained > 0.5 else { return y }
        // Knots: output -> source.
        let outFoot = footY - fromBottom
        let outHip = outFoot + legLength + gained
        let outHead = headTopY + fromTop
        if y <= outFoot { return outFoot > 0 ? y * footY / outFoot : y }
        if y <= outHip { return footY + (y - outFoot) * legLength / (outHip - outFoot) }
        if y <= outHead { return y - fromTop }
        let topOut = height - outHead
        return topOut > 0 ? headTopY + (y - outHead) * (height - headTopY) / topOut : y
    }
}

/// Everything that moves pixels around (as opposed to changing their colour).
struct WarpPlan {
    var ops: [WarpOp] = []
    var legs: LegStretch?
    /// Where the people are. With it, only people move: the background stays exactly
    /// where it was, and a strip that a slimmer body uncovers is filled from the background next to it.
    var mask: MaskBitmap?

    var isEmpty: Bool { ops.isEmpty && legs == nil }

    /// The largest distance any pixel is moved, in pixels (about): a tool whose plan moves next to
    /// nothing is not offered, since a slider that changes nothing visible looks broken.
    var strongestMove: CGFloat {
        let moves = ops.map { op -> CGFloat in
            switch op.kind {
            case .push(_, let shift): return abs(shift)
            case .magnify(let strength): return abs(strength) * op.reachInside * 0.6
            }
        }
        return max(moves.max() ?? 0, legs == nil ? 0 : 100)
    }
}

/// Applies a `WarpPlan` on the CPU. Moves pixels without zooming or cropping
/// the photo: everything outside the moved areas stays exactly where it was.
enum Warper {
    /// Only the Mac test harness turns this off, to compare with the old behaviour.
    nonisolated(unsafe) static var keepsBackground = true

    /// Set when the last warp was toned down or left out because it would have changed the
    /// background (the safety net; with a person mask this should never happen).
    /// Whether the last `apply` on this thread had to tone shape edits down. Per thread, so the
    /// draft and the sharp preview, rendered at the same time, never mix up their answers.
    static var lastLimited: Bool {
        get { Thread.current.threadDictionary["MyTune.warperLimited"] as? Bool ?? false }
        set { Thread.current.threadDictionary["MyTune.warperLimited"] = newValue }
    }

    /// Safety net: a shape edit may move the person, never the room. When a result changes more
    /// than 1 % of the background, the edit is tried at half strength, and otherwise left out.
    /// The user's own reshape pushes: they move whatever is under the finger, background included,
    /// exactly where the finger went and nowhere else (no person layer, no check).
    static func applyFree(_ plan: WarpPlan, to image: CIImage) -> CIImage {
        plan.ops.isEmpty ? image : applyUnchecked(plan, to: image)
    }

    static func apply(_ plan: WarpPlan, to image: CIImage) -> CIImage {
        lastLimited = false
        guard !plan.isEmpty else { return image }
        // No person outline: no way to keep the background still, so no body or leg moves at all.
        guard plan.mask != nil || !keepsBackground else {
            var facesOnly = plan
            facesOnly.legs = nil
            return facesOnly.ops.isEmpty ? image : applyUnchecked(facesOnly, to: image)
        }
        let result = applyChecked(plan, to: image)
        return result
    }

    private static func applyChecked(_ plan: WarpPlan, to image: CIImage) -> CIImage {
        let first = applyUnchecked(plan, to: image)
        guard let mask = plan.mask, keepsBackground else { return first }
        // Only where the moves reach can anything change (the whole photo for longer legs).
        var area: CGRect? = nil
        if plan.legs == nil {
            var reach = CGRect.null
            for op in plan.ops { reach = reach.union(op.bounds) }
            area = reach.offsetBy(dx: image.extent.minX, dy: image.extent.minY).insetBy(dx: -8, dy: -8)
        }
        let changed = backgroundChange(image, first, mask: mask, within: area)
        if changed <= 0.01 { return first }
        var half = plan
        half.ops = plan.ops.map { op in
            var o = op
            if case .push(let d, let shift) = op.kind { o.kind = .push(direction: d, shift: shift / 2) }
            if case .magnify(let k) = op.kind { o.kind = .magnify(strength: k / 2) }
            return o
        }
        half.legs = plan.legs.map { var l = $0; l.amount /= 2; return l }
        let second = applyUnchecked(half, to: image)
        let changedHalf = backgroundChange(image, second, mask: mask, within: area)
        lastLimited = true
        Diag.log(String(format: "Safety net: shape edits changed %.1f%% of the background; half strength %.1f%%", changed * 100, changedHalf * 100))
        return changedHalf <= 0.01 ? second : image
    }

    /// Share of background pixels (well away from any person) that changed visibly. Both images
    /// are read at full size (shrinking them first would itself change pixels) and checked on a grid.
    static func backgroundChange(_ a: CIImage, _ b: CIImage, mask: MaskBitmap, within area: CGRect? = nil) -> Double {
        let full = a.extent.integral
        let extent = (area ?? full).intersection(full).integral
        guard !extent.isNull, extent.width > 8, extent.height > 8,
              let pa = RGBABitmap(image: a, extent: extent), let pb = RGBABitmap(image: b, extent: extent) else { return 0 }
        let local = CGRect(x: extent.minX - full.minX, y: extent.minY - full.minY, width: extent.width, height: extent.height)
        return backgroundChange(pa, pb, mask: extent == full ? mask : mask.cropped(to: local))
    }

    static func backgroundChange(_ pa: RGBABitmap, _ pb: RGBABitmap, mask: MaskBitmap) -> Double {
        let w = pa.width, h = pa.height
        guard pb.width == w, pb.height == h else { return 1 }
        let step = max(1, max(w, h) / 320)
        let r = Float(w) * 0.03
        var total = 0, changed = 0
        for y in stride(from: step / 2, to: h, by: step) {
            for x in stride(from: step / 2, to: w, by: step) {
                let fx = Float(x) + 0.5, fy = Float(y) + 0.5
                var near = false
                for (ox, oy) in [(0, 0), (r, 0), (-r, 0), (0, r), (0, -r)] as [(Float, Float)]
                where mask.sample(x: fx + ox, y: fy + oy, imageWidth: w, imageHeight: h) > 0.1 { near = true; break }
                if near { continue }
                total += 1
                let o = (y * w + x) * 4
                let d = abs(Int(pa.pixels[o]) - Int(pb.pixels[o])) + abs(Int(pa.pixels[o + 1]) - Int(pb.pixels[o + 1]))
                    + abs(Int(pa.pixels[o + 2]) - Int(pb.pixels[o + 2]))
                if d > 40 { changed += 1 }
            }
        }
        return total > 50 ? Double(changed) / Double(total) : 0
    }

    static func applyUnchecked(_ plan: WarpPlan, to image: CIImage) -> CIImage {
        guard !plan.isEmpty else { return image }
        var plan = plan
        if !keepsBackground { plan.mask = nil }
        let extent = image.extent.integral
        if plan.legs == nil {
            // Only the part of the photo the moves reach is turned into pixels and back: much faster
            // than the whole photo, so slider changes show sharp right away.
            var region = CGRect.null
            for op in plan.ops { region = region.union(op.bounds) }
            region = region.offsetBy(dx: extent.minX, dy: extent.minY).insetBy(dx: -8, dy: -8).intersection(extent).integral
            guard !region.isNull, region.width > 2, region.height > 2 else { return image }
            if region.width * region.height < extent.width * extent.height * 0.8 {
                let shift = CGAffineTransform(translationX: -(region.minX - extent.minX), y: -(region.minY - extent.minY))
                let ops = plan.ops.map { op -> WarpOp in var o = op; o.center = op.center.applying(shift); return o }
                let local = CGRect(x: region.minX - extent.minX, y: region.minY - extent.minY, width: region.width, height: region.height)
                guard let part = RGBABitmap(image: image, extent: region) else { return image }
                let warped = warpLocal(part, ops: ops, mask: plan.mask?.cropped(to: local))
                return warped.onlyChanges(from: part).ciImage(at: region.origin).composited(over: image).cropped(to: image.extent)
            }
        }
        guard let original = RGBABitmap(image: image, extent: extent) else { return image }
        var bitmap = original
        if !plan.ops.isEmpty { bitmap = warpLocal(bitmap, ops: plan.ops, mask: plan.mask) }
        if let legs = plan.legs { bitmap = stretchRows(bitmap, legs: legs, mask: plan.mask) }
        // Pixels that didn't move come from the photo itself, so bright (HDR) colours stay exactly as they were.
        return bitmap.onlyChanges(from: original).ciImage(at: extent.origin).composited(over: image).cropped(to: image.extent)
    }

    /// Backward mapping: every output pixel reads the source at `p + displacement(p)`.
    private static func warpLocal(_ source: RGBABitmap, ops: [WarpOp], mask: MaskBitmap?) -> RGBABitmap {
        let w = source.width, h = source.height
        let full = CGRect(x: 0, y: 0, width: w, height: h)
        var region = CGRect.null
        for op in ops { region = region.union(op.bounds) }
        // Convert to top-left rows.
        region = CGRect(x: region.minX, y: CGFloat(h) - region.maxY, width: region.width, height: region.height)
            .intersection(full).integral
        guard !region.isNull, region.width > 0, region.height > 0 else { return source }
        let rx = Int(region.minX), ry = Int(region.minY), rw = Int(region.width), rh = Int(region.height)

        var dx = [Float](repeating: 0, count: rw * rh)
        var dy = [Float](repeating: 0, count: rw * rh)
        for op in ops {
            // Op in top-left coordinates.
            let cx = Float(op.center.x), cy = Float(CGFloat(h) - op.center.y)
            let opBox = CGRect(x: op.bounds.minX, y: CGFloat(h) - op.bounds.maxY,
                               width: op.bounds.width, height: op.bounds.height).intersection(region).integral
            guard !opBox.isNull, opBox.width > 0 else { continue }
            let x0 = Int(opBox.minX), x1 = Int(opBox.maxX), y0 = Int(opBox.minY), y1 = Int(opBox.maxY)
            switch op.kind {
            case .push(let direction, let shift):
                let nx = Float(direction.dx), ny = Float(-direction.dy)   // flip y for top-left rows
                let tx = -ny, ty = nx
                let inside = Float(max(op.reachInside, 1)), outside = Float(max(op.reachOutside, 1))
                let along = Float(max(op.reachAlong, 1))
                // Keep the move smaller than the reach so the picture never folds over.
                let limit = 0.75 * min(inside, outside)
                let s = max(-limit, min(Float(shift), limit))
                for y in y0..<y1 {
                    let py = Float(y) + 0.5 - cy
                    var index = (y - ry) * rw + (x0 - rx)
                    for x in x0..<x1 {
                        let px = Float(x) + 0.5 - cx
                        let a = px * nx + py * ny       // >0: inside the body
                        let b = px * tx + py * ty
                        let reach = a > 0 ? inside : outside
                        let e = (a * a) / (2 * reach * reach) + (b * b) / (2 * along * along)
                        // A bell like exp(-e) near the edge, but it ends (at 2.45 reaches): the top, the
                        // body or the room a little further away doesn't move at all.
                        if e < 3 {
                            let q = 1 - e / 3
                            let f = s * q * q * q
                            dx[index] -= nx * f
                            dy[index] -= ny * f
                        }
                        index += 1
                    }
                }
            case .magnify(let strength):
                let k = Float(min(max(strength, -0.35), 0.5))
                let sigma = Float(max(op.reachInside, 1))
                for y in y0..<y1 {
                    let py = Float(y) + 0.5 - cy
                    var index = (y - ry) * rw + (x0 - rx)
                    for x in x0..<x1 {
                        let px = Float(x) + 0.5 - cx
                        let e = (px * px + py * py) / (2 * sigma * sigma)
                        if e < 9 {
                            let f = k * expf(-e)
                            dx[index] -= px * f
                            dy[index] -= py * f
                        }
                        index += 1
                    }
                }
            }
        }

        var output = source
        // About one mask pixel, in photo pixels: how far the AI outline can be off.
        let edgeSlack: Float = mask.map { max(2, Float(w) / Float(max($0.width, 1)) * 1.5) } ?? 2
        source.pixels.withUnsafeBufferPointer { src in
            output.pixels.withUnsafeMutableBufferPointer { dstBuffer in
                // Rows in parallel bands: every output pixel is written by one band only (it reads the
                // untouched source), so the result is the same, on all of the phone's cores.
                nonisolated(unsafe) let dst = dstBuffer
                let bands = max(1, min(rh / 32, ProcessInfo.processInfo.activeProcessorCount * 2))
                DispatchQueue.concurrentPerform(iterations: bands) { band in
                for y in (rh * band / bands)..<(rh * (band + 1) / bands) {
                    for x in 0..<rw {
                        let i = y * rw + x
                        let gxf = Float(rx + x), gyf = Float(ry + y)
                        let border = min(gxf, gyf, Float(w - 1) - gxf, Float(h - 1) - gyf)
                        // Near the border, shrink the move to at most half the distance to it, so
                        // nothing is read from outside the photo and nothing gets smeared.
                        let length = (dx[i] * dx[i] + dy[i] * dy[i]).squareRoot()
                        let k = length > 0 ? min(1, max(0, border) * 0.5 / length) : 0
                        let ox = dx[i] * k, oy = dy[i] * k
                        if ox * ox + oy * oy < 0.0004 { continue }
                        let gx = rx + x, gy = ry + y
                        let sx = Float(gx) + ox, sy = Float(gy) + oy
                        let o = (gy * w + gx) * 4
                        guard let mask else {
                            // Free moves (Reshape by hand): read at the pixel centre (+0.5, no half-pixel blend
                            // of two pixels) with a sharper cubic read, so pushed parts stay as crisp as the photo.
                            sampleLanczos(src, width: w, height: h, x: sx + 0.5, y: sy + 0.5, into: dst, at: o)
                            continue
                        }
                        // How much of a person lands here, and whether a person was here before. The AI
                        // outline sits a little inside the real edge, so "before" also looks a few pixels
                        // around: otherwise a faint ghost of the old outline stays behind.
                        let landing = mask.sample(x: sx, y: sy, imageWidth: w, imageHeight: h)
                        var before = mask.sample(x: Float(gx) + 0.5, y: Float(gy) + 0.5, imageWidth: w, imageHeight: h)
                        if before < 0.5 {
                            for (ex, ey) in [(edgeSlack, 0), (-edgeSlack, 0), (0, edgeSlack), (0, -edgeSlack)] as [(Float, Float)] {
                                before = max(before, 0.8 * mask.sample(x: Float(gx) + 0.5 + ex, y: Float(gy) + 0.5 + ey,
                                                                       imageWidth: w, imageHeight: h))
                            }
                        }
                        if landing > 0.98 {
                            sampleBilinear(src, width: w, height: h, x: sx, y: sy, into: dst, at: o)
                            continue
                        }
                        // The background here: unchanged, or (where the body used to be) filled
                        // by mirroring the background just outside the old outline.
                        var bg = (Float(src[o]), Float(src[o + 1]), Float(src[o + 2]), Float(src[o + 3]))
                        if before > 0.02 {
                            let length = (ox * ox + oy * oy).squareRoot()
                            let ux = ox / length, uy = oy / length
                            var t: Float = 0
                            let maxT = length * 3 + 6
                            while t < maxT, mask.sample(x: Float(gx) + 0.5 + ux * t, y: Float(gy) + 0.5 + uy * t,
                                                        imageWidth: w, imageHeight: h) > 0.2 { t += 1 }
                            // Step past the soft outline (and the hair-thin halo around it) before borrowing.
                            t += edgeSlack
                            // How wide is the background there? For a slit between an arm and the body,
                            // its middle is borrowed, so the slit just gets wider (as it would with a
                            // slimmer arm) instead of smearing its soft edges into lines.
                            var gap: Float = 0
                            while gap < edgeSlack * 3 + 4, mask.sample(x: Float(gx) + 0.5 + ux * (t + gap), y: Float(gy) + 0.5 + uy * (t + gap),
                                                                       imageWidth: w, imageHeight: h) < 0.5 { gap += 1 }
                            let narrow = gap < edgeSlack * 3 + 4
                            var fx: Float, fy: Float
                            if narrow {
                                let middle = max(t - edgeSlack, t + gap / 2 - edgeSlack / 2)
                                fx = Float(gx) + 0.5 + ux * middle; fy = Float(gy) + 0.5 + uy * middle
                            } else {
                                fx = Float(gx) + 0.5 + ux * (2 * t + 1); fy = Float(gy) + 0.5 + uy * (2 * t + 1)
                                if fx < 0 || fy < 0 || fx > Float(w) || fy > Float(h)
                                    || mask.sample(x: fx, y: fy, imageWidth: w, imageHeight: h) > 0.2 {
                                    fx = Float(gx) + 0.5 + ux * (t + 1); fy = Float(gy) + 0.5 + uy * (t + 1)
                                }
                            }
                            fx = min(max(fx, 0), Float(w - 1)); fy = min(max(fy, 0), Float(h - 1))
                            var filled = [Float](repeating: 0, count: 4)
                            sampleBilinearFloat(src, width: w, height: h, x: fx, y: fy, into: &filled)
                            let m = min(1, before * 1.5)
                            bg = (bg.0 + (filled[0] - bg.0) * m, bg.1 + (filled[1] - bg.1) * m,
                                  bg.2 + (filled[2] - bg.2) * m, bg.3 + (filled[3] - bg.3) * m)
                        }
                        var person = [Float](repeating: 0, count: 4)
                        sampleBilinearFloat(src, width: w, height: h, x: sx, y: sy, into: &person)
                        let a = landing
                        dst[o] = UInt8(min(255, person[0] * a + bg.0 * (1 - a) + 0.5))
                        dst[o + 1] = UInt8(min(255, person[1] * a + bg.1 * (1 - a) + 0.5))
                        dst[o + 2] = UInt8(min(255, person[2] * a + bg.2 * (1 - a) + 0.5))
                        dst[o + 3] = UInt8(min(255, person[3] * a + bg.3 * (1 - a) + 0.5))
                    }
                }
                }
            }
        }
        return output
    }

    /// Stretches the rows between the feet and the hips. With a person mask only the person
    /// stretches: the background (chair, floor, walls) stays exactly where it was, and a strip the
    /// person moved away from is filled from the background beside it on the same row.
    private static func stretchRows(_ source: RGBABitmap, legs: LegStretch, mask: MaskBitmap?) -> RGBABitmap {
        let w = source.width, h = source.height
        var output = source
        let height = CGFloat(h)
        source.pixels.withUnsafeBufferPointer { src in
            output.pixels.withUnsafeMutableBufferPointer { dst in
                for row in 0..<h {
                    // Rows are top-left; the stretch is defined bottom-left.
                    let outY = height - (CGFloat(row) + 0.5)
                    let srcY = legs.sourceY(forOutput: outY, height: height)
                    let srcRow = Float(height - srcY) - 0.5
                    let r0 = max(0, min(h - 1, Int(floorf(srcRow))))
                    let r1 = min(h - 1, r0 + 1)
                    let t = max(0, min(1, srcRow - Float(r0)))
                    if r0 == row && t < 0.001 { continue }
                    let a = r0 * w * 4, b = r1 * w * 4, o = row * w * 4
                    guard let mask else {
                        for i in 0..<(w * 4) {
                            let v = Float(src[a + i]) * (1 - t) + Float(src[b + i]) * t
                            dst[o + i] = UInt8(min(255, v + 0.5))
                        }
                        continue
                    }
                    let sy = srcRow + 0.5, oy = Float(row) + 0.5
                    for x in 0..<w {
                        let fx = Float(x) + 0.5
                        let landing = mask.sample(x: fx, y: sy, imageWidth: w, imageHeight: h)
                        let before = mask.sample(x: fx, y: oy, imageWidth: w, imageHeight: h)
                        if landing < 0.02 && before < 0.02 { continue }   // background stays put
                        let p = x * 4
                        var bg = (Float(src[o + p]), Float(src[o + p + 1]), Float(src[o + p + 2]), Float(src[o + p + 3]))
                        if before > 0.02 && landing < 0.98 {
                            // The person used to be here: borrow the nearest background on this row.
                            var found = -1
                            for d in 1..<min(w, 160) {
                                if x - d >= 0, mask.sample(x: fx - Float(d), y: oy, imageWidth: w, imageHeight: h) < 0.1 { found = x - d; break }
                                if x + d < w, mask.sample(x: fx + Float(d), y: oy, imageWidth: w, imageHeight: h) < 0.1 { found = x + d; break }
                            }
                            if found >= 0 {
                                let q = o + found * 4
                                let m = min(1, before * 1.5)
                                bg = (bg.0 + (Float(src[q]) - bg.0) * m, bg.1 + (Float(src[q + 1]) - bg.1) * m,
                                      bg.2 + (Float(src[q + 2]) - bg.2) * m, bg.3 + (Float(src[q + 3]) - bg.3) * m)
                            }
                        }
                        let l = landing
                        for c in 0..<4 {
                            let person = Float(src[a + p + c]) * (1 - t) + Float(src[b + p + c]) * t
                            let bgc = c == 0 ? bg.0 : c == 1 ? bg.1 : c == 2 ? bg.2 : bg.3
                            dst[o + p + c] = UInt8(min(255, person * l + bgc * (1 - l) + 0.5))
                        }
                    }
                }
            }
        }
        return output
    }

    @inline(__always)
    static func sampleBilinearFloat(_ src: UnsafeBufferPointer<UInt8>, width w: Int, height h: Int,
                                    x: Float, y: Float, into out: inout [Float]) {
        let fx = min(max(x - 0.5, 0), Float(w - 1))
        let fy = min(max(y - 0.5, 0), Float(h - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        let i00 = (y0 * w + x0) * 4, i10 = (y0 * w + x1) * 4
        let i01 = (y1 * w + x0) * 4, i11 = (y1 * w + x1) * 4
        for c in 0..<4 {
            let top = Float(src[i00 + c]) * (1 - tx) + Float(src[i10 + c]) * tx
            let bottom = Float(src[i01 + c]) * (1 - tx) + Float(src[i11 + c]) * tx
            out[c] = top * (1 - ty) + bottom * ty
        }
    }

    /// Lanczos (3 lobes) read: the sharpest clean read between pixels, so moved skin, hair and
    /// lashes keep the photo's own detail instead of going soft (a cubic read loses a little each time).
    @inline(__always)
    static func sampleLanczos(_ src: UnsafeBufferPointer<UInt8>, width w: Int, height h: Int,
                              x: Float, y: Float, into dst: UnsafeMutableBufferPointer<UInt8>, at o: Int) {
        let fx = min(max(x - 0.5, 0), Float(w - 1))
        let fy = min(max(y - 0.5, 0), Float(h - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        @inline(__always) func lanczos(_ d: Float) -> Float {
            let a = abs(d)
            if a < 1e-5 { return 1 }
            if a >= 3 { return 0 }
            let p = Float.pi * a
            return 3 * sin(p) * sin(p / 3) / (p * p)
        }
        var wx = SIMD8<Float>(repeating: 0), wy = SIMD8<Float>(repeating: 0)
        for i in 0..<6 { wx[i] = lanczos(Float(i - 2) - tx); wy[i] = lanczos(Float(i - 2) - ty) }
        wx /= wx.sum(); wy /= wy.sum()
        var acc = SIMD4<Float>(repeating: 0)
        for j in 0..<6 {
            let yy = min(max(y0 - 2 + j, 0), h - 1)
            var row = SIMD4<Float>(repeating: 0)
            for i in 0..<6 {
                let xx = min(max(x0 - 2 + i, 0), w - 1)
                let p = (yy * w + xx) * 4
                row += SIMD4<Float>(Float(src[p]), Float(src[p + 1]), Float(src[p + 2]), Float(src[p + 3])) * wx[i]
            }
            acc += row * wy[j]
        }
        dst[o] = UInt8(min(255, max(0, acc[0] + 0.5))); dst[o + 1] = UInt8(min(255, max(0, acc[1] + 0.5)))
        dst[o + 2] = UInt8(min(255, max(0, acc[2] + 0.5))); dst[o + 3] = UInt8(min(255, max(0, acc[3] + 0.5)))
    }

    /// Catmull-Rom (cubic) read: keeps edges and fine texture sharp where bilinear softens them.
    @inline(__always)
    static func sampleBicubic(_ src: UnsafeBufferPointer<UInt8>, width w: Int, height h: Int,
                              x: Float, y: Float, into dst: UnsafeMutableBufferPointer<UInt8>, at o: Int) {
        let fx = min(max(x - 0.5, 0), Float(w - 1))
        let fy = min(max(y - 0.5, 0), Float(h - 1))
        let x1 = Int(fx), y1 = Int(fy)
        let tx = fx - Float(x1), ty = fy - Float(y1)
        func weights(_ t: Float) -> (Float, Float, Float, Float) {
            let t2 = t * t, t3 = t2 * t
            return (-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1, -1.5 * t3 + 2 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2)
        }
        let wx = weights(tx), wy = weights(ty)
        let wxs = [wx.0, wx.1, wx.2, wx.3], wys = [wy.0, wy.1, wy.2, wy.3]
        var acc: (Float, Float, Float, Float) = (0, 0, 0, 0)
        for j in 0..<4 {
            let yy = min(max(y1 - 1 + j, 0), h - 1)
            for i in 0..<4 {
                let xx = min(max(x1 - 1 + i, 0), w - 1)
                let k = wxs[i] * wys[j], p = (yy * w + xx) * 4
                acc.0 += Float(src[p]) * k; acc.1 += Float(src[p + 1]) * k; acc.2 += Float(src[p + 2]) * k; acc.3 += Float(src[p + 3]) * k
            }
        }
        dst[o] = UInt8(min(255, max(0, acc.0 + 0.5))); dst[o + 1] = UInt8(min(255, max(0, acc.1 + 0.5)))
        dst[o + 2] = UInt8(min(255, max(0, acc.2 + 0.5))); dst[o + 3] = UInt8(min(255, max(0, acc.3 + 0.5)))
    }

    @inline(__always)
    static func sampleBilinear(_ src: UnsafeBufferPointer<UInt8>, width w: Int, height h: Int,
                               x: Float, y: Float, into dst: UnsafeMutableBufferPointer<UInt8>, at o: Int) {
        let fx = min(max(x - 0.5, 0), Float(w - 1))
        let fy = min(max(y - 0.5, 0), Float(h - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        let i00 = (y0 * w + x0) * 4, i10 = (y0 * w + x1) * 4
        let i01 = (y1 * w + x0) * 4, i11 = (y1 * w + x1) * 4
        for c in 0..<4 {
            let top = Float(src[i00 + c]) * (1 - tx) + Float(src[i10 + c]) * tx
            let bottom = Float(src[i01 + c]) * (1 - tx) + Float(src[i11 + c]) * tx
            dst[o + c] = UInt8(min(255, top * (1 - ty) + bottom * ty + 0.5))
        }
    }
}

/// A photo as plain RGBA bytes, row 0 at the top.
struct RGBABitmap {
    var width: Int
    var height: Int
    var pixels: [UInt8]

    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init?(image: CIImage, extent: CGRect) {
        width = Int(extent.width)
        height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        let w = width
        pixels.withUnsafeMutableBytes { buffer in
            PhotoEditor.context.render(image, toBitmap: buffer.baseAddress!, rowBytes: w * 4,
                                       bounds: extent, format: .RGBA8, colorSpace: Self.colorSpace)
        }
    }

    /// This bitmap with every pixel that is the same as in `original` made fully transparent,
    /// to lay over the untouched photo.
    func onlyChanges(from original: RGBABitmap) -> RGBABitmap {
        var result = self
        guard original.pixels.count == pixels.count else { return self }
        result.pixels.withUnsafeMutableBufferPointer { out in
            original.pixels.withUnsafeBufferPointer { org in
                var i = 0
                while i < out.count {
                    if out[i] == org[i] && out[i + 1] == org[i + 1] && out[i + 2] == org[i + 2] && out[i + 3] == org[i + 3] {
                        out[i] = 0; out[i + 1] = 0; out[i + 2] = 0; out[i + 3] = 0
                    }
                    i += 4
                }
            }
        }
        return result
    }

    func ciImage(at origin: CGPoint) -> CIImage {
        CIImage(bitmapData: Data(pixels), bytesPerRow: width * 4,
                size: CGSize(width: width, height: height), format: .RGBA8, colorSpace: Self.colorSpace)
            .transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
    }
}

extension CGVector {
    var normalized: CGVector {
        let length = hypot(dx, dy)
        return length > 0 ? CGVector(dx: dx / length, dy: dy / length) : CGVector(dx: 1, dy: 0)
    }

    init(from a: CGPoint, to b: CGPoint) { self.init(dx: b.x - a.x, dy: b.y - a.y) }
}

extension MaskBitmap {
    /// The part of the mask under `rect` (bottom-left image pixels), as a mask for an image of that size.
    func cropped(to rect: CGRect) -> MaskBitmap {
        let sx = CGFloat(width) / imageSize.width, sy = CGFloat(height) / imageSize.height
        let x0 = max(0, Int((rect.minX * sx).rounded(.down)))
        let x1 = min(width, max(x0 + 1, Int((rect.maxX * sx).rounded(.up))))
        // Rows are top-left.
        let y0 = max(0, Int(((imageSize.height - rect.maxY) * sy).rounded(.down)))
        let y1 = min(height, max(y0 + 1, Int(((imageSize.height - rect.minY) * sy).rounded(.up))))
        var out = [UInt8](repeating: 0, count: (x1 - x0) * (y1 - y0))
        for y in y0..<y1 {
            let src = y * width, dst = (y - y0) * (x1 - x0)
            for x in x0..<x1 { out[dst + x - x0] = pixels[src + x] }
        }
        // The size the cropped mask stands for, matching the whole pixels that were kept.
        let size = CGSize(width: CGFloat(x1 - x0) / sx, height: CGFloat(y1 - y0) / sy)
        return MaskBitmap(width: x1 - x0, height: y1 - y0, pixels: out, imageSize: size)
    }

    /// The mask (0...1) at a point given in top-left pixels of a `imageWidth` × `imageHeight` image,
    /// smoothly interpolated between mask pixels.
    @inline(__always)
    func sample(x: Float, y: Float, imageWidth: Int, imageHeight: Int) -> Float {
        let mx = min(max(x / Float(imageWidth) * Float(width) - 0.5, 0), Float(width - 1))
        let my = min(max(y / Float(imageHeight) * Float(height) - 0.5, 0), Float(height - 1))
        let x0 = Int(mx), y0 = Int(my)
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let tx = mx - Float(x0), ty = my - Float(y0)
        let top = Float(pixels[y0 * width + x0]) * (1 - tx) + Float(pixels[y0 * width + x1]) * tx
        let bottom = Float(pixels[y1 * width + x0]) * (1 - tx) + Float(pixels[y1 * width + x1]) * tx
        return (top * (1 - ty) + bottom * ty) / 255
    }
}
