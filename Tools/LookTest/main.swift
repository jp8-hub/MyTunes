// Checks the learned target look: "edits" 3 training photos, learns the look, then
// brings a dark and a bright photo to it. Writes a sheet per photo:
// original | same fixed numbers as the test photos | matched to the learned look.
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: looktest <out folder> <train1,train2,train3> <new photos...>"); exit(1) }
let outDir = URL(fileURLWithPath: args[1])
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func load(_ path: String) -> CIImage {
    let image = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true])!
    let s = min(1, 1200 / max(image.extent.width, image.extent.height))
    let scaled = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
    return scaled.transformed(by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY))
}
func describe(_ s: BackgroundAdvisor.Stats) -> String {
    String(format: "bright %.3f contrast %.3f warm %.3f colour %.3f", s.brightness, s.contrast, s.warmth, s.colourfulness)
}
func sliders(_ r: EditRecipe) -> String {
    LookTarget.features.map { "\($0.rawValue) \(Int((r[$0].amount * 100).rounded()))" }.joined(separator: ", ")
}
func write(_ images: [CIImage], _ file: String) {
    let height: CGFloat = 500
    var x: CGFloat = 0
    var canvas = CIImage.empty()
    for image in images {
        let s = height / image.extent.height
        let placed = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        canvas = placed.transformed(by: CGAffineTransform(translationX: x - placed.extent.minX, y: -placed.extent.minY)).composited(over: canvas)
        x += placed.extent.width + 8
    }
    let rect = CGRect(x: 0, y: 0, width: x - 8, height: height)
    let out = PhotoEditor.context.createCGImage(canvas.composited(over: CIImage(color: .white).cropped(to: rect)), from: rect)!
    let dest = CGImageDestinationCreateWithURL(outDir.appendingPathComponent(file) as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    CGImageDestinationFinalize(dest)
}

// The "user's" edits on the 3 test photos: a bit brighter, warmer, punchier.
var edits = EditRecipe.starter
edits[.exposure] = FeatureSetting(enabled: true, amount: 0.35)
edits[.warmth] = FeatureSetting(enabled: true, amount: 0.4)
edits[.contrast] = FeatureSetting(enabled: true, amount: 0.25)
edits[.saturation] = FeatureSetting(enabled: true, amount: 0.2)

var examples: [(recipe: EditRecipe, look: BackgroundAdvisor.Stats)] = []
for path in args[2].split(separator: ",").map(String.init) {
    let image = load(path)
    let look = LookMatcher.look(of: image, recipe: edits)
    print("train \(URL(fileURLWithPath: path).lastPathComponent): before \(describe(BackgroundAdvisor.measure(image))) -> after \(describe(look))")
    examples.append((edits, look))
}
var profile = EditRecipe.learned(from: examples.map(\.recipe))
profile.lookTarget = LookMatcher.target(from: examples)
let t = profile.lookTarget!
print(String(format: "target: bright %.3f contrast %.3f warm %.3f colour %.3f", t.brightness ?? -1, t.contrast ?? -1, t.warmth ?? -1, t.colourfulness ?? -1))

for spec in args.dropFirst(3) {
    // "photo.jpg@-1.2" darkens or brightens the photo first by that many stops.
    let parts = spec.split(separator: "@").map(String.init)
    var image = load(parts[0])
    if parts.count > 1, let ev = Double(parts[1]) {
        image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
        let cg = PhotoEditor.context.createCGImage(image, from: image.extent)!
        image = CIImage(cgImage: cg)
    }
    let clock = Date()
    let matched = LookMatcher.match(image, recipe: profile, target: t)
    let ms = Int(-clock.timeIntervalSinceNow * 1000)
    let fixed = PhotoEditor.applyLighting(to: image, recipe: profile)
    let result = PhotoEditor.applyLighting(to: image, recipe: matched)
    let name = URL(fileURLWithPath: parts[0]).deletingPathExtension().lastPathComponent + (parts.count > 1 ? "_ev\(parts[1])" : "")
    print("\(name) (\(ms) ms)\n  original: \(describe(BackgroundAdvisor.measure(image)))\n  fixed [\(sliders(profile))]: \(describe(BackgroundAdvisor.measure(fixed)))\n  matched [\(sliders(matched))]: \(describe(BackgroundAdvisor.measure(result)))")
    write([image, fixed, result], "look-\(name).jpg")
}
