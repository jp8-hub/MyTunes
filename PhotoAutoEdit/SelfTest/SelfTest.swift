import CoreImage
import UIKit

/// On-device self-test. Start the app with the launch argument `-selftest`
/// (`xcrun devicectl device process launch --console --device <id> app.photoautoedit.ios -selftest`):
/// it runs the whole pipeline on the bundled test photos, logs what it measured and quits.
/// Every tool is checked twice: straight through the processing code, and through the
/// editor's own `EditSession`, exactly as when the user moves a slider.
///
/// Test photos (Wikimedia Commons): "Portraits Libre Graphics Meeting 2016 London" (CC BY-SA 3.0),
/// "Woman in blue dress walking on Como lakefront, from side" (CC BY-SA 3.0),
/// "Girls at Columbia University" (CC BY-SA 2.0), "People at the Puri Beach in Puri, Odisha 01" (CC BY-SA 4.0).
@MainActor
enum SelfTest {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-selftest") }

    /// The `-iphone.heic` copies are stored like iPhone camera photos: big, HEIC, Display P3 and
    /// rotated with an orientation tag, so the self-test also covers that path.
    static let photos = ["selftest-portrait.jpg", "selftest-side.jpg", "selftest-group.jpg", "selftest-beach.jpg",
                         "selftest-side-iphone.heic", "selftest-group-iphone.heic"]

    struct Result { var name: String; var passed: Bool; var detail: String }
    static var results: [Result] = []

    static func run() async {
        Diag.echo = true
        log("SELFTEST start on \(UIDevice.current.model) iOS \(UIDevice.current.systemVersion)")
        let started = Date()
        let loadStart = Date()
        let model = await Task.detached { NeuralInpainter.model }.value
        record("LaMa model load", model != nil, String(format: "loaded=%@ in %.2f s, units=%@", model != nil ? "yes" : "NO",
                                                         -loadStart.timeIntervalSinceNow, NeuralInpainter.computeUnitsName))
        // The user's own MyTune, as new photos get it (numbers only).
        let store = ProfileStore()
        let mine = store.recipeForNewPhoto()
        let active = EditFeature.allCases.filter { mine.isActive($0) }.map { "\($0.rawValue) \(mine[$0].displayValueText)" }
        log("User profile: \(store.profile == nil ? "none" : "set"), groups on: \(EditGroup.allCases.map { "\($0.rawValue)=\(mine.isGroupEnabled($0))" }.joined(separator: " ")), autoApply \(store.autoApply), active: \(active.joined(separator: ", "))")
        for name in photos {
            // Loaded exactly like a photo from the picker: the file's bytes, then UIImage(data:).
            guard let url = Bundle.main.url(forResource: name, withExtension: nil),
                  let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
                record("\(name) load", false, "missing from bundle"); continue
            }
            await testPipeline(name, image: image)
            await testSession(name, image: image)
            if name.hasSuffix("heic") { await testUserFlow(name, image: image, recipe: mine) }
        }
        let failed = results.filter { !$0.passed }
        log("SELFTEST SUMMARY: \(results.count - failed.count)/\(results.count) passed in \(Int(-started.timeIntervalSinceNow)) s")
        for r in results { log("  \(r.passed ? "PASS" : "FAIL")  \(r.name): \(r.detail)") }
        log("SELFTEST end")
    }

    private static func log(_ s: String) { Diag.log(s) }

    private static func record(_ name: String, _ passed: Bool, _ detail: String) {
        results.append(Result(name: name, passed: passed, detail: detail))
        log("\(passed ? "PASS" : "FAIL") \(name): \(detail)")
    }

    // MARK: Straight through the processing code

    private static func testPipeline(_ name: String, image: UIImage) async {
        let photo = image.resized(maxSide: 4096)
        let previewImage = photo.resized(maxSide: 1600)
        let cgInfo = previewImage.cgImage.map { "\($0.width)x\($0.height) bpc=\($0.bitsPerComponent) bpp=\($0.bitsPerPixel) space=\($0.colorSpace?.name as String? ?? "-")" } ?? "no cgImage"
        log("[\(name)] original \(Int(image.size.width))x\(Int(image.size.height)) orient=\(image.imageOrientation.rawValue); preview \(cgInfo)")
        guard let source = CIImage(image: previewImage) else { record("\(name) preview", false, "no CIImage"); return }
        let report = await Task.detached { () -> [Result] in
            var out: [Result] = []
            func rec(_ n: String, _ p: Bool, _ d: String) { out.append(Result(name: "\(name) \(n)", passed: p, detail: d)) }
            guard let cg = PhotoEditor.context.createCGImage(source, from: source.extent) else {
                rec("cgimage", false, "createCGImage failed"); return out
            }
            let t0 = Date()
            let full = PhotoAnalysis.analyze(cg)
            let ms = Int(-t0.timeIntervalSinceNow * 1000)
            let analysis = full.people.count > 1 && full.mainIndex != nil ? full.focused(on: full.mainIndex!) : full
            let face = analysis.faces.first
            let joints = analysis.mainBody?.joints.count ?? 0
            let coverage = analysis.personBitmap.map { b in Double(b.pixels.filter { $0 > 127 }.count) / Double(b.pixels.count) } ?? 0
            var faceInMask = "-"
            if let face, let mask = analysis.personBitmap {
                faceInMask = "\(mask.value(at: CGPoint(x: face.bounds.midX, y: face.bounds.midY)))"
            }
            rec("analysis", !full.faces.isEmpty || full.personBitmap != nil,
                "\(ms) ms, size \(Int(full.size.width))x\(Int(full.size.height)), faces \(full.faces.count) (edited \(analysis.faces.count), landmarks nose=\(face?.nose.count ?? 0) contour=\(face?.contour.count ?? 0)), bodies \(full.bodies.count) joints \(joints), person mask \(full.personBitmap.map { "\($0.width)x\($0.height)" } ?? "NONE") cover \(String(format: "%.0f%%", coverage * 100)), mask at face centre \(faceInMask), people \(full.people.count), others \(full.otherPeopleMask != nil)")

            // Every tool at -100 and +100, sharp preview size and fast draft size.
            let base = PhotoEditor.render(source, analysis: analysis, recipe: SelfTest.recipe(nil, 0))
            let draftFactor = min(1, 720 / max(source.extent.width, source.extent.height))
            let draftSource = source.transformed(by: CGAffineTransform(scaleX: draftFactor, y: draftFactor))
            let draftAnalysis = analysis.scaled(by: draftFactor)
            let draftBase = PhotoEditor.render(draftSource, analysis: draftAnalysis, recipe: SelfTest.recipe(nil, 0))
            let available = analysis.availableFeatures()
            for feature in EditFeature.allCases where feature.isShape || feature == .smoothSkin {
                let isFace = feature.group == .face
                if isFace && analysis.faces.isEmpty { continue }
                if !isFace && analysis.mainBody == nil && analysis.personBitmap == nil { continue }
                var line: [String] = []
                var best = 0
                for amount in feature.range.lowerBound < 0 ? [-1.0, 1.0] : [1.0] {
                    let r = SelfTest.recipe(feature, amount)
                    let plan = Reshaper.plan(for: analysis, recipe: r)
                    let t = Date()
                    let edited = PhotoEditor.render(source, analysis: analysis, recipe: r)
                    guard let shown = PhotoEditor.makeUIImage(edited) else { continue }
                    let ms = Int(-t.timeIntervalSinceNow * 1000)
                    let d = SelfTest.diff(base, CIImage(image: shown) ?? edited)
                    let draft = SelfTest.diff(draftBase, PhotoEditor.render(draftSource, analysis: draftAnalysis, recipe: r))
                    best = max(best, min(d.changed, draft.changed * 4))
                    line.append(String(format: "%+d: ops %d move %.0fpx, changed %d px (max diff %d), live render %d ms", Int(amount * 100),
                                       plan.ops.count + (plan.legs == nil ? 0 : 1), plan.maxShift, d.changed, d.maxDiff, ms))
                    _ = draft
                }
                if [.noseWidth, .faceWidth, .faceHeight, .eyeSize, .doubleChin, .arms, .waist, .shoulders].contains(feature) {
                    let r = SelfTest.recipe(feature, -1)
                    let plan = Reshaper.plan(for: analysis, recipe: r)
                    var box = CGRect.null
                    for op in plan.ops { box = box.union(op.bounds.insetBy(dx: op.bounds.width / 3, dy: op.bounds.height / 3)) }
                    SelfTest.save(name, feature.rawValue, [base, PhotoEditor.render(source, analysis: analysis, recipe: r)], focus: box)
                }
                // A body part that isn't in the photo (no waist in a head-and-shoulders shot) is offered nowhere: skip it.
                if !available.contains(feature) && best == 0 && feature.group == .body {
                    SelfTest.log("SKIP \(name) \(feature.rawValue): not in this photo"); continue
                }
                rec(feature.rawValue, best > 20, (available.contains(feature) ? "" : "[not offered] ") + line.joined(separator: " | "))
            }

            // Erase: a brush stroke over the middle of the photo, then other people.
            let stroke = BrushStroke(points: [CGPoint(x: 0.15, y: 0.2), CGPoint(x: 0.35, y: 0.22)], width: 0.05)
            let t1 = Date()
            let brushed = PhotoEditor.erase(source, analysis: analysis, removePeople: false, strokes: [stroke])
            let brushMask = MaskPainter(size: analysis.size).strokes([stroke])
            let inside = SelfTest.diff(source, brushed, mask: brushMask)
            let shown = CIImage(color: CIColor(red: 0.9, green: 0.2, blue: 0.4, alpha: 0.6)).cropped(to: source.extent)
                .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: source, kCIInputMaskImageKey: brushMask])
            SelfTest.save(name, "brush", [shown, brushed], focus: nil)
            rec("brush erase", inside.meanInMask > 3,
                String(format: "%.1f s, mean change inside stroke %.1f, changed %d px, AI fill=%@", -t1.timeIntervalSinceNow,
                       inside.meanInMask, inside.changed, NeuralInpainter.lastFillUsedModel ? "yes" : "no"))
            // Rubbing out the whole stroke again: nothing may be erased.
            var rubOut = stroke; rubOut.isEraser = true; rubOut.width *= 1.6
            let undone = PhotoEditor.erase(source, analysis: analysis, removePeople: false, strokes: [stroke, rubOut])
            let left = SelfTest.diff(source, undone, mask: brushMask)
            rec("brush rubbed out", left.changed < 50, "changed \(left.changed) px after rubbing the stroke out")
            // Smoothing brush on the first face.
            if let face = analysis.faces.first {
                let c = CGPoint(x: face.bounds.midX / analysis.size.width, y: (face.bounds.midY - face.bounds.height * 0.15) / analysis.size.height)
                let w = face.bounds.width / max(analysis.size.width, analysis.size.height)
                let smooth = BrushStroke(points: [CGPoint(x: c.x - w * 0.3, y: c.y), CGPoint(x: c.x + w * 0.3, y: c.y)], width: w * 0.3, strength: 1)
                let smoothed = PhotoEditor.render(source, analysis: analysis, recipe: SelfTest.recipe(nil, 0), smoothStrokes: [smooth])
                let d = SelfTest.diff(base, smoothed, mask: MaskPainter(size: analysis.size).strokes([smooth]))
                SelfTest.save(name, "smooth-brush", [base, smoothed], focus: face.bounds)
                rec("smooth brush", d.meanInMask > 0.5, String(format: "mean change inside brush %.1f", d.meanInMask))
            }
            if let others = analysis.otherPeopleMask {
                let t2 = Date()
                let erased = PhotoEditor.erase(source, analysis: analysis, removePeople: true, strokes: [])
                let d = SelfTest.diff(source, erased, mask: others)
                SelfTest.save(name, "erase-people", [source, erased], focus: nil)
                rec("erase people", d.meanInMask > 3,
                    String(format: "%.1f s, mean change inside people %.1f, changed %d px, AI fill=%@", -t2.timeIntervalSinceNow,
                           d.meanInMask, d.changed, NeuralInpainter.lastFillUsedModel ? "yes" : "no"))
            }
            return out
        }.value
        for r in report { record(r.name, r.passed, r.detail) }
    }

    // MARK: Through the editor, like the user

    private static func testSession(_ name: String, image: UIImage) async {
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: recipe(nil, 0))
        guard await wait(timeout: 30, { !session.isAnalyzing && !session.isRendering && !session.isErasing }) else {
            record("\(name) editor", false, "analysis never finished"); return
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard let before = session.preview.flatMap({ CIImage(image: $0) }) else { return }
        var tools: [EditFeature] = [.noseWidth, .faceWidth, .eyeSize, .doubleChin, .waist, .arms]
        tools = tools.filter { session.available.contains($0) }
        for feature in tools {
            var r = session.recipe
            r[feature] = FeatureSetting(enabled: true, amount: feature.range.lowerBound < 0 ? -1 : 1)
            session.recipe = r
            _ = await wait(timeout: 20) { !session.isRendering }
            try? await Task.sleep(nanoseconds: 300_000_000)
            let after = session.preview.flatMap { CIImage(image: $0) }
            let d = after.map { diff(before, $0) }
            record("\(name) editor \(feature.rawValue)", (d?.changed ?? 0) > 20,
                   "preview changed \(d?.changed ?? -1) px (max diff \(d?.maxDiff ?? -1))")
            session.recipe[feature] = FeatureSetting(enabled: true, amount: 0)
            _ = await wait(timeout: 20) { !session.isRendering }
        }
        // Brush in the editor.
        session.addStrokes([BrushStroke(points: [CGPoint(x: 0.15, y: 0.2), CGPoint(x: 0.35, y: 0.22)], width: 0.05)])
        let erased = await wait(timeout: 60) { !session.isErasing && !session.isRendering }
        try? await Task.sleep(nanoseconds: 400_000_000)
        if let after = session.preview.flatMap({ CIImage(image: $0) }) {
            let mask = MaskPainter(size: before.extent.size).strokes(session.strokes)
            let d = diff(before, after, mask: mask)
            record("\(name) editor brush", erased && d.meanInMask > 3, String(format: "mean change inside stroke %.1f", d.meanInMask))
        }
        if session.available.contains(.removePeople) {
            session.clearStrokes()
            _ = await wait(timeout: 60) { !session.isErasing && !session.isRendering }
            session.recipe[.removePeople] = FeatureSetting(enabled: true, amount: 1)
            let done = await wait(timeout: 90) { !session.isErasing && !session.isRendering }
            try? await Task.sleep(nanoseconds: 400_000_000)
            let d = session.preview.flatMap { CIImage(image: $0) }.map { diff(before, $0) }
            record("\(name) editor erase people", done && (d?.changed ?? 0) > 200, "changed \(d?.changed ?? -1) px")
        }
        // Full size export with the nose edit.
        session.recipe[.removePeople] = FeatureSetting(enabled: false, amount: 1)
        if session.available.contains(.noseWidth) {
            session.recipe[.noseWidth] = FeatureSetting(enabled: true, amount: -1)
            let t = Date()
            let full = await session.renderFullSize()
            session.recipe[.noseWidth] = FeatureSetting(enabled: true, amount: 0)
            let plain = await session.renderFullSize()
            if let full, let plain, let a = CIImage(image: full), let b = CIImage(image: plain) {
                let d = diff(a, b)
                record("\(name) export noseWidth", d.changed > 20,
                       String(format: "full size %dx%d, changed %d px, %.1f s", Int(full.size.width), Int(full.size.height), d.changed, -t.timeIntervalSinceNow))
            }
        }
    }

    /// The user's real flow: a new photo gets their MyTune, then they move the nose slider and brush.
    private static func testUserFlow(_ name: String, image: UIImage, recipe: EditRecipe) async {
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: recipe, isAutoEdit: true)
        guard await wait(timeout: 60, { !session.isAnalyzing && !session.isRendering && !session.isErasing }) else {
            record("\(name) my-tune flow", false, "never finished (analyzing \(session.isAnalyzing) erasing \(session.isErasing))"); return
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard let before = session.preview.flatMap({ CIImage(image: $0) }) else { return }
        let shown = EditGroup.allCases.map { g in "\(g.rawValue): \(session.recipe.isGroupEnabled(g) ? g.features.filter { session.available.contains($0) }.count : 0) sliders" }
        log("[\(name)] my-tune flow shows \(shown.joined(separator: ", ")); note: \(session.appliedNote ?? "-")")
        for feature in [EditFeature.noseWidth, .waist, .arms] where session.available.contains(feature) {
            let old = session.recipe[feature]
            // Move well away from the value MyTune already set.
            session.recipe[feature] = FeatureSetting(enabled: true, amount: old.amount < -0.4 ? 0.6 : -1, option: old.option)
            _ = await wait(timeout: 20) { !session.isRendering }
            try? await Task.sleep(nanoseconds: 300_000_000)
            let d = session.preview.flatMap { CIImage(image: $0) }.map { diff(before, $0) }
            record("\(name) my-tune \(feature.rawValue) moved", (d?.changed ?? 0) > 20, "changed \(d?.changed ?? -1) px (group on: \(session.recipe.isGroupEnabled(feature.group)))")
            session.recipe[feature] = old
            _ = await wait(timeout: 20) { !session.isRendering }
        }
    }

    private static func wait(timeout: Double, _ done: @escaping () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        // Give the work a moment to start first.
        try? await Task.sleep(nanoseconds: 150_000_000)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    // MARK: Helpers

    /// Before/after side by side, written to Documents/selftest (copied off the phone with devicectl).
    nonisolated static func save(_ name: String, _ what: String, _ images: [CIImage], focus: CGRect?) {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("selftest")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let height: CGFloat = 900
        var x: CGFloat = 0
        var canvas = CIImage.empty()
        for image in images {
            var part = image
            if let focus, !focus.isNull {
                let side = max(focus.width, focus.height, 120) * 1.3
                let box = CGRect(x: focus.midX - side / 2, y: focus.midY - side / 2, width: side, height: side).intersection(image.extent)
                part = image.cropped(to: box)
            }
            let scale = height / part.extent.height
            let placed = part.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            canvas = placed.transformed(by: CGAffineTransform(translationX: x - placed.extent.minX, y: -placed.extent.minY)).composited(over: canvas)
            x += placed.extent.width + 10
        }
        let rect = CGRect(x: 0, y: 0, width: x - 10, height: height)
        guard let cg = PhotoEditor.context.createCGImage(canvas.composited(over: CIImage(color: .white).cropped(to: rect)), from: rect),
              let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.85) else { return }
        let base = name.replacingOccurrences(of: ".jpg", with: "").replacingOccurrences(of: ".heic", with: "-heic")
        try? data.write(to: folder.appendingPathComponent("\(base)-\(what).jpg"))
    }

    nonisolated static func recipe(_ feature: EditFeature?, _ amount: Double) -> EditRecipe {
        var r = EditRecipe.starter
        for f in EditFeature.allCases { r[f] = FeatureSetting(enabled: !f.isSwitchOnly, amount: f.isSwitchOnly ? 1 : 0, option: f.defaultSetting.option) }
        r[.removePeople] = FeatureSetting(enabled: false, amount: 1)
        r[.straighten] = FeatureSetting(enabled: false, amount: 1)
        if let feature { r[feature] = FeatureSetting(enabled: true, amount: amount, option: feature.defaultSetting.option) }
        return r
    }

    struct Diff { var changed: Int; var maxDiff: Int; var meanInMask: Double }

    /// Pixels that differ by more than 12 in any channel, the biggest difference, and the
    /// mean difference inside `mask` (white). Both images are compared at `a`'s size.
    nonisolated static func diff(_ a: CIImage, _ b: CIImage, mask: CIImage? = nil) -> Diff {
        let extent = a.extent.integral
        let bScaled = b.scaled(to: extent.size).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        guard let pa = RGBABitmap(image: a, extent: extent), let pb = RGBABitmap(image: bScaled, extent: extent) else {
            return Diff(changed: -1, maxDiff: -1, meanInMask: -1)
        }
        let m = mask.flatMap { GrayBitmap($0.scaled(to: extent.size).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)), extent: extent) }
        var changed = 0, maxDiff = 0, sum = 0.0, count = 0
        for i in 0..<(pa.width * pa.height) {
            let o = i * 4
            let d = max(abs(Int(pa.pixels[o]) - Int(pb.pixels[o])), abs(Int(pa.pixels[o + 1]) - Int(pb.pixels[o + 1])),
                        abs(Int(pa.pixels[o + 2]) - Int(pb.pixels[o + 2])))
            if d > 12 { changed += 1 }
            maxDiff = max(maxDiff, d)
            if let m, m.pixels[i] > 127 { sum += Double(d); count += 1 }
        }
        return Diff(changed: changed, maxDiff: maxDiff, meanInMask: count > 0 ? sum / Double(count) : 0)
    }
}

extension FeatureSetting {
    var displayValueText: String { "\(Int((amount * 100).rounded()))\(enabled ? "" : " (off)")" }
}

extension WarpPlan {
    /// The biggest move of any single liquify step, in pixels.
    var maxShift: CGFloat {
        ops.map { op -> CGFloat in
            switch op.kind {
            case .push(_, let shift): return min(abs(shift), 0.75 * min(op.reachInside, op.reachOutside))
            case .magnify(let strength): return abs(strength) * op.reachInside * 0.6
            }
        }.max() ?? 0
    }
}
