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
    let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    guard let cg = PhotoEditor.context.createCGImage(moved, from: CGRect(origin: .zero, size: moved.extent.size).integral) else { return nil }
    return (CIImage(cgImage: cg), cg)
}

func focusedAnalysis(_ cg: CGImage) -> PhotoAnalysis {
    var analysis = PhotoAnalysis.analyze(cg)
    if analysis.people.count > 1, let main = analysis.mainIndex { analysis = analysis.focused(on: main) }
    return analysis
}

/// All tools on one photo. `only` limits the shape tools (for the extra cut-off copies).
func checkTools(_ name: String, _ source: CIImage, _ analysis: PhotoAnalysis, only: Set<EditFeature>? = nil, colour: Bool = true) -> [String] {
    let available = analysis.availableFeatures()
    let base = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0))
    var line: [String] = []
    for feature in EditFeature.allCases where feature.isShape && available.contains(feature) && (only?.contains(feature) ?? true) {
        var moved = false
        for amount in [-1, -0.5, 0.5, 1] where feature.range.contains(amount) {
            checks += 1
            let edited = PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, amount))
            if Warper.lastLimited { line.append("\(feature.rawValue)\(Int(amount * 100)) limited") }
            var bg = 0.0
            if let mask = analysis.personBitmap { bg = Warper.backgroundChange(base, edited, mask: mask) }
            if bg > 0.01 { failures.append(String(format: "%@ %@ %+d: background changed %.1f%%", name, feature.rawValue, Int(amount * 100), bg * 100)) }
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
            _ = checkTools(name + " mirrored", mirrored, mAnalysis, only: [.hips, .upperArms, .arms], colour: false)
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
