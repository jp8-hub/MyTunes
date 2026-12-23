import CoreImage
import Foundation

/// Shape edits on the person only, like a separate layer: the person (cut out with their outline)
/// is reshaped, the background is never moved, and what a slimmer arm, waist or leg uncovers is
/// filled from a "clean plate": the photo with the person removed (AI fill, done once per photo).
/// Every background pixel the person didn't cover stays exactly as it was.
enum PersonLayer {
    /// Where the person is after the last move (for the checks: that's person, not background).
    nonisolated(unsafe) static var lastMovedMask: CIImage?

    /// The photo with the edited people removed: the background behind them, filled.
    static func cleanPlate(_ source: CIImage, analysis: PhotoAnalysis, neural: Bool = PhotoEditor.useNeuralFill) -> CIImage? {
        guard let mask = analysis.personBitmap?.ciImage else { return nil }
        let extent = source.extent
        let side = max(extent.width, extent.height)
        // A little wider than the outline, so no edge of the person is left in the plate.
        let hole = mask.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.008)])
            .cropped(to: extent)
        // Behind a reshape only a thin strip along the outline ever shows. Patches of the real
        // background (copied, never painted) keep that strip as sharp as the photo; the AI fill
        // works on a smaller copy of the whole person and came out visibly softer there (measured:
        // sharpness 0.3–0.8 of the background against 0.6–1.4). So the patch fill, also in the app.
        _ = neural
        guard let patches = render(Inpainter.fill(source, hole: hole, protect: nil, avoid: nil), extent: extent) else { return nil }
        return render(withLocalColour(patches, source: source, hole: hole), extent: extent)
    }

    /// Near the outline, where a slimmer body uncovers it, the fill takes its colour and light from
    /// the real background right next to it (spread in from all sides), and only its fine grain from
    /// the copied patches. Copied patches alone could come from a different part of the room (a
    /// white sofa back next to a dark sofa base) and showed as a pale or dark band.
    static func withLocalColour(_ patches: CIImage, source: CIImage, hole: CIImage) -> CIImage {
        let extent = source.extent
        let side = max(extent.width, extent.height)
        let known = hole.applyingFilter("CIColorInvert").cropped(to: extent)
        func times(_ a: CIImage, _ m: CIImage) -> CIImage {
            a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]).cropped(to: extent)
        }
        func blur(_ a: CIImage, _ sigma: CGFloat) -> CIImage { a.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: extent) }
        let sigma = max(2, side * 0.005)
        // Spread in from the edge, finest first where it reaches, coarser further in (push-pull).
        let known0 = times(source, known)
        var fill: CIImage?
        for level in [16.0, 8.0, 4.0, 2.0, 1.0] as [CGFloat] {
            let sg = sigma * level
            let spread = blur(known0, sg), weight = blur(known, sg)
            guard let ratio = ratioKernel?.apply(extent: extent, arguments: [spread, weight, fill ?? spread]) else { return patches }
            fill = ratio
        }
        // How grainy the real background next to the strip is, spread in the same way, so the fill
        // is never grainier (speckled) or flatter (smeared) than what is beside it.
        let grainSigma = sigma * 0.6
        let soft = blur(source, grainSigma)
        guard let absDiff = absDiffKernel?.apply(extent: extent, arguments: [source, soft]) else { return patches }
        let knownGrain = times(absDiff, known)
        var aroundGrain: CIImage?
        for level in [16.0, 8.0, 4.0, 2.0, 1.0] as [CGFloat] {
            let sg = sigma * level
            guard let r = ratioKernel?.apply(extent: extent, arguments: [blur(knownGrain, sg), blur(known, sg), aroundGrain ?? blur(knownGrain, sg)])
            else { return patches }
            aroundGrain = r
        }
        let patchesSoft = blur(patches, grainSigma)
        guard let pd = absDiffKernel?.apply(extent: extent, arguments: [patches, patchesSoft]) else { return patches }
        let patchGrain = blur(pd, sigma)
        guard let fill, let aroundGrain, let kernel = localColourKernel,
              let out = kernel.apply(extent: extent, arguments: [patches, patchesSoft, fill, hole, blur(aroundGrain, sigma), patchGrain])
        else { return patches }
        return out
    }

    /// 1 where the photo is clearly darker than the clean plate (a shadow the person casts).
    private static let shadeKernel = CIColorKernel(source: """
        kernel vec4 shade(__sample photo, __sample plate) {
            float lp = dot(plate.rgb, vec3(0.3, 0.59, 0.11));
            float li = dot(photo.rgb, vec3(0.3, 0.59, 0.11));
            float d = (lp - li) / max(lp, 0.05);
            float v = clamp(d * 5.0 - 0.6, 0.0, 1.0);
            return vec4(v, v, v, 1.0);
        }
        """)

    private static let absDiffKernel = CIColorKernel(source: """
        kernel vec4 absDiff(__sample a, __sample b) { return vec4(abs(a.rgb - b.rgb), 1.0); }
        """)

    /// spread/weight where there is enough real background within reach, else the coarser fill.
    private static let ratioKernel = CIColorKernel(source: """
        kernel vec4 ratio(__sample spread, __sample weight, __sample coarser) {
            float w = weight.r;
            vec3 here = spread.rgb / max(w, 0.0001);
            return vec4(mix(coarser.rgb, here, clamp(w * 4.0, 0.0, 1.0)), 1.0);
        }
        """)

    private static let localColourKernel = CIColorKernel(source: """
        kernel vec4 localColour(__sample plate, __sample plateSoft, __sample fill, __sample hole, __sample aroundGrain, __sample patchGrain) {
            float want = dot(aroundGrain.rgb, vec3(0.333));
            float have = dot(patchGrain.rgb, vec3(0.333));
            float g = clamp(want / max(have, 0.002), 0.0, 1.0);
            // Only the copied patches' fine grain, limited, so a stray dark or bright edge copied in
            // (a bit of shoe, a shadow line) can't show as a blob.
            vec3 local = fill.rgb + g * clamp(plate.rgb - plateSoft.rgb, vec3(-0.07), vec3(0.07));
            return vec4(mix(plate.rgb, max(local, vec3(0.0)), hole.r), plate.a);
        }
        """)

    /// How visible the filled strip a slimmer outline leaves is, in the last `apply` on this thread
    /// (0: invisible). See `seam`.
    static var lastSeam: Double {
        get { Thread.current.threadDictionary["MyTune.lastSeam"] as? Double ?? 0 }
        set { Thread.current.threadDictionary["MyTune.lastSeam"] = newValue }
    }

    /// The quality check for the uncovered strip: along its outer edge, how much bigger the step from
    /// the strip to the real background next to it is than the background's own steps there (a seam,
    /// a pale or dark band, a colour patch), and how much flatter the strip is than the background
    /// beside it (a smeared, blurred patch in a textured background). In 0–255 steps of brightness,
    /// with flatness counted in as well; above about 6 the strip can be seen.
    static func seam(in result: CIImage, original: CIImage, strip: CIImage, opened: CIImage, person: CIImage, area: CGRect) -> Double {
        let box = area.integral
        guard !box.isNull, box.width > 8, box.height > 8,
              let r = RGBABitmap(image: result, extent: box), let q = RGBABitmap(image: original, extent: box), let g = RGBABitmap(image: strip, extent: box),
              let m = RGBABitmap(image: person, extent: box), let u = RGBABitmap(image: opened, extent: box) else { return 0 }
        let w = r.width, h = r.height
        let side = max(result.extent.width, result.extent.height)
        let d = max(2, Int(side * 0.002)), far = d * 3
        func luma(_ i: Int) -> Float { 0.3 * Float(r.pixels[i * 4]) + 0.59 * Float(r.pixels[i * 4 + 1]) + 0.11 * Float(r.pixels[i * 4 + 2]) }
        func col(_ i: Int) -> SIMD3<Float> { SIMD3(Float(r.pixels[i * 4]), Float(r.pixels[i * 4 + 1]), Float(r.pixels[i * 4 + 2])) }
        func inStrip(_ i: Int) -> Bool { g.pixels[i * 4] > 128 }
        func free(_ i: Int) -> Bool { g.pixels[i * 4] < 13 && m.pixels[i * 4] < 25 }
        var steps: [Float] = [], natural: [Float] = []
        var detailIn: Float = 0, detailOut: Float = 0, nIn = 0, nOut = 0
        let stride_ = max(1, Int(side / 1600))
        for y in Swift.stride(from: far, to: h - far, by: stride_) {
            for x in Swift.stride(from: far, to: w - far, by: stride_) {
                let i = y * w + x
                // Fine detail (difference to the 4 neighbours) inside the strip and just beside it.
                let lap = abs(4 * luma(i) - luma(i - 1) - luma(i + 1) - luma(i - w) - luma(i + w))
                if inStrip(i) { detailIn += lap; nIn += 1 }
                guard inStrip(i) else { continue }
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let o = (y + dy * d) * w + (x + dx * d), o2 = (y + dy * far) * w + (x + dx * far)
                    guard free(o), free(o2) else { continue }
                    let a = col(i), b = col(o), c = col(o2)
                    let step = max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z))
                    // The same two places in the photo before: an edge that was there already (the
                    // person's own outline, a door frame) is not a seam.
                    func qc(_ k: Int) -> SIMD3<Float> { SIMD3(Float(q.pixels[k * 4]), Float(q.pixels[k * 4 + 1]), Float(q.pixels[k * 4 + 2])) }
                    let qa = qc(i), qb = qc(o)
                    let was = max(abs(qa.x - qb.x), abs(qa.y - qb.y), abs(qa.z - qb.z))
                    let own = max(abs(b.x - c.x), abs(b.y - c.y), abs(b.z - c.z))
                    steps.append(step); natural.append(max(own * 1.5, was))
                    let lo = abs(4 * luma(o) - luma(o - 1) - luma(o + 1) - luma(o - w) - luma(o + w))
                    detailOut += lo; nOut += 1
                }
            }
        }
        guard steps.count >= 20 else { return 0 }
        // The worse tenth of the edge counts (a seam along part of the outline is still seen).
        let excess = zip(steps, natural).map { max(0, $0 - $1) }.sorted()
        let worst = excess.suffix(max(1, excess.count / 10))
        let edge = Double(worst.reduce(0, +) / Float(worst.count))
        let meanEdge = Double(excess.reduce(0, +) / Float(excess.count))
        let flat = nIn > 0 && nOut > 0 ? Double(max(0, 1 - (detailIn / Float(nIn)) / max(1, detailOut / Float(nOut)))) : 0
        // A wider uncovered strip shows more: a hairline one (a gentle slider) hardly at all. Its
        // mean width is its area over the length of its edge.
        var area = 0
        for k in 0..<(w * h) where u.pixels[k * 4] > 128 { area += 1 }
        let length = Double(steps.count) * Double(stride_ * stride_) / 2 / Double(stride_)
        let width = Double(area) / max(1, length)
        let widthShare = min(1, width / Double(max(3, side * 0.0025)))
        let score = (meanEdge * 0.7 + edge * 0.15 + flat * 6) * widthShare
        if ProcessInfo.processInfo.environment["SEAMDBG"] != nil {
            print(String(format: "seam: edge mean %.1f worst %.1f, flat %.2f, strip %.1f px -> %.1f (%d)", meanEdge, edge, flat, width, score, steps.count))
        }
        return score
    }

    /// The copied patches come from elsewhere in the photo, often a little lighter or darker than the
    /// background right next to the person: a slimmer outline then showed a pale (or dark) strip
    /// along the old outline. Inside `area` (the uncovered strip) the fill's brightness and colour are
    /// pulled to the real background that stays visible right beside it (`around`), smoothly, so
    /// the copied texture stays as it is and the strip has no seam.
    static func matching(_ plate: CIImage, to photo: CIImage, area: CIImage, around: CIImage) -> CIImage {
        let extent = photo.extent
        let side = max(extent.width, extent.height)
        let sigma = Double(max(2, side * 0.005))
        func times(_ a: CIImage, _ m: CIImage) -> CIImage {
            a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]).cropped(to: extent)
        }
        // Worked out on a small copy (smooth by nature, no seams between render tiles), then scaled up.
        let k = min(1, 640 / side)
        func soft(_ a: CIImage) -> CIImage {
            let small = a.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: sigma * Double(k)).cropped(to: small.extent)
            return blurred.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .cropped(to: extent)
        }
        let outside = soft(times(photo, around)), outsideWeight = soft(around)
        let inside = soft(times(plate, area)), insideWeight = soft(area)
        guard let kernel = matchKernel,
              let fixed = kernel.apply(extent: extent, arguments: [plate, outside, outsideWeight, inside, insideWeight, area]) else { return plate }
        return fixed
    }

    private static let matchKernel = CIColorKernel(source: """
        kernel vec4 matchFill(__sample plate, __sample a, __sample ra, __sample p, __sample rp, __sample h) {
            vec3 around = a.rgb / max(ra.r, 0.001);
            vec3 fill = p.rgb / max(rp.r, 0.001);
            float w = clamp(ra.r * 5.0, 0.0, 1.0) * clamp(rp.r * 5.0, 0.0, 1.0) + 0.0 * h.r;
            return vec4(max(plate.rgb + w * (around - fill), vec3(0.0)), plate.a);
        }
        """)

    private static func render(_ image: CIImage, extent: CGRect) -> CIImage? {
        guard let cg = PhotoEditor.context.createCGImage(image, from: extent, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    /// The person moved by `plan`, laid over the untouched background; uncovered parts from `plate`.
    /// How much of the slimming the quality check kept in the last `apply` on this thread (1: all).
    static var lastEase: Double {
        get { Thread.current.threadDictionary["MyTune.lastEase"] as? Double ?? 1 }
        set { Thread.current.threadDictionary["MyTune.lastEase"] = newValue }
    }

    /// Above this the filled strip beside a slimmer outline can be seen (a seam, a band, a blob).
    static let seamLimit = 4.0

    /// `applyOnce`, with the quality check: where the strip a slimmer body uncovers can't be filled
    /// invisibly on this photo, the slimming is made gentler (down to a third) until it can.
    /// Nothing in the background may look broken, at full size or on a phone.
    static func apply(_ plan: WarpPlan, to image: CIImage, plate: CIImage, mask bitmap: MaskBitmap, others: CIImage? = nil) -> CIImage {
        var result = applyOnce(plan, to: image, plate: plate, mask: bitmap, others: others)
        var seen = lastSeam
        var k: CGFloat = 1
        lastEase = 1
        while ProcessInfo.processInfo.environment["NOEASE"] == nil && seen > seamLimit && k > 0 && plan.ops.contains(where: { if case .push = $0.kind { return true } else { return false } }) {
            k = k > 0.25 ? k * 0.6 : 0   // 60 %, 36 %, 22 %, then no slimming at all on this photo
            lastEase = Double(k)
            var gentler = plan
            gentler.ops = k == 0 ? [] : plan.ops.map { op in
                var o = op
                switch op.kind {
                case .push(let d, let shift): o.kind = .push(direction: d, shift: shift * k)
                case .magnify(let st): o.kind = .magnify(strength: st * k)
                }
                return o
            }
            if gentler.isEmpty {
                // No slimming at all on this photo: the person stays exactly where they were.
                lastSeam = 0
                lastMovedMask = bitmap.ciImage.transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY)).cropped(to: image.extent)
                return image
            }
            let again = applyOnce(gentler, to: image, plate: plate, mask: bitmap, others: others)
            Diag.log(String(format: "seam %.1f: slimming eased to %.0f %%, now %.1f", seen, k * 100, lastSeam))
            if ProcessInfo.processInfo.environment["SEAMDBG"] != nil { print(String(format: "EASE seam %.1f -> %.0f %%, now %.1f", seen, k * 100, lastSeam)) }
            result = again; seen = lastSeam
        }
        return result
    }

    static func applyOnce(_ plan: WarpPlan, to image: CIImage, plate: CIImage, mask bitmap: MaskBitmap, others: CIImage? = nil) -> CIImage {
        guard !plan.isEmpty else { return image }
        let extent = image.extent
        var free = plan
        free.mask = nil   // the layer moves freely: the background isn't in it
        // Faint traces of an outline (a soft edge, or one pulled along by a move) are not person.
        func firm(_ m: CIImage) -> CIImage {
            // Opaque where the outline says "probably person" (from about 0.25), so a thin, faint arm
            // never turns see-through over the filled background.
            m.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 3.2, y: 0, z: 0, w: 0),
                                                           "inputGVector": CIVector(x: 0, y: 3.2, z: 0, w: 0),
                                                           "inputBVector": CIVector(x: 0, y: 0, z: 3.2, w: 0),
                                                           "inputBiasVector": CIVector(x: -0.75, y: -0.75, z: -0.75, w: 0)])
                .applyingFilter("CIColorClamp").cropped(to: extent)
        }
        let mask = firm(bitmap.ciImage.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)).cropped(to: extent))
        let solid = mask.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                                       "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            .cropped(to: extent)
        let movedPerson = Warper.applyUnchecked(free, to: image)
        // The person can only end up near where they were (a fuller arm grows a little): stray
        // outline noise dragged along by a move (at the photo's edge, say) never counts as person.
        let side0 = max(extent.width, extent.height)
        let nearby = mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side0 * 0.03)]).cropped(to: extent)
        let movedMask = firm(Warper.applyUnchecked(free, to: solid))
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: nearby]).cropped(to: extent)
        lastMovedMask = movedMask
        // Uncovered: was the person, isn't any more (a touch wider, for the soft edge of hair and outline).
        let side = max(extent.width, extent.height)
        let goneRaw = movedMask.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: mask])   // mask − movedMask
            .applyingFilter("CIColorClamp")
            // Tiny differences (8-bit rounding of the soft outline) are not uncovered background.
            .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 1.25, y: 0, z: 0, w: 0),
                                                          "inputGVector": CIVector(x: 0, y: 1.25, z: 0, w: 0),
                                                          "inputBVector": CIVector(x: 0, y: 0, z: 1.25, w: 0),
                                                          "inputBiasVector": CIVector(x: -0.08, y: -0.08, z: -0.08, w: 0)])
            .applyingFilter("CIColorClamp")
            .cropped(to: extent)
        // Wider only where a real strip opened up: a hairline difference (a gentle slider, the far
        // side of a move) must not swap a whole band of real background along the outline for the
        // filled plate (that showed as a pale band beside the body at any strength).
        let opened = goneRaw.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: max(1, side * 0.0012)])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0052)]).cropped(to: extent)
        let gone = goneRaw.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: opened])
            .applyingGaussianBlur(sigma: Double(max(1, side * 0.002)))
            .cropped(to: extent)
            // Only where the person really was (and their soft edge): real background next to the
            // uncovered strip stays the photo's own, never the filled plate (that looked blurred).
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey:
                mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0035)]).cropped(to: extent)])
            .cropped(to: extent)
        // The real background that stays visible right beside the uncovered strip (never the person).
        let personNow = mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: movedMask])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0015)])
            .cropped(to: extent)
        let ring = gone.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey:
                gone.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.006)]).cropped(to: extent)])
            .applyingFilter("CIColorClamp").cropped(to: extent)   // wider − strip
        let beside = personNow.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: ring])
            .applyingFilter("CIColorClamp").cropped(to: extent)   // ring − person
        let matched = matching(plate.cropped(to: extent), to: image, area: gone, around: beside)
        let background = matched.cropped(to: extent)
            .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: gone])
        // Narrow gaps between two parts of the person (an armpit, an arm resting on the body): what
        // shows there is mostly the person, never real background, so it comes from the moved photo
        // itself instead of the AI-filled background (which painted a background-coloured patch
        // into the armpit). A closing of the moved outline finds those gaps.
        let gapRadius = max(2, side * 0.01)
        let closed = movedMask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: gapRadius])
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: gapRadius])
            .cropped(to: extent)
        // Never someone else: an arm around the user, or a friend standing close, stays exactly as it was.
        // Only where the person was before (an armpit they leave): a real slit of background
        // between arm and body stays background and never moves.
        var gaps = closed.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: mask]).cropped(to: extent)
        if let others {
            let sized = others.transformed(by: CGAffineTransform(translationX: -others.extent.minX, y: -others.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: extent.width / max(others.extent.width, 1), y: extent.height / max(others.extent.height, 1)))
            let away = sized.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.004)])
                .applyingFilter("CIColorInvert").cropped(to: extent)
            gaps = gaps.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: away]).cropped(to: extent)
        }
        let keep = gaps.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: movedMask]).cropped(to: extent)
        let layered = movedPerson.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background,
                                                                                 kCIInputMaskImageKey: keep])
            .cropped(to: extent)
        lastSeam = seam(in: layered, original: image, strip: gone, opened: goneRaw, person: personNow, area: plan.ops.reduce(CGRect.null) { $0.union($1.bounds) }
            .offsetBy(dx: extent.minX, dy: extent.minY).insetBy(dx: -side * 0.01, dy: -side * 0.01).intersection(extent))
        // Nothing can change beyond where the moves reach: there the photo stays exactly as it was.
        var reach = CGRect.null
        for op in plan.ops { reach = reach.union(op.bounds) }
        guard plan.legs == nil, !reach.isNull else { return layered }
        let area = reach.offsetBy(dx: extent.minX, dy: extent.minY).insetBy(dx: -side * 0.01, dy: -side * 0.01).intersection(extent)
        return layered.cropped(to: area).composited(over: image).cropped(to: extent)
    }
}
