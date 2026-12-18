// Test harness: runs the app's photo processing on a Mac and writes before/after
// images, one feature at a time. Build and run with Tools/run-harness.sh.
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 3 else {
    print("usage: harness <photo> <output folder> [feature,feature,...] [brush x,y;x,y;...@width]")
    exit(1)
}
let photoURL = URL(fileURLWithPath: args[1])
let outDir = URL(fileURLWithPath: args[2])
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let name = photoURL.deletingPathExtension().lastPathComponent

guard let loaded = CIImage(contentsOf: photoURL, options: [.applyOrientationProperty: true]) else {
    print("cannot read \(photoURL.path)"); exit(1)
}
// Same size as the app's preview.
let longSide = max(loaded.extent.width, loaded.extent.height)
let factor = min(1, 1600 / longSide)
var source = loaded.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
source = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
let extent = source.extent.integral
source = source.cropped(to: extent)
guard let cg = PhotoEditor.context.createCGImage(source, from: extent, format: .RGBA8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { exit(1) }
source = CIImage(cgImage: cg)

var clock = Date()
var analysis = PhotoAnalysis.analyze(cg)
print("  people found: \(analysis.people.count), main: \(analysis.mainIndex.map(String.init) ?? "-")")
if let p = ProcessInfo.processInfo.environment["PERSON"], let i = Int(p) {
    analysis = analysis.focused(on: i)
    print("  editing person \(i): \(analysis.faces.count) face(s), body: \(analysis.mainBody != nil)")
}
print("\(name): \(Int(extent.width))x\(Int(extent.height)) analyzed in \(Int(-clock.timeIntervalSinceNow * 1000)) ms;",
      "faces \(analysis.faces.count), bodies \(analysis.bodies.count) (joints \(analysis.mainBody?.joints.count ?? 0)),",
      "mask \(analysis.personBitmap != nil), others \(analysis.otherPeopleMask != nil), horizon \(analysis.horizonAngle.map { String(format: "%.3f", $0) } ?? "-")")

func write(_ images: [CIImage], to file: String) {
    // Side by side, each scaled to 700 px tall.
    let height: CGFloat = 700
    var x: CGFloat = 0
    var canvas = CIImage.empty()
    for image in images {
        let s = height / image.extent.height
        let placed = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let moved = placed.transformed(by: CGAffineTransform(translationX: x - placed.extent.minX, y: -placed.extent.minY))
        canvas = moved.composited(over: canvas)
        x += placed.extent.width + 8
    }
    let rect = CGRect(x: 0, y: 0, width: x - 8, height: height)
    let background = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: rect)
    guard let out = PhotoEditor.context.createCGImage(canvas.composited(over: background), from: rect) else { return }
    let url = outDir.appendingPathComponent(file)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    CGImageDestinationFinalize(dest)
}

func recipe(_ feature: EditFeature, _ amount: Double) -> EditRecipe {
    var r = EditRecipe.starter
    for f in EditFeature.allCases { r[f] = FeatureSetting(enabled: false, amount: 0, option: f.defaultSetting.option) }
    if feature.isSwitchOnly { r[feature] = FeatureSetting(enabled: true, amount: 1); return r }
    r[feature] = FeatureSetting(enabled: true, amount: amount, option: feature.defaultSetting.option)
    return r
}

/// Strength of change between two images (mean absolute difference, 0...255).
func difference(_ a: CIImage, _ b: CIImage) -> Double {
    let diff = a.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: b])
        .applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: a.extent)])
    var px = [UInt8](repeating: 0, count: 4)
    PhotoEditor.context.render(diff, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                               format: .RGBA8, colorSpace: nil)
    return Double(Int(px[0]) + Int(px[1]) + Int(px[2])) / 3
}

let requested: [EditFeature] = args.count > 3 && args[3] != "all"
    ? args[3].split(separator: ",").compactMap { EditFeature(rawValue: String($0)) }
    : EditFeature.allCases.filter { !$0.isSwitchOnly }

for feature in requested {
    clock = Date()
    let twoWay = feature.range.lowerBound < 0
    let half = PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, 0.5))
    let full = PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, 1))
    let minusHalf = twoWay ? PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, -0.5)) : nil
    let minusFull = twoWay ? PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, -1)) : nil
    let ms = Int(-clock.timeIntervalSinceNow * 500)
    let d = difference(source, full)
    print(String(format: "  %-15@ change %.2f, extent same: %@, %d ms/render", feature.rawValue, d,
                 full.extent == source.extent ? "yes" : "NO", ms))
    if let people = analysis.personMask, ProcessInfo.processInfo.environment["BGCHECK"] != nil {
        // How much the background (away from people) changed, with and without protection.
        let away = people.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 3])
            .applyingFilter("CIColorInvert").cropped(to: extent)
        func bgChange(_ image: CIImage) -> Double {
            let diff = image.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: source])
                .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: away])
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 20, y: 0, z: 0, w: 0),
                                                              "inputGVector": CIVector(x: 0, y: 20, z: 0, w: 0),
                                                              "inputBVector": CIVector(x: 0, y: 0, z: 20, w: 0)])
            return difference(diff, CIImage(color: .black).cropped(to: extent)) / 20
        }
        let withProtection = bgChange(full)
        Warper.keepsBackground = false
        let old = PhotoEditor.render(source, analysis: analysis, recipe: recipe(feature, 1))
        Warper.keepsBackground = true
        print(String(format: "  %-15@ background change: before %.3f, now %.3f", feature.rawValue, bgChange(old), withProtection))
        write([old, full], to: "\(name)-\(feature.rawValue)-bg-before-now.jpg")
    }
    write([minusFull, minusHalf, source, half, full].compactMap { $0 }, to: "\(name)-\(feature.rawValue).jpg")
    // Close-up of the reshaped area, with the grabbed outline points marked.
    let plan = Reshaper.plan(for: analysis, recipe: recipe(feature, 1))
    if !plan.ops.isEmpty {
        var box = CGRect.null
        for op in plan.ops { box = box.union(CGRect(origin: op.center, size: .zero)) }
        let pad = max(box.width, box.height) * 0.35 + max(extent.width, extent.height) * 0.1
        box = box.insetBy(dx: -pad, dy: -pad).intersection(extent)
        var marked = source
        for op in plan.ops {
            let dot = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: op.center.x - 3, y: op.center.y - 3, width: 6, height: 6))
            marked = dot.composited(over: marked)
        }
        write(([minusFull?.cropped(to: box), marked.cropped(to: box), full.cropped(to: box)] as [CIImage?]).compactMap { $0 },
              to: "\(name)-\(feature.rawValue)-zoom.jpg")
    }
}

if args.count > 3, args[3].contains("removePeople") || args[3] == "all" {
    clock = Date()
    _ = NeuralInpainter.model   // load once, not counted
    clock = Date()
    let erased = PhotoEditor.erase(source, analysis: analysis, removePeople: true, strokes: [])
    print("  removePeople   change \(String(format: "%.2f", difference(source, erased))), \(Int(-clock.timeIntervalSinceNow * 1000)) ms, AI model: \(NeuralInpainter.model != nil)")
    PhotoEditor.useNeuralFill = false
    let oldFill = PhotoEditor.erase(source, analysis: analysis, removePeople: true, strokes: [])
    PhotoEditor.useNeuralFill = true
    write([source, oldFill, erased], to: "\(name)-removePeople.jpg")
}

if args.count > 4 {
    // Brush: "x,y;x,y;...@width" normalized, bottom-left origin.
    let parts = args[4].split(separator: "@")
    let points = parts[0].split(separator: ";").map { pair -> CGPoint in
        let v = pair.split(separator: ",").map { Double($0)! }
        return CGPoint(x: v[0], y: v[1])
    }
    let width = parts.count > 1 ? Double(parts[1])! : 0.05
    let stroke = BrushStroke(points: points, width: width)
    clock = Date()
    _ = NeuralInpainter.model
    clock = Date()
    let erased = PhotoEditor.erase(source, analysis: analysis, removePeople: false, strokes: [stroke])
    print("  brush erase    \(Int(-clock.timeIntervalSinceNow * 1000)) ms")
    PhotoEditor.useNeuralFill = false
    let oldBrush = PhotoEditor.erase(source, analysis: analysis, removePeople: false, strokes: [stroke])
    PhotoEditor.useNeuralFill = true
    let mask = MaskPainter(size: analysis.size).strokes([stroke])
    let shown = CIImage(color: CIColor(red: 0.72, green: 0.33, blue: 0.42, alpha: 0.55)).cropped(to: extent)
        .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: source, kCIInputMaskImageKey: mask])
    write([shown, oldBrush, erased], to: "\(name)-brush.jpg")
}
