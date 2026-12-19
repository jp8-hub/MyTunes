import CoreImage
import Foundation

// Regression gate: every shape tool at -100, -50, +50 and +100 on every test photo, and every face
// colour / make-up tool at 50 and 100 (visible on the face, nothing changed outside it).
// Fails when a tool changes more than 1 % of the background (everything well away from the
// people) or when a tool the photo offers changes nothing. Usage: gate <photo>...
Diag.echo = CommandLine.arguments.contains("-v")
var failures: [String] = []
var checks = 0
for path in CommandLine.arguments.dropFirst() where path != "-v" {
    let name = (path as NSString).lastPathComponent
    guard let loaded = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true]) else {
        failures.append("\(name): cannot open"); continue
    }
    let s = min(1, 1600 / max(loaded.extent.width, loaded.extent.height))
    var scaled = loaded.transformed(by: CGAffineTransform(scaleX: s, y: s))
    scaled = scaled.transformed(by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY))
    guard let cg = PhotoEditor.context.createCGImage(scaled, from: CGRect(origin: .zero, size: scaled.extent.size).integral) else { continue }
    let source = CIImage(cgImage: cg)
    var analysis = PhotoAnalysis.analyze(cg)
    if analysis.people.count > 1, let main = analysis.mainIndex { analysis = analysis.focused(on: main) }
    let available = analysis.availableFeatures()
    func recipe(_ feature: EditFeature?, _ amount: Double) -> EditRecipe {
        var r = EditRecipe.starter
        for f in EditFeature.allCases { r[f] = FeatureSetting(enabled: !f.isSwitchOnly, amount: f.isSwitchOnly ? 1 : 0, option: f.defaultSetting.option) }
        r[.removePeople] = FeatureSetting(enabled: false, amount: 1)
        r[.straighten] = FeatureSetting(enabled: false, amount: 1)
        if let feature { r[feature] = FeatureSetting(enabled: true, amount: amount, option: feature.defaultSetting.option) }
        return r
    }
    let base = PhotoEditor.render(source, analysis: analysis, recipe: recipe(nil, 0))
    var line: [String] = []
    for feature in EditFeature.allCases where feature.isShape && available.contains(feature) {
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
    // Face colour and make-up tools: a visible change on the face at 50 and 100, nothing outside it.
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
    print("\(name): \(available.filter(\.isShape).count) shape tools, \(ToolCheck.faceColourTools.filter { available.contains($0) }.count) face colour tools checked \(line.isEmpty ? "" : line.joined(separator: ", "))")
}
print("GATE: \(checks - failures.count)/\(checks) passed")
for f in failures { print("  FAIL \(f)") }
exit(failures.isEmpty ? 0 : 1)
