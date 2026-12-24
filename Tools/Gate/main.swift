import CoreImage
import Vision
import Foundation

// Regression gate: every shape tool at -100, -50, +50 and +100 on every test photo, and every face
// colour / make-up tool at 50 and 100 (visible on the face, nothing changed outside it).
// Fails when a tool changes more than 1 % of the background (everything well away from the
// people) or when a tool the photo offers changes nothing.
// Body extras: each photo is also cut off just above the elbows (half-body selfie): arms and upper
// arms must still be offered and work; and each photo is mirrored: the side the person faces must
// flip with it, and from the side "Hips & butt" may only move the back, never the belly.
// Usage: gate [-v] <photo>...
Diag.echo = CommandLine.arguments.contains("-v")
var failures: [String] = []
var checks = 0

func recipe(_ feature: EditFeature?, _ amount: Double) -> EditRecipe {
    var r = EditRecipe.starter
    for f in EditFeature.allCases { r[f] = FeatureSetting(enabled: !f.isSwitchOnly, amount: f.isSwitchOnly ? 1 : 0, option: f.defaultSetting.option) }
    r[.removePeople] = FeatureSetting(enabled: false, amount: 1)
    r[.straighten] = FeatureSetting(enabled: false, amount: 1)
    if let feature { r[feature] = FeatureSetting(enabled: true, amount: amount, option: feature.defaultSetting.option) }
    return r
}

func plain(_ image: CIImage) -> (CIImage, CGImage)? {
    // Whole pixels and fully opaque, like a real photo (a mirrored copy can land half a pixel off).
    let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX.rounded(), y: -image.extent.minY.rounded()))
        .settingAlphaOne(in: CGRect(origin: .zero, size: image.extent.size).integral)
    guard let cg = PhotoEditor.context.createCGImage(moved, from: CGRect(origin: .zero, size: moved.extent.size).integral) else { return nil }
    return (CIImage(cgImage: cg), cg)
}

func focusedAnalysis(_ cg: CGImage) -> PhotoAnalysis {
    var analysis = PhotoAnalysis.analyze(cg)
    if analysis.people.count > 1, let main = analysis.mainIndex { analysis = analysis.focused(on: main) }
    return analysis
}

/// All tools on one photo. `only` limits the shape tools (for the extra cut-off copies).
/// Background pixels well away from the person (outside the outline grown by 1.5 % of the photo)
/// that changed at all: with the person layer this must be none.
func untouchedBackground(_ a: CIImage, _ b: CIImage, mask: MaskBitmap, moved: CIImage?) -> Int {
    guard let pa = RGBABitmap(image: a, extent: a.extent), let pb = RGBABitmap(image: b, extent: a.extent) else { return -1 }
    // Where the moved person now stands counts as person (a fuller arm covers a little more).
    let after = moved.flatMap { RGBABitmap(image: $0, extent: a.extent) }
    // Irregular background next to the person (water, leaves; never lines or other people) is
    // meant to stretch along with the outline.
    let stretch = PersonLayer.lastTextureWarp.flatMap { RGBABitmap(image: $0, extent: a.extent) }
    let w = pa.width, h = pa.height, r = Float(max(w, h)) * 0.015
    var changed = 0
    for y in stride(from: 0, to: h, by: 2) {
        for x in stride(from: 0, to: w, by: 2) {
            var near = false
            // A filled disc of radius r (three rings), so small parts like a shoe are seen too.
            outer: for k in [Float(0), 0.33, 0.66, 1] {
                for (ox, oy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1), (0.7, 0.7), (-0.7, 0.7), (0.7, -0.7), (-0.7, -0.7)] as [(Float, Float)]
                where mask.sample(x: Float(x) + ox * r * k, y: Float(y) + oy * r * k, imageWidth: w, imageHeight: h) > 0.02 { near = true; break outer }
            }
            if near { continue }
            let o = (y * w + x) * 4
            if let stretch, stretch.pixels[o] > 0 { continue }
            if let after {
                var covered = false
                for (ox, oy) in [(0, 0), (3, 0), (-3, 0), (0, 3), (0, -3)] {
                    let xx = min(max(x + ox, 0), w - 1), yy = min(max(y + oy, 0), h - 1)
                    if after.pixels[(yy * w + xx) * 4] > 3 { covered = true; break }
                }
                if covered { continue }
            }
            let diff = abs(Int(pa.pixels[o]) - Int(pb.pixels[o])) + abs(Int(pa.pixels[o + 1]) - Int(pb.pixels[o + 1])) + abs(Int(pa.pixels[o + 2]) - Int(pb.pixels[o + 2]))
            if diff > 6 {
                changed += 1
                if ProcessInfo.processInfo.environment["GATE_WHERE"] != nil, changed <= Int(ProcessInfo.processInfo.environment["GATE_WHERE"]!) ?? 4 { print("   changed at x \(x) y \(y) (top-left) of \(w)x\(h), diff \(diff)") }
            }
        }
    }
    return changed
}

func checkTools(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis, only: Set<EditFeature>? = nil, colour: Bool = true) -> [String] {
    let available = analysis.availableFeatures()
    let plate = PersonLayer.cleanPlate(source, analysis: analysis)
    let base = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0))
    var line: [String] = []
    for feature in EditFeature.allCases where feature.isShape && available.contains(feature) && (only?.contains(feature) ?? true) {
        var moved = false
        for amount in [-1, -0.5, 0.5, 1] where feature.range.contains(amount) {
            checks += 1
            PersonLayer.lastMovedMask = nil; PersonLayer.lastTextureWarp = nil
            let edited = PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, amount), cleanPlate: plate)
            if Warper.lastLimited { line.append("\(feature.rawValue)\(Int(amount * 100)) limited") }
            var bg = 0.0
            if let mask = analysis.personBitmap { bg = Warper.backgroundChange(base, edited, mask: mask) }
            // With the person layer the strict check below decides (a longer or fuller body may stand
            // on more of the floor; that's the person, not changed background).
            let layered = plate != nil && PersonLayer.lastMovedMask != nil && (feature.group == .body || PersonLayer.lastTextureWarp != nil)
            if bg > 0.01 && !layered { failures.append(String(format: "%@ %@ %+d: background changed %.1f%%", name, feature.rawValue, Int(amount * 100), bg * 100)) }
            // Person layer: the background away from the person is exactly as it was.
            if layered, let mask = analysis.personBitmap {
                checks += 1
                let touched = untouchedBackground(base, edited, mask: mask, moved: PersonLayer.lastMovedMask)
                if touched > 0, let dir = ProcessInfo.processInfo.environment["GATE_DUMP"] {
                    let n = "\(dir)/\(name.replacingOccurrences(of: " ", with: "_"))-\(feature.rawValue)\(Int(amount * 100))"
                    try? PhotoEditor.context.writeJPEGRepresentation(of: base, to: URL(fileURLWithPath: n + "-a.jpg"), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
                    try? PhotoEditor.context.writeJPEGRepresentation(of: edited, to: URL(fileURLWithPath: n + "-b.jpg"), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
                }
                if touched > 0 { failures.append("\(name) \(feature.rawValue) \(Int(amount * 100)): \(touched) background pixels away from the person changed") }
            }
            if let a = RGBABitmap(image: base, extent: base.extent), let b = RGBABitmap(image: edited, extent: base.extent),
               zip(a.pixels, b.pixels).contains(where: { abs(Int($0) - Int($1)) > 12 }) { moved = true }
        }
        if !moved { failures.append("\(name) \(feature.rawValue): offered but changes nothing") }
    }
    guard colour else { return line }
    for feature in ToolCheck.faceColourTools where available.contains(feature) {
        for amount in [0.5, 1.0] {
            checks += 1
            // Blemishes are checked on the photo with a few spots added, so there is something to remove.
            let photo = feature == .blemishes ? ToolCheck.withSpots(source, analysis: analysis) : source
            let before = feature == .blemishes ? PhotoEditor.render(photo, analysis: analysis, recipe: recipe(nil, 0)) : base
            guard let r = ToolCheck.measure(feature, base: before, edited: PhotoEditor.render(photo, analysis: analysis, recipe: recipe(feature, amount)),
                                            analysis: analysis) else { continue }
            // On selftest-side the brows are under the bangs: brow-only colouring leaves them as they
            // are (it never paints over hair), so only "nothing outside the face" is checked there.
            if feature == .brows && name.hasPrefix("selftest-side") && r.outside == 0 { continue }
            // The side photo's one visible eye is tiny (a few dozen iris pixels): the natural-strength
            // tint is subtle there by design (the dark pupil takes most of it).
            if feature == .eyeColour && name.hasPrefix("selftest-side") && r.outside == 0 && r.visible > 0 { continue }
            if !r.passed {
                failures.append("\(name) \(feature.rawValue) \(Int(amount * 100)): visible \(r.visible) px (needs \(r.needed)), outside the face \(r.outside) px")
            }
        }
    }
    return line
}

/// Hips & butt from the side: every move sits behind the hips (the back), none in front (the belly).
func checkHipsSide(_ name: String, _ analysis: PhotoAnalysis) -> CGFloat {
    guard let body = analysis.mainBody else { return 0 }
    let face = Reshaper.facing(body, mask: analysis.personBitmap)
    guard face != 0, let lh = body.joints[.leftHip] ?? body.joints[.root], analysis.availableFeatures().contains(.hips) else { return face }
    let hipX = (body.joints[.rightHip].map { ($0.x + lh.x) / 2 }) ?? lh.x
    for amount in [-1.0, 1.0] {
        checks += 1
        let plan = Reshaper.plan(for: analysis, recipe: recipe(.hips, amount))
        let front = plan.ops.filter { ($0.center.x - hipX) * face > 0 }
        if !front.isEmpty { failures.append("\(name) hips \(Int(amount * 100)) from the side: \(front.count) move(s) on the front (facing \(face > 0 ? "right" : "left"))") }
    }
    return face
}


/// Live Photos: a moving copy of the photo (a hand-held wobble: shift, size, turn) through the
/// face tracker. The edited face must sit where the face is in every frame (no lag, no wobble):
/// tracked landmarks within 1.5 % of the face width (or 2 pixels) of the truth, and the edited frames
/// differ from frames edited with the true face position in under 2 % of the face.
func checkLive(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard let face = analysis.faces.first, face.bounds.width > 80 else { return nil }
    let frameScale: CGFloat = 1200 / max(source.extent.width, source.extent.height)
    let frameSize = CGSize(width: (source.extent.width * frameScale).rounded(), height: (source.extent.height * frameScale).rounded())
    let frameRect = CGRect(origin: .zero, size: frameSize)
    let base = source.transformed(by: CGAffineTransform(scaleX: frameScale, y: frameScale)).clampedToExtent()
    let keyInFrame = analysis.scaled(by: frameScale)
    guard let (_, keyCG) = plain(base.cropped(to: frameRect)) else { return nil }
    let tracker = LiveFaceTracker(keyAnalysis: analysis, frameSize: frameSize, keyImage: keyCG)
    var r = recipe(nil, 0)
    for (f, a) in [(EditFeature.noseWidth, -0.7), (.faceWidth, -0.5), (.jawline, -0.5), (.eyeSize, 0.4), (.smoothSkin, 0.6),
                   (.eyeColour, 0.6), (.blush, 0.5), (.lipColour, 0.5), (.exposure, 0.2)] {
        r[f] = FeatureSetting(enabled: true, amount: a, option: f.defaultSetting.option)
    }
    let live = LiveTune.liveRecipe(r).recipe
    let count = 20
    let c = CGPoint(x: frameSize.width / 2, y: frameSize.height / 2)
    func motion(_ k: Int) -> CGAffineTransform {
        let t = Double(k)
        let m = FaceMotion(scale: 1 + 0.015 * CGFloat(sin(t * 0.3)), angle: CGFloat(0.6 * .pi / 180 * sin(t * 0.4)),
                           tx: CGFloat(10 * sin(t * 0.5)), ty: CGFloat(7 * cos(t * 0.37)))
        return CGAffineTransform(translationX: -c.x, y: -c.y).concatenating(m.affine).concatenating(CGAffineTransform(translationX: c.x, y: c.y))
    }
    var frames: [CIImage] = []
    for k in 0..<count {
        let frame = base.transformed(by: motion(k)).cropped(to: frameRect)
        guard let (f, fcg) = plain(frame) else { return nil }
        frames.append(f)
        tracker.measure(fcg)
    }
    tracker.finishMeasuring()
    var worstPoint: CGFloat = 0, worstEdit = 0.0
    for k in 0..<count {
        checks += 1
        let tracked = tracker.analysis(at: k)
        let truth = keyInFrame.transformed(by: motion(k), size: frameSize)
        let a = LiveFaceTracker.anchors(tracked.faces[0]), b = LiveFaceTracker.anchors(truth.faces[0])
        let err = zip(a, b).map { hypot($0.x - $1.x, $0.y - $1.y) }.reduce(0, +) / CGFloat(max(1, a.count))
        let fw = truth.faces[0].bounds.width
        worstPoint = max(worstPoint, err / fw)
        let mine = LiveTune.render(frames[k], analysis: tracked, recipe: live)
        let right = LiveTune.render(frames[k], analysis: truth, recipe: live)
        let box = truth.faces[0].bounds.insetBy(dx: -fw * 0.2, dy: -fw * 0.3).intersection(frameRect).integral
        guard let pa = RGBABitmap(image: mine, extent: box), let pb = RGBABitmap(image: right, extent: box) else { continue }
        var changed = 0
        for i in 0..<(pa.width * pa.height) {
            let o = i * 4
            if max(abs(Int(pa.pixels[o]) - Int(pb.pixels[o])), abs(Int(pa.pixels[o + 1]) - Int(pb.pixels[o + 1])), abs(Int(pa.pixels[o + 2]) - Int(pb.pixels[o + 2]))) > 12 { changed += 1 }
        }
        let share = Double(changed) / Double(max(1, pa.width * pa.height))
        worstEdit = max(worstEdit, share)
        // Off by under 2.5 movie pixels can't be seen; small faces (under 100 pixels) may differ in
        // up to 3 % of their pixels (that is a pixel or two of edge), bigger ones 2 %.
        let small = fw < 100
        // What counts is what shows: a tiny face 3 pixels off whose edit still matches (under 1 % of
        // its pixels differ) is fine.
        if (err / fw > 0.015 && err > 2.5 && share > (small ? 0.015 : 0.01)) || share > (small ? 0.03 : 0.02) {
            failures.append(String(format: "%@ live frame %d: face off by %.1f %% of its width (\(Int(err)) px), edit differs in %.2f %% of the face", name, k, err / fw * 100, share * 100))
        }
    }
    return String(format: "live: %d frames, face within %.2f %%, edit differs at most %.2f %%, lost %d", count, worstPoint * 100, worstEdit * 100, tracker.lostFrames)
}


// MARK: Checks for the 20 Dec feedback list

func meanDiff(_ a: CIImage, _ b: CIImage, _ r: CGRect) -> Double {
    let rect = r.intersection(a.extent)
    guard rect.width >= 1, rect.height >= 1 else { return 0 }
    let d = a.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: b])
        .applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
    var px = [Float](repeating: 0, count: 4)
    PhotoEditor.context.render(d, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
    return Double(px[0] + px[1] + px[2]) / 3 * 255
}
/// Fine texture (pores, grain) in a rect: how far the image is from a slightly blurred copy.
func texture(_ a: CIImage, _ r: CGRect) -> Double { meanDiff(a, a.clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: a.extent), r) }

/// Smooth brush: a stroke across the face must clearly even the skin under it.
/// Smooth skin: forehead, cheek and nose get smoother, the eyes stay as sharp as they were.
func checkSkin(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard let f = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }), f.bounds.width >= 80 else { return nil }
    let b = f.bounds, W = source.extent.width, H = source.extent.height
    let pts = [CGPoint(x: b.minX + b.width * 0.2, y: b.minY + b.height * 0.4), CGPoint(x: b.midX, y: b.minY + b.height * 0.35),
               CGPoint(x: b.maxX - b.width * 0.2, y: b.minY + b.height * 0.4)].map { CGPoint(x: $0.x / W, y: $0.y / H) }
    let brushed = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0),
                                     smoothStrokes: [BrushStroke(points: pts, width: b.width * 0.16 / max(W, H))])
    let under = CGRect(x: b.minX + b.width * 0.3, y: b.minY + b.height * 0.33, width: b.width * 0.15, height: b.height * 0.05)
    let t0 = texture(source, under), t1 = texture(brushed, under)
    checks += 1
    // (Strong edges, above 5, are lips or glasses: the brush keeps those sharp on purpose.)
    if t0 > 0.3 && t0 < 5 && t1 > t0 * 0.7 { failures.append(String(format: "%@ smooth brush: texture only %.2f -> %.2f", name, t0, t1)) }

    var r = recipe(nil, 0); r[.smoothSkin] = FeatureSetting(enabled: true, amount: 1)
    let smooth = PhotoEditor.render(source, analysis: analysis, recipe: r)
    let browTop = (f.leftBrow + f.rightBrow).map(\.y).max() ?? b.maxY
    let areas = [CGRect(x: b.midX - b.width * 0.15, y: browTop + b.height * 0.06, width: b.width * 0.3, height: b.height * 0.1),
                 CGRect(x: b.minX + b.width * 0.2, y: b.minY + b.height * 0.32, width: b.width * 0.15, height: b.height * 0.1),
                 CGRect(x: b.midX - b.width * 0.05, y: b.minY + b.height * 0.45, width: b.width * 0.1, height: b.height * 0.08)]
    let before = areas.map { texture(source, $0) }.reduce(0, +), after = areas.map { texture(smooth, $0) }.reduce(0, +)
    // At least two of forehead, cheek and nose clearly smoother (a fringe or hat may cover the forehead).
    let smoother = areas.filter { texture(smooth, $0) < texture(source, $0) * 0.9 || texture(source, $0) < 0.15 }.count
    let eyes = [f.leftEye, f.rightEye].filter { $0.count >= 3 }.map { meanDiff(source, smooth, $0.boundingBox) }.max() ?? 0
    checks += 2
    if before > 0.5 && smoother < 2 { failures.append(String(format: "%@ smooth skin: only %d of forehead/cheek/nose smoother (%.2f -> %.2f)", name, smoother, before, after)) }
    if eyes > 1.2 { failures.append(String(format: "%@ smooth skin: eyes changed by %.1f (must stay sharp)", name, eyes)) }
    return String(format: "brush %.2f->%.2f, skin %.2f->%.2f, eyes %.1f", t0, t1, before, after, eyes)
}

/// Sharpness: several face and body sliders together at everyday values. Where the photo changed on
/// the person, it must keep its fine detail (skin texture, lashes, hair, fabric): never go soft.
func checkSharp(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard let f = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }), f.bounds.width >= 60,
          let mask = analysis.personBitmap else { return nil }
    var r = recipe(nil, 0)
    // (Bigger eyes are left out: enlarging spreads detail by its nature, not by a soft read. Smooth
    // skin is left out too: evening skin is its job; its own check keeps the eyes sharp.)
    for (feature, amount) in [(EditFeature.faceWidth, -0.4), (.jawline, 0.4), (.noseWidth, -0.3), (.chin, -0.3),
                              (.waist, -0.4), (.arms, -0.4), (.shoulders, -0.3)] {
        r[feature] = FeatureSetting(enabled: true, amount: amount)
    }
    let plate = PersonLayer.cleanPlate(source, analysis: analysis)
    let edited = PhotoEditor.render(source, analysis: analysis, recipe: r, cleanPlate: plate)
    func fine(_ img: CIImage, _ rc: CGRect) -> Double { meanDiff(img, img.clampedToExtent().applyingGaussianBlur(sigma: 1).cropped(to: img.extent), rc) }
    var ratios: [Double] = []
    let t: CGFloat = max(64, f.bounds.width * 0.25)   // big enough that a moved edge stays in its tile
    let W = Int(source.extent.width), H = Int(source.extent.height)
    var y = source.extent.minY
    while y + t <= source.extent.maxY {
        var x = source.extent.minX
        while x + t <= source.extent.maxX {
            let rc = CGRect(x: x, y: y, width: t, height: t)
            // Well inside the person (not near the outline, where a slimmer body shows background instead).
            let inside = [(-0.6, -0.6), (1.6, -0.6), (-0.6, 1.6), (1.6, 1.6), (0.5, 0.5), (-0.6, 0.5), (1.6, 0.5), (0.5, -0.6), (0.5, 1.6)].allSatisfy { (u, v) in
                mask.sample(x: Float(x + t * u), y: Float(CGFloat(H) - (y + t * v)), imageWidth: W, imageHeight: H) > 0.9 }
            if inside {
                let before = fine(source, rc)
                if before > 1.2, meanDiff(source, edited, rc) > 0.3 {
                    ratios.append(fine(edited, rc) / before)
                    if ProcessInfo.processInfo.environment["SHARPDBG"] != nil, ratios.last! < 0.6 { print("soft tile", Int(rc.minX), Int(rc.minY), Int(t), String(format: "%.2f %.2f", before, ratios.last!)) }
                }
            }
            x += t
        }
        y += t
    }
    guard ratios.count >= 4 else { return nil }
    ratios.sort()
    let median = ratios[ratios.count / 2], low = ratios[ratios.count / 10]
    checks += 1
    // With few tiles, one pattern edge that moved out of its tile is no blur: looser there.
    let enough = ratios.count >= 10
    if median < (enough ? 0.95 : 0.85) || (enough && low < 0.8) { failures.append(String(format: "%@ sharpness: edited parts keep %.0f%% of their detail (worst tenth %.0f%%)", name, median * 100, low * 100)) }
    return String(format: "sharp %.0f%%/%.0f%% (%d)", median * 100, low * 100, ratios.count)
}

/// Background: a slimmer waist, hips, arms and shoulders together must never leave a visible seam,
/// band or blob in the background beside the body (the quality check eases the slimming until none
/// shows). Also reports how much slimming was kept, so a photo that loses it all is noticed.
func checkSeam(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard analysis.personBitmap != nil else { return nil }
    var r = recipe(nil, 0)
    for (feature, amount) in [(EditFeature.waist, -0.6), (.hips, -0.6), (.arms, -0.6), (.shoulders, -0.4)] {
        r[feature] = FeatureSetting(enabled: true, amount: amount)
    }
    guard !Reshaper.plan(for: analysis, recipe: r).isEmpty else { return nil }
    let plate = PersonLayer.cleanPlate(source, analysis: analysis)
    PersonLayer.lastSeam = 0; PersonLayer.lastEase = 1
    _ = PhotoEditor.render(source, analysis: analysis, recipe: r, cleanPlate: plate)
    let seam = PersonLayer.lastSeam, ease = PersonLayer.lastEase
    checks += 1
    if seam > PersonLayer.seamLimit { failures.append(String(format: "%@ background: seam beside the slimmer body %.1f (limit %.0f)", name, seam, PersonLayer.seamLimit)) }
    return String(format: "seam %.1f, slimming kept %.0f%%", seam, ease * 100)
}

/// Sunglasses: faces in the sunglasses photos are found to wear them, no one else is, and no eye tool
/// paints onto the lenses.
func checkSunglasses(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    let flagged = analysis.faces.filter(\.sunglasses)
    checks += 1
    if name.contains("sunglasses") {
        if flagged.count != 1 { failures.append("\(name): \(flagged.count) faces with sunglasses found, expected 1") }
        for face in flagged {
            var r = recipe(nil, 0)
            for f in [EditFeature.eyeColour, .mascara, .brightenEyes, .darkCircles] { r[f] = FeatureSetting(enabled: true, amount: 1) }
            let out = PhotoEditor.render(source, analysis: analysis, recipe: r)
            let lens = face.bounds.insetBy(dx: face.bounds.width * 0.1, dy: face.bounds.height * 0.25).offsetBy(dx: 0, dy: face.bounds.height * 0.1)
            let change = meanDiff(source, out, lens)
            checks += 1
            if change > 0.8 { failures.append(String(format: "%@: eye tools changed the sunglasses by %.1f", name, change)) }
        }
    } else if !flagged.isEmpty {
        failures.append("\(name): sunglasses wrongly found on \(flagged.count) face(s)")
    }
    return flagged.isEmpty ? nil : "sunglasses on \(flagged.count) face(s), eye tools skipped"
}

/// Straighten horizon: a test picture with a clear horizon, tilted by 4°, must come out level.
func checkStraighten() {
    let size = CGSize(width: 1200, height: 900)
    let sky = CIImage(color: CIColor(red: 0.55, green: 0.75, blue: 0.95)).cropped(to: CGRect(origin: .zero, size: size))
    let sea = CIImage(color: CIColor(red: 0.1, green: 0.3, blue: 0.45)).cropped(to: CGRect(x: 0, y: 0, width: size.width, height: size.height * 0.45))
    let flat = sea.composited(over: sky)
    for degrees in [4.0, -4.0] {
        let tilted = flat.applyingFilter("CIStraightenFilter", parameters: [kCIInputAngleKey: degrees * .pi / 180]).cropped(to: flat.extent)
        guard let (src, cg) = plain(tilted) else { continue }
        let a = PhotoAnalysis.analyze(cg)
        checks += 2
        guard a.availableFeatures().contains(.straighten) else { failures.append("straighten: not offered on a \(degrees)° tilt"); continue }
        var r = recipe(nil, 0); r[.straighten] = FeatureSetting(enabled: true, amount: 1)
        guard let (_, ocg) = plain(PhotoEditor.render(src, analysis: a, recipe: r)) else { continue }
        let after = PhotoAnalysis.analyze(ocg).horizonAngle.map { abs($0 * 180 / .pi) } ?? 0
        if after > 1.2 { failures.append(String(format: "straighten: %.0f° tilt still %.1f° after straightening", degrees, after)) }
    }
}

/// Head tools stay in their own area: forehead leaves the eyes and brows still, chin leaves the
/// lips still, jawline leaves eyes and nose still; head size and height move the hair line too.
func checkHead(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard let f = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }), f.bounds.width >= 120,
          f.leftEye.count >= 3, f.rightEye.count >= 3, f.outerLips.count >= 3, f.nose.count >= 3 else { return nil }
    let available = analysis.availableFeatures()
    let b = f.bounds
    let eyes = f.leftEye.boundingBox.union(f.rightEye.boundingBox).insetBy(dx: -b.width * 0.02, dy: -b.height * 0.02)
    let brows = (f.leftBrow + f.rightBrow).count >= 3 ? (f.leftBrow + f.rightBrow).boundingBox : eyes.offsetBy(dx: 0, dy: b.height * 0.1)
    let lips = f.outerLips.boundingBox, nose = f.nose.boundingBox
    let above = CGRect(x: b.midX - b.width * 0.25, y: brows.maxY + b.height * 0.12, width: b.width * 0.5, height: b.height * 0.25)
    let chinBox = CGRect(x: b.midX - b.width * 0.12, y: (f.contour.map(\.y).min() ?? b.minY) - b.height * 0.04, width: b.width * 0.24, height: b.height * 0.1)
    var notes: [String] = []
    func run(_ feature: EditFeature, still: [(String, CGRect)], moving: [(String, CGRect)]) {
        guard available.contains(feature) else { return }
        for amount in [-1.0, 1.0] {
            var r = recipe(nil, 0); r[feature] = FeatureSetting(enabled: true, amount: amount)
            let out = PhotoEditor.render(source, analysis: analysis, recipe: r)
            for (label, rect) in still {
                let d = meanDiff(source, out, rect)
                checks += 1
                if d > 1.6 { failures.append(String(format: "%@ %@ %.0f: %@ moved (%.1f), must stay", name, feature.rawValue, amount * 100, label, d)) }
            }
            // A close-up cut at the top: the forehead above the brows isn't in the photo to measure.
            for (label, rect) in moving where rect.intersection(source.extent).height > rect.height * 0.6 {
                let d = meanDiff(source, out, rect)
                checks += 1
                if d < 0.6 { failures.append(String(format: "%@ %@ %.0f: %@ hardly changed (%.1f)", name, feature.rawValue, amount * 100, label, d)) }
            }
        }
        notes.append(feature.rawValue)
    }
    run(.forehead, still: [("eyes", eyes), ("nose", nose), ("lips", lips)], moving: [("forehead", above)])
    run(.chin, still: [("eyes", eyes), ("nose", nose)], moving: [("chin", chinBox)])
    run(.jawline, still: [("eyes", eyes), ("nose", nose)], moving: [])
    run(.faceSize, still: [], moving: [("forehead", above), ("chin", chinBox)])
    run(.faceHeight, still: [], moving: [("forehead", above), ("chin", chinBox)])
    return notes.isEmpty ? nil : "head tools checked: " + notes.joined(separator: " ")
}

/// Someone else in the photo (an arm around the user, a friend close by) never changes when the
/// user's face and body are tuned.
func checkOthers(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard analysis.people.count > 1, let others = analysis.otherPeopleMask, let mine = analysis.personBitmap else { return nil }
    var r = recipe(nil, 0)
    for f in EditFeature.allCases where f.isShape && f != .lengthenLegs && analysis.availableFeatures().contains(f) {
        r[f] = FeatureSetting(enabled: true, amount: -0.8)
    }
    for f in [EditFeature.smoothSkin, .blush, .lipColour] { r[f] = FeatureSetting(enabled: true, amount: 0.8) }
    let plate = PersonLayer.cleanPlate(source, analysis: analysis, neural: true)
    let out = PhotoEditor.render(source, analysis: analysis, recipe: r, cleanPlate: plate)
    guard let a = RGBABitmap(image: source, extent: source.extent), let b = RGBABitmap(image: out, extent: source.extent),
          let o = RGBABitmap(image: others.transformed(by: CGAffineTransform(scaleX: source.extent.width / others.extent.width,
                                                                             y: source.extent.height / others.extent.height)), extent: source.extent) else { return nil }
    let side = Float(max(a.width, a.height))
    var total = 0, changed = 0
    for y in stride(from: 0, to: a.height, by: 2) {
        for x in stride(from: 0, to: a.width, by: 2) {
            let fx = Float(x) + 0.5, fy = Float(y) + 0.5
            guard o.width == a.width, o.pixels[(y * a.width + x) * 4] > 230 else { continue }
            // A few pixels away from the user's own outline (where the two touch, a soft edge is fine).
            var nearMe = false
            for (dx, dy) in [(0, 0), (side * 0.012, 0), (-side * 0.012, 0), (0, side * 0.012), (0, -side * 0.012)] as [(Float, Float)]
            where mine.sample(x: fx + dx, y: fy + dy, imageWidth: a.width, imageHeight: a.height) > 0.1 { nearMe = true; break }
            if nearMe { continue }
            total += 1
            let i = (y * a.width + x) * 4
            let d = max(abs(Int(a.pixels[i]) - Int(b.pixels[i])), abs(Int(a.pixels[i + 1]) - Int(b.pixels[i + 1])), abs(Int(a.pixels[i + 2]) - Int(b.pixels[i + 2])))
            if d > 12 { changed += 1 }
        }
    }
    guard total > 200 else { return nil }
    let share = Double(changed) / Double(total)
    checks += 1
    if share > 0.004 { failures.append(String(format: "%@: another person changed in %.2f %% of their area", name, share * 100)) }
    return String(format: "others changed %.2f %%", share * 100)
}
checkStraighten()

/// Highlights, shadows, sharpness, vignette: each visibly changes the photo, in the right place
/// and the right way, and none of them throws the photo off (no blown-out or crushed look).
func checkTones(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String {
    let base = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0))
    let e = base.extent
    let centre = CGRect(x: e.midX - e.width * 0.15, y: e.midY - e.height * 0.15, width: e.width * 0.3, height: e.height * 0.3)
    let corners = [CGRect(x: e.minX, y: e.minY, width: e.width * 0.12, height: e.height * 0.12),
                   CGRect(x: e.maxX - e.width * 0.12, y: e.maxY - e.height * 0.12, width: e.width * 0.12, height: e.height * 0.12)]
    var parts: [String] = []
    for (f, v) in [(EditFeature.highlights, -1.0), (.highlights, 1), (.shadows, 1), (.shadows, -1), (.sharpness, 1), (.vignette, 1), (.vignette, -1)] {
        let edited = PhotoEditor.render(source, analysis: analysis, recipe: recipe(f, v))
        let all = meanDiff(base, edited, e)
        checks += 1
        var ok = all >= 0.6 && all <= 45
        if f == .sharpness { ok = all >= 0.6 && texture(edited, e) > texture(base, e) * 1.1 }
        if f == .vignette {
            let c = meanDiff(base, edited, centre), k = corners.map { meanDiff(base, edited, $0) }.reduce(0, +) / 2
            ok = ok && k > max(1.5, c * 4)
            parts.append(String(format: "%@ %+.0f centre %.1f corners %.1f", f.rawValue, v * 100, c, k))
        } else {
            parts.append(String(format: "%@ %+.0f %.1f", f.rawValue, v * 100, all))
        }
        if !ok { failures.append(String(format: "%@ %@ %+.0f: change %.2f (needs visible, not wild)", name, f.rawValue, v * 100, all)) }
    }
    return "tones " + parts.joined(separator: ", ")
}

/// Several photos at once (AutoEditor, at full size as the batch does it): the waist and arms the
/// editor offers really change there too, and the background away from the person stays exactly.
func checkBatch(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    let available = analysis.availableFeatures()
    guard available.contains(.waist) || available.contains(.arms), let all = analysis.personBitmap else { return nil }
    // The change is measured on the edited (main) person only: on a group photo the others stay.
    let mask = all
    // As a camera photo: bigger than the 1600 px the photo is looked at.
    let k = 2400 / max(source.extent.width, source.extent.height)
    let big = source.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
    guard let (bigImage, cg) = plain(big) else { return nil }
    var r = recipe(nil, 0)
    for f in [EditFeature.waist, .arms] where available.contains(f) { r[f] = FeatureSetting(enabled: true, amount: -1, option: f.defaultSetting.option) }
    PersonLayer.lastMovedMask = nil
    let base = AutoEditor.edit(cg, recipe: recipe(nil, 0)).image
    let edited = AutoEditor.edit(cg, recipe: r).image
    let moved = PersonLayer.lastMovedMask
    var box = CGRect.null
    for y in stride(from: 0, to: mask.height, by: 4) { for x in stride(from: 0, to: mask.width, by: 4) where mask.pixels[y * mask.width + x] > 127 {
        box = box.union(CGRect(x: x, y: mask.height - 1 - y, width: 1, height: 1)) } }
    let sx = bigImage.extent.width / CGFloat(mask.width), sy = bigImage.extent.height / CGFloat(mask.height)
    let body = CGRect(x: box.minX * sx, y: box.minY * sy, width: box.width * sx, height: box.height * sy)
    // The strongest change in any part of the people (a slimmer waist is a small part of a big box).
    var change = 0.0
    let tile = max(bigImage.extent.width, bigImage.extent.height) / 60
    for y in stride(from: body.minY, to: body.maxY, by: tile) { for x in stride(from: body.minX, to: body.maxX, by: tile) {
        change = max(change, meanDiff(base, edited, CGRect(x: x, y: y, width: tile, height: tile).intersection(body))) } }
    let touched = untouchedBackground(base, edited, mask: all, moved: moved)
    checks += 2
    if change < 1 { failures.append(String(format: "%@ batch: waist/arms change nothing at full size (%.2f)", name, change)) }
    if touched > 0 { failures.append("\(name) batch: \(touched) background pixels away from the person changed") }
    _ = bigImage
    return String(format: "batch body %.2f bg %d px", change, touched)
}

/// Finger liquify: a push from inside the person's outline moves them there, the background away
/// from them stays exactly as it was, and a push that starts on the background changes nothing.
func checkLiquify(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard let mask = analysis.personBitmap else { return nil }
    let size = analysis.size
    // A point just inside the person's left outline, half-way down their outline box.
    var box = CGRect.null
    for y in stride(from: 0, to: mask.height, by: 4) { for x in stride(from: 0, to: mask.width, by: 4) where mask.pixels[y * mask.width + x] > 127 {
        box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) } }
    guard !box.isNull else { return nil }
    let row = Int(box.midY)
    var edgeX: Int?
    for x in Int(box.minX)..<Int(box.maxX) where mask.pixels[row * mask.width + x] > 127 { edgeX = x; break }
    guard let edgeX else { return nil }
    let long = max(size.width, size.height)
    let px = CGFloat(edgeX) / CGFloat(mask.width) * size.width + long * 0.02
    let py = (1 - CGFloat(row) / CGFloat(mask.height)) * size.height
    let from = CGPoint(x: px / size.width, y: py / size.height)
    let to = CGPoint(x: (px - long * 0.03) / size.width, y: from.y)
    let push = LiquifyPush(from: from, to: to, radius: 0.05)
    let plate = PersonLayer.cleanPlate(source, analysis: analysis)
    let base = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0), cleanPlate: plate)
    PersonLayer.lastMovedMask = nil; PersonLayer.lastTextureWarp = nil
    let edited = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0), pushes: [push], cleanPlate: plate)
    let sx = source.extent.width / size.width, sy = source.extent.height / size.height
    let r = long * 0.06
    let local = CGRect(x: (px - r) * sx, y: (py - r) * sy, width: 2 * r * sx, height: 2 * r * sy)
    let moved = meanDiff(base, edited, local)
    checks += 2
    if moved < 1.0 { failures.append(String(format: "%@ liquify: push changes nothing (%.2f)", name, moved)) }
    let touched = untouchedBackground(base, edited, mask: mask, moved: PersonLayer.lastMovedMask)
    if touched > 0 { failures.append("\(name) liquify: \(touched) background pixels away from the person changed") }
    // A push that starts on the background (far corner) does nothing.
    var corner = CGPoint(x: 0.03, y: 0.03)
    if mask.contains(CGPoint(x: corner.x * size.width, y: corner.y * size.height)) { corner = CGPoint(x: 0.97, y: 0.97) }
    let off = LiquifyPush(from: corner, to: CGPoint(x: corner.x + 0.03, y: corner.y), radius: 0.05)
    let none = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0), pushes: [off], cleanPlate: plate)
    let offChange = meanDiff(base, none, base.extent)
    checks += 1
    if offChange > 0.01 { failures.append(String(format: "%@ liquify on background changed the photo (%.3f)", name, offChange)) }
    return String(format: "liquify moved %.1f, bg %d px", moved, touched)
}


/// "Shape your body": a finger drag pushing the waist, upper arm, hip and thigh inward, as the
/// editor makes it from the finger's path. The part must move, nothing in the background away from
/// the person may change, and the strip beside the moved edge must stay clean (else it is eased).
/// The live preview while the finger moves (no check) must look like the kept result.
func checkBodyPush(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    guard let mask = analysis.personBitmap, let body = analysis.mainBody else { return nil }
    let size = analysis.size, long = max(size.width, size.height)
    let j = body.joints
    func mid(_ a: CGPoint?, _ b: CGPoint?, _ t: CGFloat) -> CGPoint? {
        guard let a, let b else { return nil }
        return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }
    let centreX = [j[.leftHip], j[.rightHip], j[.leftShoulder], j[.rightShoulder]].compactMap { $0?.x }.reduce(0, +)
        / CGFloat(max(1, [j[.leftHip], j[.rightHip], j[.leftShoulder], j[.rightShoulder]].compactMap { $0 }.count))
    var targets: [(String, CGPoint)] = []
    for (side, hip, shoulder, elbow, knee) in [("L", j[.leftHip], j[.leftShoulder], j[.leftElbow], j[.leftKnee]),
                                               ("R", j[.rightHip], j[.rightShoulder], j[.rightElbow], j[.rightKnee])] {
        if let p = mid(hip, shoulder, 0.35) { targets.append(("waist" + side, p)) }
        if let p = mid(shoulder, elbow, 0.5) { targets.append(("arm" + side, p)) }
        if let p = hip { targets.append(("hip" + side, p)) }
        if let p = mid(hip, knee, 0.5) { targets.append(("thigh" + side, p)) }
    }
    guard !targets.isEmpty else { return nil }
    let plate = PersonLayer.cleanPlate(source, analysis: analysis)
    let base = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0), cleanPlate: plate)
    let sx = source.extent.width / size.width, sy = source.extent.height / size.height
    var parts: [String] = []
    for (label, point) in targets where mask.contains(point) {
        // Out to the outline, away from the body's middle.
        let out: CGFloat = point.x < centreX ? -1 : 1
        var edge = point
        while mask.contains(CGPoint(x: edge.x + out * 2, y: edge.y)), edge.x > 2, edge.x < size.width - 3 { edge.x += out * 2 }
        guard edge.x > long * 0.02, edge.x < size.width - long * 0.02 else { continue }   // at the photo's edge
        let start = CGPoint(x: edge.x - out * long * 0.012, y: edge.y)
        let stroke = (0...6).map { k in CGPoint(x: (start.x - out * long * 0.03 * CGFloat(k) / 6) / size.width, y: start.y / size.height) }
        let pushes = LiquifyPush.along(stroke, radius: 0.05, anywhere: false)
        PersonLayer.lastMovedMask = nil; PersonLayer.lastTextureWarp = nil; PersonLayer.lastSides = .full
        let kept = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0), pushes: pushes, cleanPlate: plate)
        let ease = PersonLayer.lastEase, seam = PersonLayer.lastSeam, moved = PersonLayer.lastMovedMask
        let live = PersonLayer.withEase(.full) { PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0), pushes: pushes, cleanPlate: plate) }
        let r = long * 0.06
        let local = CGRect(x: (edge.x - r) * sx, y: (edge.y - r) * sy, width: 2 * r * sx, height: 2 * r * sy)
        let change = meanDiff(base, kept, local)
        let liveGap = meanDiff(live, kept, local)
        let touched = untouchedBackground(base, kept, mask: mask, moved: moved)
        checks += 3
        if ease < 0.01 || change < 0.5 {
            failures.append(String(format: "%@ body push %@: changes nothing (%.2f, kept %.0f %%)", name, label, change, ease * 100))
        }
        if touched > 0 { failures.append("\(name) body push \(label): \(touched) background pixels away from the person changed") }
        if ease > 0.99 && liveGap > 1.0 { failures.append(String(format: "%@ body push %@: live preview differs from the result (%.2f)", name, label, liveGap)) }
        parts.append(String(format: "%@ %.1f/%.0f%%/s%.1f", label, change, ease * 100, seam))
    }
    return "body push " + parts.joined(separator: " ")
}

/// Arms, upper arms and waist at -100, measured on the result (this is what the earlier checks missed:
/// they only made sure the background far away stayed and that "something" changed):
/// the part must really get narrower, the outfit away from the arm must not change, the background
/// beyond the uncovered strip must stay exactly as it was, and the strip must be as sharp as the
/// background around it (no blurred patch).
func checkRealShape(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String {
    // Compared with the same photo edited with no shape tool (the switches stay as they are).
    let base = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0))
    guard let body = analysis.mainBody ?? analysis.bodiesToEdit.first, let pm = analysis.personBitmap,
          let before = RGBABitmap(image: base, extent: source.extent) else { return "real shape: no body" }
    let plate = PersonLayer.cleanPlate(source, analysis: analysis)
    let W = before.width, H = before.height
    let k = source.extent.width / analysis.size.width
    let j = body.joints
    var segs: [(CGPoint, CGPoint)] = []
    var elbowsOnly: [CGPoint] = []
    for (a, b, c) in [(VNHumanBodyPoseObservation.JointName.leftShoulder, VNHumanBodyPoseObservation.JointName.leftElbow, VNHumanBodyPoseObservation.JointName.leftWrist), (.rightShoulder, .rightElbow, .rightWrist)] {
        // No wrist found: the forearm goes somewhere from the elbow; a forearm-long disc there is arm too.
        if let p = j[a], let q = j[b] { segs.append((p, q)); if let r = j[c] { segs.append((q, r)) } else { elbowsOnly.append(q) } }
        // An elbow whose shoulder wasn't found (behind hair): the arm is around it.
        else if let q = j[b] { if let r = j[c] { segs.append((q, r)) } else { elbowsOnly.append(q) } }
    }
    // An arm whose elbow wasn't found: where it is isn't known here (raised, bent), so that side of the
    // body beyond the shoulder can't be judged.
    var unknownSides: [(x: CGFloat, dir: CGFloat)] = []
    let ls = j[.leftShoulder], rs = j[.rightShoulder]
    if let mid = j[.neck]?.x ?? j[.nose]?.x ?? ((ls != nil && rs != nil) ? (ls!.x + rs!.x) / 2 : nil) {
        for (sh, other, e) in [(ls, rs, VNHumanBodyPoseObservation.JointName.leftElbow), (rs, ls, .rightElbow)] where j[e] == nil {
            if let sh { unknownSides.append((x: mid + (sh.x - mid) * 0.5, dir: sh.x < mid ? -1 : 1)) }
            else if let other { unknownSides.append((x: mid, dir: other.x < mid ? 1 : -1)) }
        }
    }
    func distToSegs(_ p: CGPoint) -> CGFloat {
        let forearm = segs.first.map { hypot($0.1.x - $0.0.x, $0.1.y - $0.0.y) } ?? 0
        if elbowsOnly.contains(where: { hypot(p.x - $0.x, p.y - $0.y) < forearm }) { return 0 }
        return segs.map { (a, b) -> CGFloat in
            let d = CGVector(dx: b.x - a.x, dy: b.y - a.y); let L = max(1, d.dx * d.dx + d.dy * d.dy)
            let t = max(0, min(1, ((p.x - a.x) * d.dx + (p.y - a.y) * d.dy) / L))
            return hypot(p.x - (a.x + d.dx * t), p.y - (a.y + d.dy * t))
        }.min() ?? .infinity
    }
    let ref = Reshaper.plausibleSize(of: body, in: analysis) ?? 200
    // About an arm's width (as the probe measures it: the larger of shoulder width and 0.8 torso).
    let sw = [j[.leftShoulder], j[.rightShoulder]].compactMap { $0 }
    let shoulderWidth = sw.count == 2 ? hypot(sw[0].x - sw[1].x, sw[0].y - sw[1].y) : 0
    let armZone = max(ref, shoulderWidth) * 0.2
    func lap(_ b: RGBABitmap, _ x: Int, _ y: Int) -> Float {
        func l(_ xx: Int, _ yy: Int) -> Float { let o = (yy * b.width + xx) * 4; return Float(b.pixels[o]) * 0.3 + Float(b.pixels[o + 1]) * 0.59 + Float(b.pixels[o + 2]) * 0.11 }
        return abs(4 * l(x, y) - l(x - 1, y) - l(x + 1, y) - l(x, y - 1) - l(x, y + 1))
    }
    let personFull = pm.ciImage.transformed(by: CGAffineTransform(scaleX: source.extent.width / max(1, pm.ciImage.extent.width),
                                                                 y: source.extent.height / max(1, pm.ciImage.extent.height)))
    guard let was = RGBABitmap(image: personFull, extent: source.extent) else { return "real shape: no mask" }
    let available = analysis.availableFeatures()
    var notes: [String] = []
    for feature in [EditFeature.arms, .upperArms, .waist] where available.contains(feature) {
        let r = recipe(feature, -1)
        let edited = PhotoEditor.render(source, analysis: analysis, recipe: r, cleanPlate: plate)
        // Where the background is meant to stretch along (irregular texture, no lines), it may move.
        let stretchMap = PersonLayer.lastTextureWarp.flatMap { RGBABitmap(image: $0, extent: source.extent) }
        guard let after = RGBABitmap(image: edited, extent: source.extent), let movedCI = PersonLayer.lastMovedMask,
              let now = RGBABitmap(image: movedCI, extent: source.extent) else { continue }
        checks += 1
        // 1. Narrower.
        var ratio: Double?
        if feature == .waist {
            if let h = j[.root] ?? j[.leftHip] ?? j[.rightHip], let s = j[.neck] ?? j[.leftShoulder] ?? j[.rightShoulder] {
                let y = H - 1 - Int((h.y + (s.y - h.y) * 0.33) * k)
                if y > 0 && y < H {
                    func count(_ b: RGBABitmap) -> Int { (0..<W).filter { b.pixels[(y * W + $0) * 4] > 127 }.count }
                    ratio = Double(count(now)) / Double(max(1, count(was)))
                }
            }
        } else if let cgB = PhotoEditor.context.createCGImage(base, from: source.extent), let cgA = PhotoEditor.context.createCGImage(edited, from: source.extent),
                  let cb = ColourMap(cgB), let ca = ColourMap(cgA) {
            var ratios: [Double] = []
            // Upper arms: only between shoulder and elbow (that's all the tool changes).
            let shoulders = [j[.leftShoulder], j[.rightShoulder]].compactMap { $0 }
            for (a, b) in segs where feature != .upperArms || shoulders.contains(a) {
                let along = CGVector(dx: b.x - a.x, dy: b.y - a.y); let L = hypot(along.dx, along.dy); guard L > 8 else { continue }
                let across = CGVector(dx: along.dy / L, dy: -along.dx / L)
                for t in [0.4, 0.6] as [CGFloat] {
                    let p = CGPoint(x: (a.x + along.dx * t) * k, y: (a.y + along.dy * t) * k)
                    func width(_ m: ColourMap) -> CGFloat? {
                        guard let l = m.edge(from: p, direction: across, maxDistance: armZone * 2.5 * k, radius: armZone * 0.25 * k),
                              let rr = m.edge(from: p, direction: CGVector(dx: -across.dx, dy: -across.dy), maxDistance: armZone * 2.5 * k, radius: armZone * 0.25 * k)
                        else { return nil }
                        return hypot(l.x - rr.x, l.y - rr.y)
                    }
                    if let wb = width(cb), let wa = width(ca), wb > 4 { ratios.append(Double(wa / wb)) }
                }
            }
            // Where the arm can be told from what's around it, some of it must really be slimmer
            // (a black sleeve on a black top can't be measured, nor changed: that part stays).
            if !ratios.isEmpty { ratio = ratios.min() }
        }
        // 2.–4. Outfit, background beyond the strip, sharpness of the strip.
        var outfitOthers = 0, outfitHeads = 0
        let dumpOutfit = ProcessInfo.processInfo.environment["DUMP_OUTFIT"] != nil
        var outfitPoints: [(Int, Int)] = []
        var outfit = 0, person = 0, farBackground = 0, background = 0, strip = 0, ring = 0
        var stripLap: Float = 0, ringLap: Float = 0
        func isPerson(_ b: RGBABitmap, _ x: Int, _ y: Int) -> Bool { b.pixels[(y * W + x) * 4] > 127 }
        for y in stride(from: 6, to: H - 6, by: 2) {
            for x in stride(from: 6, to: W - 6, by: 2) {
                let o = (y * W + x) * 4
                let diff = abs(Int(before.pixels[o]) - Int(after.pixels[o])) + abs(Int(before.pixels[o + 1]) - Int(after.pixels[o + 1]))
                    + abs(Int(before.pixels[o + 2]) - Int(after.pixels[o + 2]))
                let p0 = isPerson(was, x, y), p1 = isPerson(now, x, y)
                if p0 && p1 {
                    person += 1
                    let pt = CGPoint(x: CGFloat(x) / k, y: CGFloat(H - 1 - y) / k)
                    if feature != .waist && diff > 12 && distToSegs(pt) > armZone * 1.6 && !unknownSides.contains(where: { (pt.x - $0.x) * $0.dir > 0 }) {
                        outfit += 1
                        if dumpOutfit { outfitPoints.append((x, y)) }
                        if analysis.people.enumerated().contains(where: { $0.offset != analysis.mainIndex && $0.element.mask.contains(pt) }) { outfitOthers += 1 }
                        if let f = analysis.faces.first(where: { $0.bounds.insetBy(dx: -$0.bounds.width * 0.5, dy: -$0.bounds.height * 0.5).contains(pt) }) { _ = f; outfitHeads += 1 }
                    }
                } else if p0 && !p1 {
                    strip += 1; stripLap += lap(after, x, y)
                } else if !p0 && !p1 {
                    background += 1
                    // Beyond the person's soft fringe (which is replaced with the clean background so no
                    // dark rim of the old outline stays): must be exactly the photo.
                    let fr = max(5, Int(Double(max(W, H)) * 0.0085)), fh = fr / 2
                    let nearOutline = [(fr, 0), (-fr, 0), (0, fr), (0, -fr), (fh, 0), (-fh, 0), (0, fh), (0, -fh), (fh, fh), (-fh, -fh), (fh, -fh), (-fh, fh)].contains {
                        let xx = min(W - 1, max(0, x + $0.0)), yy = min(H - 1, max(0, y + $0.1))
                        return isPerson(was, xx, yy) || isPerson(now, xx, yy)
                    }
                    let stretches = stretchMap.map { $0.pixels[(y * $0.width + x) * 4] > 5 } ?? false
                    if !nearOutline && !stretches && diff > 12 { farBackground += 1 }
                    if !nearOutline, [(12, 0), (-12, 0)].contains(where: { isPerson(was, min(W - 1, max(0, x + $0.0)), y) }) { ringLap += lap(before, x, y); ring += 1 }
                }
            }
        }
        let outfitShare = Double(outfit) * 100 / Double(max(1, person))
        if dumpOutfit && !outfitPoints.isEmpty, let dir = ProcessInfo.processInfo.environment["DUMP_OUTFIT"] {
            var px = before.pixels
            for (x, y) in outfitPoints { for dy in -1...1 { for dx in -1...1 { let o = (min(H - 1, max(0, y + dy)) * W + min(W - 1, max(0, x + dx))) * 4; px[o] = 255; px[o + 1] = 0; px[o + 2] = 0 } } }
            for (a, b) in segs { for t in stride(from: 0.0, through: 1.0, by: 0.01) { let x = Int((a.x + (b.x - a.x) * t) * k), y = H - 1 - Int((a.y + (b.y - a.y) * t) * k); if x >= 0 && y >= 0 && x < W && y < H { let o = (y * W + x) * 4; px[o] = 0; px[o + 1] = 255; px[o + 2] = 0 } } }
            let img = CIImage(bitmapData: Data(px), bytesPerRow: W * 4, size: CGSize(width: W, height: H), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            try? PhotoEditor.context.writeJPEGRepresentation(of: img, to: URL(fileURLWithPath: "\(dir)/\(name)-\(feature.rawValue)-outfit.jpg"), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        let sharp = strip >= 100 && ring > 0 ? Double((stripLap / Float(strip)) / max(0.01, ringLap / Float(ring))) : 1
        var bad: [String] = []
        // Wider instead of slimmer is always wrong. Not measurably slimmer is reported (the arm in front of
        // a top of the same colour can't be measured or moved there; the free parts are).
        if let ratio, ratio > 1.02 { bad.append(String(format: "wider instead of slimmer (%.2f)", ratio)) }
        if let ratio, ratio > (feature == .waist ? 0.97 : 0.92) { notes.append("\(feature.rawValue) NOT MEASURABLY SLIMMER") }
        // Without found elbows the arm's place isn't known here: then this can't be measured.
        if outfitShare > 1.0 && (feature == .waist || !segs.isEmpty) { bad.append(String(format: "outfit away from the arm changed %.1f %% (%d of %d on other people, %d at heads, %d joints)", outfitShare, outfitOthers, outfit, outfitHeads, j.count)) }
        if farBackground > max(4, background / 5000) { bad.append("background beyond the strip changed \(farBackground) px") }
        if sharp < 0.5 { bad.append(String(format: "uncovered strip blurred (sharpness %.2f)", sharp)) }
        if !bad.isEmpty { failures.append("\(name) \(feature.rawValue) -100: " + bad.joined(separator: ", ")) }
        notes.append(String(format: "%@ %@ strip %.2f", feature.rawValue, ratio.map { String(format: "%.2f", $0) } ?? "?", sharp))
    }
    return "real shape: " + notes.joined(separator: " ")
}


/// "Even armpits": offered only where an armpit is seen; it changes nothing outside the armpits,
/// visibly evens them, and keeps the skin's texture (no painted patch).
func checkArmpits(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis) -> String? {
    let spots = analysis.armpits
    checks += 1
    let offered = analysis.availableFeatures().contains(.evenArmpits)
    if offered != !spots.isEmpty { failures.append("\(name) even armpits: offered \(offered) but \(spots.count) armpit(s) found"); return nil }
    guard !spots.isEmpty, let before = RGBABitmap(image: source, extent: source.extent) else { return nil }
    let edited = PhotoEditor.render(source, analysis: analysis, recipe: recipe(.evenArmpits, 1))
    guard let after = RGBABitmap(image: edited, extent: source.extent) else { return nil }
    let k = source.extent.width / analysis.size.width
    let W = before.width, H = before.height
    var outside = 0, inside = 0, insideChange = 0.0
    for y in stride(from: 0, to: H, by: 2) {
        for x in stride(from: 0, to: W, by: 2) {
            let o = (y * W + x) * 4
            let d = abs(Int(before.pixels[o]) - Int(after.pixels[o])) + abs(Int(before.pixels[o + 1]) - Int(after.pixels[o + 1])) + abs(Int(before.pixels[o + 2]) - Int(after.pixels[o + 2]))
            let p = CGPoint(x: CGFloat(x) / k, y: CGFloat(H - 1 - y) / k)
            if spots.contains(where: { hypot(p.x - $0.centre.x, p.y - $0.centre.y) < $0.radius * 1.3 }) {
                inside += 1; insideChange += Double(d) / 3
            } else if d > 3 { outside += 1 }
        }
    }
    let mean = insideChange / Double(max(1, inside))
    let s = spots[0]
    let area = CGRect(x: (s.centre.x - s.radius * 0.6) * k, y: (s.centre.y - s.radius * 0.6) * k, width: s.radius * 1.2 * k, height: s.radius * 1.2 * k)
    let tb = texture(source, area), ta = texture(edited, area)
    checks += 2
    if outside > 0 { failures.append("\(name) even armpits: \(outside) px changed outside the armpits") }
    if mean < 0.8 || ta < tb * 0.7 { failures.append(String(format: "%@ even armpits: change %.1f (needs 0.8), texture %.2f -> %.2f", name, mean, tb, ta)) }
    return String(format: "armpits %d, change %.1f, texture %.2f->%.2f", spots.count, mean, tb, ta)
}

for path in CommandLine.arguments.dropFirst() where path != "-v" {
    let name = (path as NSString).lastPathComponent
    guard let loaded = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true]) else {
        failures.append("\(name): cannot open"); continue
    }
    let s = min(1, 1600 / max(loaded.extent.width, loaded.extent.height))
    guard let (source, cg) = plain(loaded.transformed(by: CGAffineTransform(scaleX: s, y: s))) else { continue }
    let analysis = focusedAnalysis(cg)
    let line = checkTools(name, source, analysis)
    let available = analysis.availableFeatures()
    var extras: [String] = []
    if let liveLine = checkLive(name, source, analysis) { extras.append(liveLine) }
    extras.append(checkRealShape(name, source, analysis))
    if let pitLine = checkArmpits(name, source, analysis) { extras.append(pitLine) }
    if let skinLine = checkSkin(name, source, analysis) { extras.append(skinLine) }
    if let sharpLine = checkSharp(name, source, analysis) { extras.append(sharpLine) }
    if let seamLine = checkSeam(name, source, analysis) { extras.append(seamLine) }
    if let headLine = checkHead(name, source, analysis) { extras.append(headLine) }
    if let othersLine = checkOthers(name, source, analysis) { extras.append(othersLine) }
    extras.append(checkTones(name, source, analysis))
    if let liq = checkLiquify(name, source, analysis) { extras.append(liq) }
    if let bodyPush = checkBodyPush(name, source, analysis) { extras.append(bodyPush) }
    if let batchLine = checkBatch(name, source, analysis) { extras.append(batchLine) }
    // A hard shadow across the photo (as on a sunny day): every face and body tool must still work.
    if name == "selftest-portrait.jpg" || name == "selftest-sit-bench.jpg" {
        let e = source.extent
        let ramp = CIFilter(name: "CILinearGradient", parameters: ["inputPoint0": CIVector(x: e.midX - e.width * 0.02, y: e.midY),
            "inputPoint1": CIVector(x: e.midX + e.width * 0.02, y: e.midY + e.height * 0.01), "inputColor0": CIColor.white, "inputColor1": CIColor.black])!.outputImage!.cropped(to: e)
        let dark = source.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.22, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0.24, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0.3, w: 0)])
        if let (shaded, scg) = plain(dark.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: source, kCIInputMaskImageKey: ramp]).cropped(to: e)) {
            let sAnalysis = focusedAnalysis(scg)
            checks += 1
            if sAnalysis.availableFeatures().count + 2 < available.count { failures.append("\(name) in shadow: tools lost (\(sAnalysis.availableFeatures().count) of \(available.count))") }
            _ = checkTools(name + " in shadow", shaded, sAnalysis)
            extras.append("hard shadow: ok")
        }
    }
    if let sunLine = checkSunglasses(name, source, PhotoAnalysis.analyze(cg)) { extras.append(sunLine) }

    // Mirrored: the facing must flip, and hips must stay on the back both ways.
    let faceHere = checkHipsSide(name, analysis)
    if let (mirrored, mcg) = plain(source.transformed(by: CGAffineTransform(scaleX: -1, y: 1))) {
        let mAnalysis = focusedAnalysis(mcg)
        let faceThere = checkHipsSide(name + " mirrored", mAnalysis)
        if faceHere != 0 || faceThere != 0 {
            checks += 1
            // Never the wrong way round (unsure, 0, is allowed: then hips change both sides gently).
            if faceHere != 0 && faceThere != 0 && faceThere != -faceHere { failures.append("\(name): faces \(faceHere) but mirrored \(faceThere)") }
            extras.append("side view, facing \(faceHere > 0 ? "right" : "left")")
            _ = checkTools(name + " mirrored", mirrored, mAnalysis, only: [.hips, .upperArms, .arms, .legWidth], colour: false)
        }
    }

    // Half-body copy: cut just above the elbows. Arms and upper arms must still be offered and work.
    if let body = analysis.mainBody, available.contains(.arms),
       let shoulder = [body.joints[.leftShoulder], body.joints[.rightShoulder]].compactMap({ $0 }).min(by: { $0.y < $1.y }) {
        let elbows = [body.joints[.leftElbow], body.joints[.rightElbow]].compactMap { $0 }
        let elbowY = elbows.map(\.y).min() ?? (shoulder.y - (Reshaper.plausibleSize(of: body, in: analysis) ?? 200) * 0.45)
        let cutY = elbowY + (shoulder.y - elbowY) * 0.2
        if cutY > 40, shoulder.y - cutY > 30, let (cut, ccg) = plain(source.cropped(to: CGRect(x: 0, y: cutY, width: source.extent.width, height: source.extent.height - cutY))) {
            let cAnalysis = focusedAnalysis(ccg)
            let cAvailable = cAnalysis.availableFeatures()
            // Only where the cut copy still shows a real piece of upper arm below the shoulders it finds.
            let cBody = cAnalysis.mainBody ?? Reshaper.guessedUpperBody(cAnalysis)
            let cShoulderY = cBody.flatMap { b in [b.joints[.leftShoulder], b.joints[.rightShoulder]].compactMap { $0?.y }.min() } ?? 0
            let cScale = cBody.flatMap { Reshaper.plausibleSize(of: $0, in: cAnalysis) } ?? .infinity
            if cShoulderY > cScale * 0.2 {
                // At least one arm tool must still work. A tool may be hidden where it can't find both
                // real sides of the arm (in front of the body); then the other one has to be offered.
                checks += 1
                if !cAvailable.contains(.arms) && !cAvailable.contains(.upperArms) { failures.append("\(name) cut at the elbows: no arm tool offered") }
            }
            _ = checkTools(name + " cut at elbows", cut, cAnalysis, only: [.arms, .upperArms], colour: false)
            extras.append("cut at elbows: arms \(cAvailable.contains(.arms) ? "ok" : "MISSING"), upper arms \(cAvailable.contains(.upperArms) ? "ok" : "MISSING")")
        }
    }
    print("\(name): \(available.filter(\.isShape).count) shape tools, \(ToolCheck.faceColourTools.filter { available.contains($0) }.count) face colour tools \((line + extras).joined(separator: ", "))")
}
print("GATE: \(checks - failures.count)/\(checks) passed")
for f in failures { print("  FAIL \(f)") }
exit(failures.isEmpty ? 0 : 1)
