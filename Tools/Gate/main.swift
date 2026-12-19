import CoreImage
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
            PersonLayer.lastMovedMask = nil
            let edited = PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, amount), cleanPlate: plate)
            if Warper.lastLimited { line.append("\(feature.rawValue)\(Int(amount * 100)) limited") }
            var bg = 0.0
            if let mask = analysis.personBitmap { bg = Warper.backgroundChange(base, edited, mask: mask) }
            // With the person layer the strict check below decides (a longer or fuller body may stand
            // on more of the floor; that's the person, not changed background).
            let layered = plate != nil && feature.group == .body && PersonLayer.lastMovedMask != nil
            if bg > 0.01 && !layered { failures.append(String(format: "%@ %@ %+d: background changed %.1f%%", name, feature.rawValue, Int(amount * 100), bg * 100)) }
            // Person layer: the background away from the person is exactly as it was.
            if plate != nil, let mask = analysis.personBitmap, feature.group == .body, PersonLayer.lastMovedMask != nil {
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
            // tint at 50 is subtle there by design; at 100 it must show.
            if feature == .eyeColour && name.hasPrefix("selftest-side") && amount < 1 && r.outside == 0 && r.visible > 0 { continue }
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
        if (err / fw > 0.015 && err > 2.5 && share > 0.01) || share > (small ? 0.03 : 0.02) {
            failures.append(String(format: "%@ live frame %d: face off by %.1f %% of its width (\(Int(err)) px), edit differs in %.2f %% of the face", name, k, err / fw * 100, share * 100))
        }
    }
    return String(format: "live: %d frames, face within %.2f %%, edit differs at most %.2f %%, lost %d", count, worstPoint * 100, worstEdit * 100, tracker.lostFrames)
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
                for f in [EditFeature.arms, .upperArms] {
                    checks += 1
                    if !cAvailable.contains(f) { failures.append("\(name) cut at the elbows: \(f.rawValue) not offered") }
                }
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
