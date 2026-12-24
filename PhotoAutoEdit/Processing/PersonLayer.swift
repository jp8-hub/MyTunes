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
    /// The real background spread into `hole` from its edge, finest first where it reaches,
    /// coarser further in (push-pull): the colour and light the hole should have.
    static func pushPull(_ source: CIImage, hole: CIImage) -> CIImage? {
        let extent = source.extent
        let side = max(extent.width, extent.height)
        let known = hole.applyingFilter("CIColorInvert").cropped(to: extent)
        func blur(_ a: CIImage, _ sigma: CGFloat) -> CIImage { a.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: extent) }
        let sigma = max(2, side * 0.005)
        let known0 = source.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: known]).cropped(to: extent)
        var fill: CIImage?
        for level in [16.0, 8.0, 4.0, 2.0, 1.0] as [CGFloat] {
            let sg = sigma * level
            let spread = blur(known0, sg), weight = blur(known, sg)
            guard let ratio = ratioKernel?.apply(extent: extent, arguments: [spread, weight, fill ?? spread]) else { return nil }
            fill = ratio
        }
        return fill
    }

    static func withLocalColour(_ patches: CIImage, source: CIImage, hole: CIImage) -> CIImage {
        let extent = source.extent
        let side = max(extent.width, extent.height)
        let known = hole.applyingFilter("CIColorInvert").cropped(to: extent)
        func times(_ a: CIImage, _ m: CIImage) -> CIImage {
            a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]).cropped(to: extent)
        }
        func blur(_ a: CIImage, _ sigma: CGFloat) -> CIImage { a.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: extent) }
        let sigma = max(2, side * 0.005)
        let fill = pushPull(source, hole: hole)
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

    /// Where the background beside the person may be stretched (1) or must be filled (0): busy
    /// (strong local detail) and without one direction (no straight edge or line), from the
    /// structure tensor of the clean plate.
    static var lastTextureWarp: CIImage? {
        get { Thread.current.threadDictionary["MyTune.lastTextureWarp"] as? CIImage }
        set { Thread.current.threadDictionary["MyTune.lastTextureWarp"] = newValue }
    }

    /// The photo with the person's area (a little wider) filled by carrying the nearest real
    /// background in along the outline's normal: lines crossing the outline continue.
    /// Fine grain like the photo's beside the hole, added to `fill` (only where it's missing).
    static func withGrain(_ fill: CIImage, photo: CIImage, hole: CIImage) -> CIImage? {
        let extent = photo.extent
        func blur(_ a: CIImage, _ sigma: CGFloat) -> CIImage { a.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: extent) }
        func luma(_ a: CIImage) -> CIImage {
            a.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
                                                           "inputGVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
                                                           "inputBVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0)]).cropped(to: extent)
        }
        func amplitude(_ a: CIImage) -> CIImage {
            let l = luma(a)
            let hp = l.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: blur(l, 1.2)]).cropped(to: extent)
            return blur(hp, 3)
        }
        // How grainy the photo is around the hole, carried into it (worked out on a quarter-size
        // map: the level changes slowly, and full size would cost a lot of memory on the phone).
        let q: CGFloat = 0.25
        let down = CGAffineTransform(scaleX: q, y: q), up = CGAffineTransform(scaleX: 1 / q, y: 1 / q)
        let smallAmp = amplitude(photo).transformed(by: down)
        // Measured away from the person's edge (loose hair and the soft outline are not the
        // background's grain).
        let side = max(extent.width, extent.height)
        let smallHole = hole.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.015)])
            .cropped(to: extent).transformed(by: down)
        guard let smallWanted = pushPull(smallAmp.cropped(to: smallAmp.extent.integral), hole: smallHole.cropped(to: smallAmp.extent.integral)) else { return nil }
        let wanted = smallWanted.clampedToExtent().transformed(by: up).cropped(to: extent)
        guard
              let noise = CIFilter(name: "CIRandomGenerator")?.outputImage,
              let k = grainKernel else { return nil }
        let have = amplitude(fill)
        let n = luma(noise.cropped(to: extent)).applyingGaussianBlur(sigma: 0.5).cropped(to: extent)
        guard let out = k.apply(extent: extent, arguments: [fill, n, wanted, have, hole]) else { return nil }
        return out
    }

    private static let grainKernel = CIColorKernel(source: """
        kernel vec4 grain(__sample f, __sample n, __sample want, __sample have, __sample hole) {
            // Mean absolute high-pass of uniform noise blurred a little is about 0.12 of its range.
            // Only fine grain: never more than a faint sensor noise.
            float extra = min(0.012, sqrt(max(0.0, want.r * want.r - have.r * have.r)));
            float g = (n.r - 0.5) * extra * 4.0 * hole.r;
            return vec4(clamp(f.rgb + vec3(g), 0.0, 1.0), f.a);
        }
        """)

    static func extruded(_ image: CIImage, mask: CIImage, side: CGFloat, lineOnly: Bool = false) -> CIImage? {
        let extent = image.extent
        let hole = mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.006)]).cropped(to: extent)
        let soft = hole.clampedToExtent().applyingGaussianBlur(sigma: Double(max(2, side * 0.01))).cropped(to: extent)
        guard let kernel = extrudeKernel else { return nil }
        let step = max(1, side * 0.0012)
        // The direction of the lines in the real background next to the person, spread into the
        // person's area: a line crossing the outline is carried on in its own direction (a slanted
        // bench back stays straight), not straight out from the outline.
        let wider = mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.009)]).cropped(to: extent)
        let luma = image.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
                                                                      "inputGVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
                                                                      "inputBVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0)]).clampedToExtent()
        let gx = luma.applyingFilter("CIConvolution3X3", parameters: ["inputWeights": CIVector(values: [-1, 0, 1, -2, 0, 2, -1, 0, 1], count: 9), "inputBias": 0])
        let gy = luma.applyingFilter("CIConvolution3X3", parameters: ["inputWeights": CIVector(values: [-1, -2, -1, 0, 0, 0, 1, 2, 1], count: 9), "inputBias": 0])
        var lines = CIImage(color: CIColor(red: 0, green: 0, blue: 0.5)).cropped(to: extent)
        if let t = tensorKernel?.apply(extent: extent, arguments: [gx.cropped(to: extent), gy.cropped(to: extent)]),
           let spread = pushPull(t.clampedToExtent().applyingGaussianBlur(sigma: Double(max(1, side * 0.002))).cropped(to: extent), hole: wider) {
            lines = spread
        }
        return kernel.apply(extent: extent, roiCallback: { _, r in r.insetBy(dx: -side * 0.1, dy: -side * 0.1) },
                            arguments: [image.clampedToExtent(), soft.clampedToExtent(), hole.clampedToExtent(), lines.clampedToExtent(), step, lineOnly ? 1 : 0])?.cropped(to: extent)
    }

    /// The uncovered strip filled with the photo's own background, mirrored across the person's
    /// outline (widened past its soft dark fringe): a pixel some way inside reads the background the
    /// same way outside. Real grain and real sharpness, and no border where the fill meets the photo
    /// (right at the outline the mirror is the photo itself). Where the mirror lands on a person (an
    /// arm against the body, someone close) it gives nothing (alpha 0) and the other fills are used.
    static func mirrored(_ image: CIImage, mask: CIImage, side: CGFloat, avoid: CIImage?) -> CIImage? {
        let extent = image.extent
        let hole = mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.007)]).cropped(to: extent)
        let soft = hole.clampedToExtent().applyingGaussianBlur(sigma: Double(max(2, side * 0.006))).cropped(to: extent)
        var blocked = hole
        if let avoid { blocked = blocked.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: avoid]).cropped(to: extent) }
        guard let kernel = mirrorKernel else { return nil }
        let step = max(1, side * 0.0008)
        let reach = side * 0.06
        return kernel.apply(extent: extent, roiCallback: { _, r in r.insetBy(dx: -reach, dy: -reach) },
                            arguments: [image.clampedToExtent(), soft.clampedToExtent(), hole.clampedToExtent(), blocked.clampedToExtent(), step, side * 0.012])?.cropped(to: extent)
    }

    private static let mirrorKernel = CIKernel(source: """
        kernel vec4 mirrorFill(sampler src, sampler soft, sampler hole, sampler blocked, float stepLen, float margin) {
            vec2 p = destCoord();
            if (sample(hole, samplerTransform(hole, p)).r < 0.5) { return sample(src, samplerTransform(src, p)); }
            float l = sample(soft, samplerTransform(soft, p + vec2(-2.0, 0.0))).r;
            float r = sample(soft, samplerTransform(soft, p + vec2(2.0, 0.0))).r;
            float d = sample(soft, samplerTransform(soft, p + vec2(0.0, -2.0))).r;
            float u = sample(soft, samplerTransform(soft, p + vec2(0.0, 2.0))).r;
            vec2 g = vec2(r - l, u - d);
            if (length(g) < 0.00001) { return vec4(0.0); }
            vec2 dir = -normalize(g) * stepLen;
            vec2 q = p;
            float n = 0.0;
            float found = 0.0;
            for (int i = 0; i < 60; i++) {
                if (found < 0.5) {
                    q += dir;
                    n += 1.0;
                    if (sample(hole, samplerTransform(hole, q)).r < 0.5) { found = 1.0; }
                }
            }
            if (found < 0.5) { return vec4(0.0); }
            // The outline exactly (between the last step inside and the first outside), so the
            // mirror moves smoothly from pixel to pixel instead of in steps.
            vec2 lo = q - dir, hi = q;
            for (int k = 0; k < 6; k++) {
                vec2 mid = 0.5 * (lo + hi);
                if (sample(hole, samplerTransform(hole, mid)).r < 0.5) { hi = mid; } else { lo = mid; }
            }
            vec2 edge = 0.5 * (lo + hi);
            // As far outside the outline as p is inside it.
            vec2 m = 2.0 * edge - p;
            // Nothing of a person on the way out there or a little beyond (a hand resting near
            // the arm, its shadowed edge): the mirror would carry it in.
            vec2 o0 = normalize(dir);
            float span = length(m - edge) + margin;
            float b = 0.0;
            for (int k = 1; k <= 10; k++) {
                vec2 t = edge + o0 * (span * float(k) / 10.0);
                b = max(b, sample(blocked, samplerTransform(blocked, t)).r);
            }
            float w = 1.0 - smoothstep(0.2, 0.5, b);
            vec4 c = sample(src, samplerTransform(src, m));
            // Only an even background is mirrored: where something else starts out there (a door
            // frame, a sofa edge beside the arm), its mirror image would show as a second edge.
            vec2 o = normalize(dir);
            vec3 near = sample(src, samplerTransform(src, edge + o * 2.0)).rgb;
            vec3 mid = sample(src, samplerTransform(src, mix(edge, m, 0.5))).rgb;
            float change = max(length(c.rgb - near), length(mid.rgb - near));
            w *= 1.0 - smoothstep(0.16, 0.28, change);
            return vec4(c.rgb * w, w);
        }
        """)

    private static let extrudeKernel = CIKernel(source: """
        kernel vec4 extrude(sampler src, sampler soft, sampler hole, sampler lines, float stepLen, float lineOnly) {
            vec2 p = destCoord();
            if (sample(hole, samplerTransform(hole, p)).r < 0.5) { return sample(src, samplerTransform(src, p)); }
            float l = sample(soft, samplerTransform(soft, p + vec2(-2.0, 0.0))).r;
            float r = sample(soft, samplerTransform(soft, p + vec2(2.0, 0.0))).r;
            float d = sample(soft, samplerTransform(soft, p + vec2(0.0, -2.0))).r;
            float u = sample(soft, samplerTransform(soft, p + vec2(0.0, 2.0))).r;
            vec2 g = vec2(r - l, u - d);
            if (length(g) < 0.00001) { return lineOnly > 0.5 ? vec4(0.0) : sample(src, samplerTransform(src, p)); }
            vec2 outward = -normalize(g);
            // Along the background's line where it has one clear direction.
            vec4 t = sample(lines, samplerTransform(lines, p));
            float ta = t.r, tc = t.g, tb = t.b - 0.5;
            float coh = sqrt((ta - tc) * (ta - tc) + 4.0 * tb * tb) / max(ta + tc, 0.00001);
            float strength = sqrt(max(ta + tc, 0.0));
            // Eigenvector of the larger eigenvalue is across the line; the line runs perpendicular.
            float ang = 0.5 * atan(2.0 * tb, ta - tc);
            vec2 along = vec2(-sin(ang), cos(ang));
            if (dot(along, outward) < 0.0) { along = -along; }
            float useLine = smoothstep(0.55, 0.8, coh) * smoothstep(0.06, 0.14, strength) * smoothstep(0.25, 0.5, dot(along, outward));
            vec2 dir = normalize(mix(outward, along, useLine)) * stepLen;
            vec2 q = p;
            float found = 0.0;
            for (int i = 0; i < 80; i++) {
                if (found < 0.5) {
                    q += dir;
                    if (sample(hole, samplerTransform(hole, q)).r < 0.5) { found = 1.0; }
                }
            }
            q += dir * 1.5;
            vec4 c = sample(src, samplerTransform(src, q));
            // Carried straight in only where a real line crosses the outline; elsewhere (a blurred,
            // uneven background) carrying the edge pixels in left visible streaks: weight 0 there,
            // and the textured fill shows instead.
            float w = mix(lineOnly, 1.0, 0.0) > 0.5 ? useLine : 1.0;
            return vec4(c.rgb * w, w);
        }
        """)

    private static let agreeKernel = CIColorKernel(source: """
        kernel vec4 agree(__sample e, __sample p, __sample a) {
            return vec4(length(e.rgb - a.rgb), length(p.rgb - a.rgb), 0.0, 1.0);
        }
        """)

    private static let pickKernel = CIColorKernel(source: """
        kernel vec4 pick(__sample e, __sample p, __sample d) {
            float k = clamp(0.5 + (d.g - d.r) * 6.0, 0.0, 1.0);
            return vec4(mix(p.rgb, e.rgb, k), 1.0);
        }
        """)

    static func textureWeight(_ plate: CIImage, side: CGFloat) -> CIImage? {
        let extent = plate.extent
        let luma = plate.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
                                                                      "inputGVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
                                                                      "inputBVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0)])
            .clampedToExtent()
        let gx = luma.applyingFilter("CIConvolution3X3", parameters: ["inputWeights": CIVector(values: [-1, 0, 1, -2, 0, 2, -1, 0, 1], count: 9), "inputBias": 0])
        let gy = luma.applyingFilter("CIConvolution3X3", parameters: ["inputWeights": CIVector(values: [-1, -2, -1, 0, 0, 0, 1, 2, 1], count: 9), "inputBias": 0])
        guard let t = tensorKernel?.apply(extent: extent, arguments: [gx.cropped(to: extent), gy.cropped(to: extent)]) else { return nil }
        let sigma = Double(max(2, side * 0.006))
        let soft = t.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        guard let w0 = coherenceKernel?.apply(extent: extent, arguments: [soft]) else { return nil }
        // Keep a margin around every line: erode the "may stretch" area.
        let w = w0.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: max(2, side * 0.01)]).cropped(to: extent)
        // Wide and smooth, so the stretch fades in and out where the background changes.
        return w.clampedToExtent().applyingGaussianBlur(sigma: sigma * 1.5).cropped(to: extent)
    }

    private static let tensorKernel = CIColorKernel(source: """
        kernel vec4 tensor(__sample gx, __sample gy) {
            float x = gx.r, y = gy.r;
            return vec4(x * x, y * y, x * y + 0.5, 1.0);
        }
        """)

    private static let coherenceKernel = CIColorKernel(source: """
        kernel vec4 coherence(__sample t) {
            float a = t.r, c = t.g, b = t.b - 0.5;
            float energy = sqrt(max(a + c, 0.0));
            float coh = sqrt((a - c) * (a - c) + 4.0 * b * b) / max(a + c, 0.00001);
            // A clear edge or line (strong and in one direction) must not bend; anything else
            // (smooth walls, sky, water, leaves, gravel) stretches invisibly.
            float line = smoothstep(0.05, 0.14, energy) * smoothstep(0.45, 0.75, coh);
            float v = 1.0 - line;
            return vec4(v, v, v, 1.0);
        }
        """)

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
    static func seam(in result: CIImage, original: CIImage, clean: CIImage? = nil, strip: CIImage, opened: CIImage, person: CIImage, area: CGRect) -> Double {
        let box = area.integral
        guard !box.isNull, box.width > 8, box.height > 8,
              let r = RGBABitmap(image: result, extent: box), let q = RGBABitmap(image: clean ?? original, extent: box), let g = RGBABitmap(image: strip, extent: box),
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
        // Large soft patches (a grey cloud on a plain wall): the background beside the person, blurred,
        // against the photo before, blurred. Any lasting shift of brightness there shows.
        var patch = 0.0
        if let rb = RGBABitmap(image: result.clampedToExtent().applyingGaussianBlur(sigma: Double(side * 0.015)).cropped(to: result.extent), extent: box),
           let qb = RGBABitmap(image: original.clampedToExtent().applyingGaussianBlur(sigma: Double(side * 0.015)).cropped(to: original.extent), extent: box) {
            var diffs: [Float] = []
            for y in Swift.stride(from: 0, to: h, by: stride_ * 2) {
                for x in Swift.stride(from: 0, to: w, by: stride_ * 2) {
                    let i = y * w + x
                    guard g.pixels[i * 4] < 13, m.pixels[i * 4] < 13 else { continue }
                    func l(_ b: RGBABitmap) -> Float { 0.3 * Float(b.pixels[i * 4]) + 0.59 * Float(b.pixels[i * 4 + 1]) + 0.11 * Float(b.pixels[i * 4 + 2]) }
                    diffs.append(abs(l(rb) - l(qb)))
                }
            }
            if diffs.count > 50 { diffs.sort(); patch = Double(diffs[diffs.count * 98 / 100]) }
        }
        let score = max((meanEdge * 0.7 + edge * 0.15 + flat * 6) * widthShare, patch * 0.8)
        if ProcessInfo.processInfo.environment["SEAMDBG"] != nil {
            print(String(format: "seam: edge mean %.1f worst %.1f, flat %.2f, strip %.1f px, patch %.1f -> %.1f (%d)", meanEdge, edge, flat, width, patch, score, steps.count))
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
    /// How much of the slimming the quality check kept, on each side of the person (1: all).
    struct Ease: Equatable {
        var left: Double
        var right: Double
        static let full = Ease(left: 1, right: 1)
        var amount: Double { max(left, right) }
    }

    /// The quality check's decision in the last `apply` on this thread.
    static var lastSides: Ease {
        get { Thread.current.threadDictionary["MyTune.lastEase"] as? Ease ?? .full }
        set { Thread.current.threadDictionary["MyTune.lastEase"] = newValue }
    }

    /// How much of the slimming was kept in the last `apply` (the larger side; 1: all).
    static var lastEase: Double {
        get { lastSides.amount }
        set { lastSides = Ease(left: newValue, right: newValue) }
    }

    /// Set while rendering the full-size photo: the preview's quality-check decision. The same
    /// decision is used again (so the photo looks exactly like the preview), and the check isn't
    /// repeated on the big photo (it took most of the time there).
    static var forcedEase: Ease? {
        get { Thread.current.threadDictionary["MyTune.forcedEase"] as? Ease }
        set { Thread.current.threadDictionary["MyTune.forcedEase"] = newValue }
    }

    /// Runs `body` with the preview's slimming decision.
    /// Drafts while a slider or finger moves (this thread): quick, simpler edges.
    static var isQuick: Bool {
        get { Thread.current.threadDictionary["MyTune.quick"] as? Bool ?? false }
        set { Thread.current.threadDictionary["MyTune.quick"] = newValue }
    }

    static func quickly<T>(_ body: () -> T) -> T {
        let old = isQuick
        isQuick = true
        defer { isQuick = old }
        return body()
    }

    static func withEase<T>(_ ease: Ease?, _ body: () -> T) -> T {
        let old = forcedEase
        forcedEase = ease
        defer { forcedEase = old }
        return body()
    }

    private static func isPush(_ op: WarpOp) -> Bool { if case .push = op.kind { return true } else { return false } }

    /// Where the left and right side of the person meet: the middle of all moves.
    private static func splitX(_ plan: WarpPlan) -> CGFloat {
        guard !plan.ops.isEmpty else { return 0 }
        return plan.ops.reduce(0) { $0 + $1.center.x } / CGFloat(plan.ops.count)
    }

    /// The plan with each side's moves scaled (0 drops them).
    private static func gentler(_ plan: WarpPlan, _ ease: Ease) -> WarpPlan {
        let split = splitX(plan)
        var gentler = plan
        gentler.ops = plan.ops.compactMap { op in
            let k = CGFloat(op.center.x < split ? ease.left : ease.right)
            guard k > 0 else { return nil }
            var o = op
            switch op.kind {
            case .push(let d, let shift): o.kind = .push(direction: d, shift: shift * k)
            case .magnify(let st): o.kind = .magnify(strength: st * k)
            }
            return o
        }
        return gentler
    }

    private static func unmoved(_ image: CIImage, _ bitmap: MaskBitmap) -> CIImage {
        lastSeam = 0
        lastMovedMask = bitmap.ciImage.transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY)).cropped(to: image.extent)
        return image
    }

    /// Above this the filled strip beside a slimmer outline can be seen (a seam, a band, a blob).
    static let seamLimit = 4.0
    /// For one side on its own, gently slimmed (the last try before no slimming at all): a little
    /// more room, since the strip there is narrow (checked by eye on the hard photos: still clean).
    static let sideSeamLimit = 5.0

    /// `applyOnce`, with the quality check: where the strip a slimmer body uncovers can't be filled
    /// invisibly on this photo, the slimming is made gentler until it can. When that would leave
    /// next to nothing, each side of the body is tried on its own: a side against a busy background
    /// or the photo's edge no longer stops the other side from getting slimmer.
    /// Nothing in the background may look broken, at full size or on a phone.
    static func apply(_ plan: WarpPlan, to image: CIImage, plate: CIImage, mask bitmap: MaskBitmap, others: CIImage? = nil) -> CIImage {
        let pushes = plan.ops.contains(where: isPush)
        if let ease = forcedEase {
            lastSides = ease
            let used = ease == .full || !pushes ? plan : gentler(plan, ease)
            if used.isEmpty { return unmoved(image, bitmap) }
            return applyOnce(used, to: image, plate: plate, mask: bitmap, others: others)
        }
        var result = applyOnce(plan, to: image, plate: plate, mask: bitmap, others: others)
        var seen = lastSeam
        var k: Double = 1
        lastSides = .full
        let checking = ProcessInfo.processInfo.environment["NOEASE"] == nil && pushes
        while checking && seen > seamLimit && k > 0.3 {
            k *= 0.6   // 60 %, 36 %, 22 %
            let again = applyOnce(gentler(plan, Ease(left: k, right: k)), to: image, plate: plate, mask: bitmap, others: others)
            Diag.log(String(format: "seam %.1f: slimming eased to %.0f %%, now %.1f", seen, k * 100, lastSeam))
            if ProcessInfo.processInfo.environment["SEAMDBG"] != nil { print(String(format: "EASE seam %.1f -> %.0f %%, now %.1f", seen, k * 100, lastSeam)) }
            result = again; seen = lastSeam
            lastSides = Ease(left: k, right: k)
        }
        guard checking && seen > seamLimit else { return result }
        // Each side on its own, as strong as it stays clean.
        let split = splitX(plan)
        var sides = Ease(left: 0, right: 0)
        for left in [true, false] {
            guard plan.ops.contains(where: { isPush($0) && ($0.center.x < split) == left }) else { continue }
            for step in [1.0, 0.6, 0.36, 0.22, 0.14] {
                let tryEase = left ? Ease(left: step, right: 0) : Ease(left: 0, right: step)
                _ = applyOnce(gentler(plan, tryEase), to: image, plate: plate, mask: bitmap, others: others)
                if ProcessInfo.processInfo.environment["SEAMDBG"] != nil { print(String(format: "SIDE %@ %.0f %% seam %.1f", left ? "left" : "right", step * 100, lastSeam)) }
                if lastSeam <= sideSeamLimit {
                    if left { sides.left = step } else { sides.right = step }
                    break
                }
            }
        }
        var tries: [Ease] = []
        if sides.left > 0 && sides.right > 0 { tries.append(sides) }
        if sides.left >= sides.right && sides.left > 0 { tries.append(Ease(left: sides.left, right: 0)) }
        if sides.right > 0 { tries.append(Ease(left: 0, right: sides.right)) }
        if sides.left > 0 && sides.left < sides.right { tries.append(Ease(left: sides.left, right: 0)) }
        for e in tries {
            let img = applyOnce(gentler(plan, e), to: image, plate: plate, mask: bitmap, others: others)
            if lastSeam <= sideSeamLimit {
                lastSides = e
                Diag.log(String(format: "slimming per side: left %.0f %%, right %.0f %%", e.left * 100, e.right * 100))
                if ProcessInfo.processInfo.environment["SEAMDBG"] != nil { print(String(format: "SIDES left %.0f %% right %.0f %%, seam %.1f", e.left * 100, e.right * 100, lastSeam)) }
                return img
            }
        }
        // Nothing stays clean: no slimming at all on this photo, the person stays where they were.
        lastSides = Ease(left: 0, right: 0)
        return unmoved(image, bitmap)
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
        if isQuick {
            // A draft while a finger moves: the moved person over the plain fill, none of the
            // careful edge work (that comes with the sharp picture on release).
            let movedMask = firm(Warper.applyUnchecked(free, to: solid))
            let gone = movedMask.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: mask])
                .applyingFilter("CIColorClamp")
                .applyingGaussianBlur(sigma: Double(max(1, side0 * 0.003))).cropped(to: extent)
            let background = plate.cropped(to: extent)
                .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: gone]).cropped(to: extent)
            lastSeam = 0
            return movedPerson.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background,
                                                                              kCIInputMaskImageKey: movedMask]).cropped(to: extent)
        }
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
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0075)]).cropped(to: extent)
        let gone = goneRaw.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: opened])
            .applyingGaussianBlur(sigma: Double(max(1, side * 0.002)))
            .cropped(to: extent)
            // Only where the person really was, with their whole soft edge: the old outline's dark
            // fringe (hair, a dark dress, the soft cut-out edge) is replaced too, or it stayed as a
            // grey shadow line beside the slimmer body. Further out the background is the photo's own.
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey:
                mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.007)]).cropped(to: extent)])
            .cropped(to: extent)
        // The real background that stays visible right beside the uncovered strip (never the person).
        let personNow = mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: movedMask])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0015)])
            .cropped(to: extent)
        // The clean background the fill's brightness is matched to: beyond the person's soft dark
        // fringe (matching to that fringe darkened the whole strip into a shadow).
        let personFringe = personNow.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0065)])
            .cropped(to: extent)
        let ring = gone.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey:
                gone.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.013)]).cropped(to: extent)])
            .applyingFilter("CIColorClamp").cropped(to: extent)   // wider − strip
        let beside = personFringe.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: ring])
            .applyingFilter("CIColorClamp").cropped(to: extent)   // ring − person
        // Where lines cross the outline (a chair back, a sofa edge, a door frame), the strip is
        // filled by carrying the real background straight in across the outline, so every line
        // simply continues; copied patches broke those lines into blobs.
        var plateUsed = plate.cropped(to: extent)
        // First choice: the photo's own background, mirrored in (sharp, with its own grain).
        var realFill: CIImage?   // fill made of the photo's own pixels: no matching, no added grain
        if ProcessInfo.processInfo.environment["NOMIRROR"] == nil,
           let mirror = mirrored(image, mask: mask, side: side, avoid: others.map { o in
               o.transformed(by: CGAffineTransform(translationX: -o.extent.minX, y: -o.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: extent.width / max(o.extent.width, 1), y: extent.height / max(o.extent.height, 1)))
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)).cropped(to: extent) }) {
            plateUsed = mirror.composited(over: plateUsed).cropped(to: extent)
            realFill = mirror
        }
        if ProcessInfo.processInfo.environment["NOEXTRUDE"] == nil,
           let ext = extruded(image, mask: mask, side: side, lineOnly: ProcessInfo.processInfo.environment["OLDEXT"] == nil) {
            plateUsed = ProcessInfo.processInfo.environment["OLDEXT"] == nil ? ext.composited(over: plateUsed).cropped(to: extent) : ext
            if let mirror = realFill { realFill = ext.composited(over: mirror).cropped(to: extent) }
        }
        var matched = matching(plateUsed, to: image, area: gone, around: beside)
        // The fill comes from a smaller picture and is smoother than the photo at full size: the
        // photo's own fine grain (sensor noise, wall texture) is added back at the level of the
        // background right beside the strip, so the strip doesn't show as a smooth soft band.
        if ProcessInfo.processInfo.environment["NOGRAIN"] == nil, let grained = withGrain(matched, photo: image, hole: personFringe.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: gone]).cropped(to: extent)) {
            matched = grained
        }
        if let realFill { matched = realFill.composited(over: matched).cropped(to: extent) }
        let filledBackground = matched.cropped(to: extent)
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
        var awayMask: CIImage?
        if let others {
            let sized = others.transformed(by: CGAffineTransform(translationX: -others.extent.minX, y: -others.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: extent.width / max(others.extent.width, 1), y: extent.height / max(others.extent.height, 1)))
            let away = sized.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.004)])
                .applyingFilter("CIColorInvert").cropped(to: extent)
            gaps = gaps.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: away]).cropped(to: extent)
            awayMask = away.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: max(2, side * 0.02)]).cropped(to: extent)
        }
        let keep = gaps.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: movedMask]).cropped(to: extent)
        // Busy, irregular background (water, leaves, gravel, crowds, glass reflections): there the
        // background is gently pulled along with the outline instead of filled. A soft stretch of an
        // irregular texture can't be seen; a filled strip in it could. Straight lines and smooth
        // surfaces (a door frame, a wall) are never bent: those keep the fill, which is clean there.
        var background = filledBackground
        if ProcessInfo.processInfo.environment["TEXWARP"] != nil,
           var w = textureWeight(plate.cropped(to: extent), side: side) {
            let zone = mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: movedMask])
                .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.03)])
                .applyingGaussianBlur(sigma: Double(max(1, side * 0.01))).cropped(to: extent)
            w = w.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: zone]).cropped(to: extent)
            if let awayMask { w = w.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: awayMask]).cropped(to: extent) }
            lastTextureWarp = w
            // The background's stretch reaches further out than the person's move, so it is spread
            // over a wider band (gentle, never a smeared streak right at the outline).
            var wide = free
            wide.ops = free.ops.map { var o = $0; o.reachOutside = max(o.reachOutside * 3, o.reachInside); return o }
            // Stretched is the clean background without the person (their soft dark edge and stray
            // hair would otherwise be dragged out over the wall as a grey shadow).
            let cleanBackground = ProcessInfo.processInfo.environment["OLDSTRETCH"] != nil ? image : plate.cropped(to: extent)
            let stretched = Warper.applyUnchecked(wide, to: cleanBackground)
            background = stretched.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background,
                                                                                    kCIInputMaskImageKey: w]).cropped(to: extent)
        } else {
            lastTextureWarp = nil
        }
        let layered = movedPerson.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background,
                                                                                 kCIInputMaskImageKey: keep])
            .cropped(to: extent)
        lastSeam = forcedEase != nil ? 0 : seam(in: layered, original: image, clean: matched.cropped(to: extent).applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.007)]).cropped(to: extent)]).cropped(to: extent), strip: gone, opened: goneRaw, person: personNow, area: plan.ops.reduce(CGRect.null) { $0.union($1.bounds) }
            .offsetBy(dx: extent.minX, dy: extent.minY).insetBy(dx: -side * 0.01, dy: -side * 0.01).intersection(extent))
        // Nothing can change beyond where the moves reach: there the photo stays exactly as it was.
        var reach = CGRect.null
        for op in plan.ops { reach = reach.union(op.bounds) }
        guard plan.legs == nil, !reach.isNull else { return layered }
        let area = reach.offsetBy(dx: extent.minX, dy: extent.minY).insetBy(dx: -side * 0.01, dy: -side * 0.01).intersection(extent)
        return layered.cropped(to: area).composited(over: image).cropped(to: extent)
    }
}
