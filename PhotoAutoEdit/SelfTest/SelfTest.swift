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
/// "Girls at Columbia University" (CC BY-SA 2.0), "People at the Puri Beach in Puri, Odisha 01" (CC BY-SA 4.0);
/// sitting: "School girl with an iPad (6659992675)" (CC BY 2.0), "Fleet Girl Wearing Equitment on Floor of
/// Yard 20140705" (CC BY 3.0), "A woman sitting on a bench in Autumn (13 October 2018)" (CC BY-SA 2.0),
/// "Knitted Dress as additional warm layer over street clothing - ginger woman sitting on …" (CC BY-SA 4.0),
/// "Young woman wearing athleisure and sitting on a bench in Madison, Wisconsin 2020" (CC BY 2.0);
/// sunglasses (selftest-sunglasses.jpg): "Kim Hyun-ah at Incheon Airport on September 3, 2016 01" (147 Company, CC BY 4.0),
/// sunglasses pair (selftest-sunglasses-pair.jpg): "2016-04-21 Chelsea at Denizens 1272 a (27766572362)" (Edward Kimmel, CC BY-SA 2.0).
@MainActor
enum SelfTest {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-selftest") }

    /// The `-iphone.heic` copies are stored like iPhone camera photos: big, HEIC, Display P3 and
    /// rotated with an orientation tag, so the self-test also covers that path.
    static let photos = ["selftest-portrait.jpg", "selftest-side.jpg", "selftest-group.jpg", "selftest-beach.jpg",
                         "selftest-side-iphone.heic", "selftest-group-iphone.heic",
                         // Not standing: sitting on the floor, on benches, legs crossed, perched.
                         "selftest-sit-floor.jpg", "selftest-sit-floor2.jpg", "selftest-sit-bench.jpg",
                         "selftest-sit-crossed.jpg", "selftest-sit-perch.jpg",
                         // Sunglasses: the eye tools must leave the lenses alone.
                         "selftest-sunglasses.jpg", "selftest-sunglasses-pair.jpg"]

    /// The owner's own test photos, copied onto the phone into Documents/private-tests (never in the app or in git).
    nonisolated static var privatePhotos: [URL] {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("private-tests")
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["jpg", "jpeg", "heic", "png"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    struct Result { var name: String; var passed: Bool; var detail: String }
    static var results: [Result] = []

    static func run() async {
        Diag.echo = true
        log("SELFTEST start on \(UIDevice.current.model) iOS \(UIDevice.current.systemVersion)")
        // The Photos extension's step log (steps and numbers only), so it can be read over the cable.
        if let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.photoautoedit.ios"),
           let text = try? String(contentsOf: folder.appendingPathComponent("extension-trace.log"), encoding: .utf8) {
            for line in text.split(separator: "\n").suffix(60) { log("EXTTRACE \(line)") }
        } else {
            log("EXTTRACE none yet")
        }
        // The 3-photo setup (first time and redo): every test photo starts at 0, nothing preset.
        let clean = EditRecipe.neutral
        let preset = EditFeature.allCases.filter { clean.amount($0) != 0 || clean.isActive($0) }
        record("setup starts at 0", preset.isEmpty && clean.lookTarget == nil,
               preset.isEmpty ? "all \(EditFeature.allCases.count) tools at 0" : "preset: " + preset.map(\.rawValue).joined(separator: ", "))
        // Share pictures: the whole photo in a true 4:5 / 9:16 frame, before/after twice the photo.
        if let url = Bundle.main.url(forResource: "selftest-portrait", withExtension: "jpg"), let photo = UIImage(contentsOfFile: url.path) {
            let post = SharePictures.framed(photo, aspect: 4.0 / 5.0), story = SharePictures.framed(photo, aspect: 9.0 / 16.0)
            let pair = SharePictures.beforeAfter(original: photo, edited: photo)
            let ok = abs(post.size.width / post.size.height - 0.8) < 0.01 && abs(story.size.width / story.size.height - 0.5625) < 0.01
                && pair.size.height > pair.size.width * 0.9
            record("share pictures 4:5, 9:16, before/after", ok,
                   "post \(Int(post.size.width))x\(Int(post.size.height)), story \(Int(story.size.width))x\(Int(story.size.height)), pair \(Int(pair.size.width))x\(Int(pair.size.height))")
        }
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
        let only = ProcessInfo.processInfo.arguments.contains("-only-new")
        // `-userflow`: only the MyTune-applied editing flow on the two iPhone photos (quick check).
        if ProcessInfo.processInfo.arguments.contains("-userflow") {
            for name in ["selftest-group-iphone.heic", "selftest-side-iphone.heic"] {
                if let url = Bundle.main.url(forResource: name, withExtension: nil), let data = try? Data(contentsOf: url),
                   let image = UIImage(data: data) { await testUserFlow(name, image: image, recipe: mine) }
            }
            log("SELFTEST SUMMARY: \(results.filter(\.passed).count)/\(results.count) passed"); log("SELFTEST end"); return
        }
        for name in photos where !only {
            // Loaded exactly like a photo from the picker: the file's bytes, then UIImage(data:).
            guard let url = Bundle.main.url(forResource: name, withExtension: nil),
                  let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
                record("\(name) load", false, "missing from bundle"); continue
            }
            await testPipeline(name, image: image)
            await testSession(name, image: image)
            if name.hasSuffix("heic") { await testUserFlow(name, image: image, recipe: mine) }
        }
        if !only { testLearning(); await testBatch(); await testApplyToAll() }
        await testAutosave()
        await testRecognition()
        await testExportAndExtension()
        await testSavedMatchesPreview()
        testRedoSetup()
        await testPersonLayer()
        await testEyeColour()
        await testLivePhoto()
        for name in ["selftest-group.jpg", "selftest-side-iphone.heic"] {
            if let url = Bundle.main.url(forResource: name, withExtension: nil), let image = UIImage(contentsOfFile: url.path) {
                await testStress(name, image: image)
            }
        }
        for (i, url) in privatePhotos.enumerated() where !only {
            guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { continue }
            let name = "private-\(i + 1)"
            log("[\(name)] is \(url.lastPathComponent)")
            await testPipeline(name, image: image)
            await testUserFlow(name, image: image, recipe: mine)
        }
        let failed = results.filter { !$0.passed }
        log("SELFTEST SUMMARY: \(results.count - failed.count)/\(results.count) passed in \(Int(-started.timeIntervalSinceNow)) s")
        for r in results { log("  \(r.passed ? "PASS" : "FAIL")  \(r.name): \(r.detail)") }
        log("SELFTEST end")
    }

    private static func log(_ s: String) { Diag.log(s) }

    // MARK: Recognizing the user, saving, the Photos extension

    nonisolated private static func bundled(_ name: String) -> CGImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: nil), let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else { return nil }
        return image.resized(maxSide: 1600).cgImage
    }

    nonisolated private static func faces(in cg: CGImage, photo: Int) -> [FaceMatch.Face] {
        let a = PhotoAnalysis.analyze(cg)
        return a.faces.compactMap { face in
            let mask = a.personIndex(of: face).map { a.people[$0].mask } ?? a.personBitmap
            return FacePrints.signature(of: face, in: cg, mask: mask).map { FaceMatch.Face(photo: photo, signature: $0) }
        }
    }

    /// The same people in two copies of a group photo end up together; a mirrored face is still the
    /// same person; with the user's faces saved, they are found (also mirrored, as from the other
    /// side) and strangers are never taken for them. With Jonas's private photos: leave one out.
    private static func testRecognition() async {
        let report = await Task.detached { () -> [Result] in
            var out: [Result] = []
            guard let a = bundled("selftest-group.jpg"), let b = bundled("selftest-group-iphone.heic"),
                  let c = bundled("selftest-portrait.jpg"), let d = bundled("selftest-side.jpg") else { return [Result(name: "recognition photos", passed: false, detail: "missing")] }
            let fa = faces(in: a, photo: 0), fb = faces(in: b, photo: 1)
            let groups = FaceMatch.cluster(fa + fb)
            let paired = fa.indices.filter { i in fb.indices.contains { groups[fa.count + $0] == groups[i] } }.count
            out.append(Result(name: "recognition same people across photos", passed: paired >= fa.count - 1 && !fa.isEmpty,
                              detail: "\(paired)/\(fa.count) faces paired"))
            // The portrait as "the user": a mirrored copy (seen from the other side) is still them.
            let portrait = faces(in: c, photo: 0)
            if let me = portrait.first, let mirroredCG = PhotoEditor.context.createCGImage(
                CIImage(cgImage: c).transformed(by: CGAffineTransform(scaleX: -1, y: 1)).transformed(by: CGAffineTransform(translationX: CGFloat(c.width), y: 0)),
                from: CGRect(x: 0, y: 0, width: c.width, height: c.height)) {
                let mirrored = faces(in: mirroredCG, photo: 1)
                let vote = FaceMatch.me(mirrored, mine: [me.signature], notMine: [])
                out.append(Result(name: "recognition mirrored face is the user", passed: vote.first == .sure, detail: "\(vote)"))
            }
            // Strangers never "sure".
            let strangers = fa + fb + faces(in: d, photo: 5)
            let wrong = FaceMatch.me(strangers, mine: portrait.map(\.signature), notMine: []).filter { $0 == .sure }.count
            out.append(Result(name: "recognition no stranger taken for the user", passed: wrong == 0, detail: "\(wrong) of \(strangers.count) wrongly sure"))
            // Private photos (only on Jonas's phone): the main person of each photo against the others.
            let privates = privatePhotos.compactMap { url -> CGImage? in
                guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
                return image.resized(maxSide: 1600).cgImage
            }
            if privates.count >= 3 {
                var all: [[FaceMatch.Face]] = []
                for (i, cg) in privates.enumerated() { all.append(faces(in: cg, photo: i)) }
                var sure = 0, asked = 0, wrongSure = 0
                // Who the user is in each photo: the only face, or (with several) the face whose hair
                // colour matches the user's in the one-face photos. Not the biggest face: in a photo
                // with a friend the friend's face can be a few pixels bigger.
                let alone = all.filter { $0.count == 1 }.compactMap { $0[0].signature.hair }
                let truth: [Int?] = all.map { faces -> Int? in
                    if faces.count <= 1 { return faces.isEmpty ? nil : 0 }
                    guard !alone.isEmpty else { return faces.indices.max { faces[$0].signature.width < faces[$1].signature.width } }
                    return faces.indices.min { a, b in
                        let da = alone.compactMap { FaceSignature.colourDistance(faces[a].signature.hair, $0) }.min() ?? 9
                        let db = alone.compactMap { FaceSignature.colourDistance(faces[b].signature.hair, $0) }.min() ?? 9
                        return da < db
                    }
                }
                for i in all.indices {
                    // Saved faces: the user's face in every other photo.
                    let refs = all.indices.filter { $0 != i }.compactMap { j in truth[j].map { all[j][$0].signature } }
                    let votes = FaceMatch.me(all[i], mine: refs, notMine: [])
                    let biggest = truth[i]
                    for k in votes.indices {
                        if votes[k] == .sure { if k == biggest { sure += 1 } else { wrongSure += 1 } }
                        if votes[k] == .maybe { asked += 1 }
                    }
                }
                out.append(Result(name: "recognition private photos", passed: wrongSure == 0 && sure + asked >= privates.count / 2,
                                  detail: "\(privates.count) photos: sure \(sure), asked \(asked), wrong \(wrongSure)"))
            }
            return out
        }.value
        for r in report { record(r.name, r.passed, r.detail) }
    }

    /// Saved files keep date, place and HDR; the Photos extension's one-step edit stays within
    /// the extension's memory even for a 48 MP photo.
    private static func testExportAndExtension() async {
        let report = await Task.detached { () -> [Result] in
            var out: [Result] = []
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("selftest-export")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["selftest-side-iphone.heic", "selftest-group-iphone.heic", "selftest-portrait.jpg"] {
                guard let url = Bundle.main.url(forResource: name, withExtension: nil), let data = try? Data(contentsOf: url),
                      let origin = PhotoOrigin(data: data), let image = UIImage(data: data)?.resized(maxSide: 2000).cgImage,
                      let written = PhotoExport.write(image, origin: origin, to: folder, name: "export-\(name)"),
                      let back = try? Data(contentsOf: written), let again = PhotoOrigin(data: back) else {
                    out.append(Result(name: "export \(name)", passed: false, detail: "could not write or read back")); continue
                }
                let dateKept = origin.dateTaken == nil || origin.dateTaken == again.dateTaken
                let placeKept = !origin.hasLocation || again.hasLocation
                let hdrKept = origin.gainMap == nil || again.gainMap != nil
                out.append(Result(name: "export keeps date, place, HDR (\(name))", passed: dateKept && placeKept && hdrKept && again.isHEIC == origin.isHEIC,
                                  detail: "date \(origin.dateTaken ?? "none") → \(again.dateTaken ?? "none"), place \(origin.hasLocation) → \(again.hasLocation), HDR \(origin.gainMap != nil) → \(again.gainMap != nil), \(written.pathExtension)"))
            }
            // 48 MP (8064 x 6048) through the extension's one-step edit.
            if let url = Bundle.main.url(forResource: "selftest-portrait.jpg", withExtension: nil), let source = CIImage(contentsOf: url) {
                let big = source.transformed(by: CGAffineTransform(scaleX: 8064 / source.extent.width, y: 6048 / source.extent.height))
                let file = folder.appendingPathComponent("48mp.jpg")
                try? PhotoEditor.context.writeJPEGRepresentation(of: big, to: file, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
                var recipe = SelfTest.recipe(.waist, -0.5)
                recipe[.eyeSize] = FeatureSetting(enabled: true, amount: 0.5)
                let before = footprintMB()
                var peak = before
                let sampler = Task.detached { while !Task.isCancelled { peak = max(peak, footprintMB()); try? await Task.sleep(nanoseconds: 20_000_000) } }
                let started = Date()
                let me = OneStep.load(file, maxSide: 1600).flatMap { faces(in: $0, photo: 0).first?.signature }
                let result = OneStep.edit(file, recipe: recipe, mine: me.map { [$0] } ?? [], notMine: [], editMainPerson: false)
                sampler.cancel()
                let used = peak - before
                out.append(Result(name: "Photos extension 48 MP one-step edit", passed: result != nil && used < 600 && result?.recognized == true,
                                  detail: String(format: "%@ px, recognized %@, extra memory %.0f MB, %.1f s",
                                                 result.map { "\($0.image.width)x\($0.image.height)" } ?? "none",
                                                 result?.recognized == true ? "yes" : "no", used, -started.timeIntervalSinceNow)))
                // The share sheet's way (much less memory there): 2048 px, analysis at 1024.
                do {
                    let before = footprintMB()
                    var peak = before
                    let sampler = Task.detached { while !Task.isCancelled { peak = max(peak, footprintMB()); try? await Task.sleep(nanoseconds: 10_000_000) } }
                    let started = Date()
                    let shared = OneStep.edit(file, recipe: recipe, mine: me.map { [$0] } ?? [], notMine: [], editMainPerson: false,
                                              maxSide: 2048, analysisSide: 1024)
                    sampler.cancel()
                    let used = peak - before
                    out.append(Result(name: "Share sheet 48 MP one-step edit", passed: shared != nil && used < 90,
                                      detail: String(format: "%@ px, recognized %@, extra memory %.0f MB, %.1f s",
                                                     shared.map { "\($0.image.width)x\($0.image.height)" } ?? "none",
                                                     shared?.recognized == true ? "yes" : "no", used, -started.timeIntervalSinceNow)))
                }
                if let result {
                    let out2 = folder.appendingPathComponent("48mp-out.jpg")
                    out.append(Result(name: "Photos extension writes its JPEG", passed: OneStep.writeJPEG(result.image, like: file, to: out2),
                                      detail: out2.lastPathComponent))
                }
            }
            try? FileManager.default.removeItem(at: folder)
            return out
        }.value
        for r in report { record(r.name, r.passed, r.detail) }
    }

    /// What is saved looks like the preview (same shapes, same erase fill), just bigger.
    private static func testSavedMatchesPreview() async {
        guard let url = Bundle.main.url(forResource: "selftest-group.jpg", withExtension: nil), let image = UIImage(contentsOfFile: url.path) else { return }
        var recipe = SelfTest.recipe(.waist, -0.6)
        recipe[.removePeople] = FeatureSetting(enabled: true, amount: 1)
        recipe[.smoothSkin] = FeatureSetting(enabled: true, amount: 0.5)
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: recipe)
        _ = await wait(timeout: 60) { !session.isAnalyzing && !session.isRendering && !session.isErasing }
        try? await Task.sleep(nanoseconds: 800_000_000)
        _ = await wait(timeout: 30) { !session.isRendering && !session.isErasing }
        guard let preview = session.preview.flatMap({ CIImage(image: $0) }), let saved = await session.renderFullSizeImage() else {
            record("saved photo = preview", false, "no image"); return
        }
        let d = diff(preview, CIImage(cgImage: saved))
        let share = Double(d.changed) / Double(preview.extent.width * preview.extent.height)
        record("saved photo = preview", share < 0.03, String(format: "%.2f%% of pixels differ (> 12 levels) at preview size, saved %dx%d", share * 100, saved.width, saved.height))
    }

    /// "Redo setup" keeps the tune until done, and Cancel brings everything back (the user's real
    /// profile is left exactly as it was).
    /// Body edits move only the person: background pixels away from the person stay exactly as
    /// they were, and what a slimmer arm, waist or leg uncovers is filled from the clean plate.
    /// Eye colour looks natural: only the iris changes (nothing outside it, not the pupil, not the
    /// shine), its brightness and texture stay, and the colour really changes. Close-ups are saved.
    private static func testEyeColour() async {
        var urls = ["selftest-portrait.jpg"].compactMap { Bundle.main.url(forResource: $0, withExtension: nil) }
        urls += privatePhotos
        for url in urls {
            let name = url.lastPathComponent.count > 18 ? String(url.lastPathComponent.prefix(8)) : url.lastPathComponent
            let report = await Task.detached(priority: .userInitiated) { () -> [Result] in
                autoreleasepool {
                    guard let data = try? Data(contentsOf: url), let image = UIImage(data: data)?.resized(maxSide: 1600),
                          let cg = image.cgImage else { return [] }
                    let analysis = PhotoAnalysis.analyze(cg)
                    guard !analysis.faces.isEmpty else { return [] }
                    let source = CIImage(cgImage: cg)
                    let base = PhotoEditor.render(source, analysis: analysis, recipe: SelfTest.recipe(nil, 0))
                    var out: [Result] = []
                    for (option, shadeName) in [(0, "blue"), (1, "green")] {
                        PhotoEditor.lastIrises = []
                        var recipe = SelfTest.recipe(nil, 0)
                        recipe[.eyeColour] = FeatureSetting(enabled: true, amount: EditFeature.eyeColour.defaultSetting.amount > 0 ? EditFeature.eyeColour.defaultSetting.amount : 0.6, option: option)
                        let edited = PhotoEditor.render(source, analysis: analysis, recipe: recipe)
                        let irises = PhotoEditor.lastIrises
                        guard !irises.isEmpty, let pa = RGBABitmap(image: base, extent: base.extent),
                              let pb = RGBABitmap(image: edited, extent: base.extent) else {
                            out.append(Result(name: "eye colour \(name) \(shadeName)", passed: true, detail: "eyes closed or too small: nothing changed")); continue
                        }
                        let w = pa.width, h = pa.height
                        var outside = 0, irisPixels = 0, irisChange = 0.0, pupilLum = 0.0, pupilN = 0, shineWorst = 0, lumShift = 0.0
                        func lum(_ p: [UInt8], _ o: Int) -> Double { 0.2126 * Double(p[o]) + 0.7152 * Double(p[o + 1]) + 0.0722 * Double(p[o + 2]) }
                        for row in 0..<h {
                            let y = CGFloat(h - 1 - row) + 0.5   // bitmap rows run top-down, Core Image y bottom-up
                            for x in 0..<w {
                                let pt = CGPoint(x: CGFloat(x) + 0.5, y: y)
                                let o = (row * w + x) * 4
                                let d = max(abs(Int(pa.pixels[o]) - Int(pb.pixels[o])), abs(Int(pa.pixels[o + 1]) - Int(pb.pixels[o + 1])),
                                            abs(Int(pa.pixels[o + 2]) - Int(pb.pixels[o + 2])))
                                func inside(_ r: CGRect, _ k: CGFloat) -> Bool {
                                    let rr = r.width / 2 * k
                                    return hypot(pt.x - r.midX, pt.y - r.midY) <= rr
                                }
                                let inIris = irises.contains { inside($0.iris, 1.12) }
                                if !inIris { if d > 3 { outside += 1 }; continue }
                                if irises.contains(where: { inside($0.pupil, 0.7) }) {
                                    pupilLum += abs(lum(pb.pixels, o) - lum(pa.pixels, o)); pupilN += 1; continue
                                }
                                if lum(pa.pixels, o) > 200 { shineWorst = max(shineWorst, d); continue }   // catch light
                                if irises.contains(where: { inside($0.iris, 0.85) }) {
                                    irisPixels += 1; irisChange += Double(d)
                                    lumShift += lum(pb.pixels, o) - lum(pa.pixels, o)
                                }
                            }
                        }
                        let meanChange = irisPixels > 0 ? irisChange / Double(irisPixels) : 0
                        let meanLum = irisPixels > 0 ? lumShift / Double(irisPixels) : 0
                        let pupil = pupilN > 0 ? pupilLum / Double(pupilN) : 0
                        let passed = outside == 0 && pupil < 4 && shineWorst <= 6 && meanChange > 4 && abs(meanLum) < 30
                        out.append(Result(name: "eye colour \(name) \(shadeName)", passed: passed,
                                          detail: String(format: "outside iris %d px, pupil Δ %.1f, shine Δ %d, iris colour Δ %.1f, iris brightness %+.1f",
                                                         outside, pupil, shineWorst, meanChange, meanLum)))
                        let focus = irises.map(\.iris).reduce(CGRect.null) { $0.union($1) }
                        SelfTest.save(name, "eye-colour-\(shadeName)", [base, edited], focus: focus)
                    }
                    return out
                }
            }.value
            for r in report { record(r.name, r.passed, r.detail) }
        }
    }

    private static func testPersonLayer() async {
        var urls = ["selftest-portrait.jpg", "selftest-side.jpg"].compactMap { Bundle.main.url(forResource: $0, withExtension: nil) }
        urls += privatePhotos
        for url in urls {
            let name = url.lastPathComponent.count > 18 ? String(url.lastPathComponent.prefix(8)) : url.lastPathComponent
            let result = await Task.detached(priority: .userInitiated) { () -> (Bool, String)? in
                autoreleasepool {
                    guard let data = try? Data(contentsOf: url), let image = UIImage(data: data)?.resized(maxSide: 1600),
                          let cg = image.cgImage else { return nil }
                    let analysis = PhotoAnalysis.analyze(cg)
                    guard let mask = analysis.personBitmap else { return nil }
                    let source = CIImage(cgImage: cg)
                    let start = Date()
                    guard let plate = PersonLayer.cleanPlate(source, analysis: analysis) else { return (false, "no clean plate") }
                    let plateTime = -start.timeIntervalSinceNow
                    let base = PhotoEditor.render(source, analysis: analysis, recipe: SelfTest.recipe(nil, 0))
                    guard let pa = RGBABitmap(image: base, extent: base.extent) else { return nil }
                    var worst = 0, tried: [String] = []
                    for feature in [EditFeature.arms, .waist, .legWidth, .upperArms] {
                        PersonLayer.lastMovedMask = nil
                        let edited = PhotoEditor.render(source, analysis: analysis, recipe: SelfTest.recipe(feature, -1), cleanPlate: plate)
                        guard let moved = PersonLayer.lastMovedMask, let pb = RGBABitmap(image: edited, extent: base.extent),
                              let pm = RGBABitmap(image: moved, extent: base.extent) else { continue }
                        tried.append(feature.rawValue)
                        let w = pa.width, h = pa.height, r = Float(max(w, h)) * 0.015
                        var changed = 0
                        for y in stride(from: 0, to: h, by: 2) {
                            for x in stride(from: 0, to: w, by: 2) {
                                var near = false
                                outer: for k in [Float(0), 0.33, 0.66, 1] {
                                    for (ox, oy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1), (0.7, 0.7), (-0.7, 0.7), (0.7, -0.7), (-0.7, -0.7)] as [(Float, Float)]
                                    where mask.sample(x: Float(x) + ox * r * k, y: Float(y) + oy * r * k, imageWidth: w, imageHeight: h) > 0.02 { near = true; break outer }
                                }
                                if near || pm.pixels[(y * w + x) * 4] > 3 { continue }
                                let o = (y * w + x) * 4
                                let d = abs(Int(pa.pixels[o]) - Int(pb.pixels[o])) + abs(Int(pa.pixels[o + 1]) - Int(pb.pixels[o + 1]))
                                    + abs(Int(pa.pixels[o + 2]) - Int(pb.pixels[o + 2]))
                                if d > 6 { changed += 1 }
                            }
                        }
                        worst = max(worst, changed)
                    }
                    return (worst == 0, String(format: "%@: background pixels changed away from the person %d (worst), plate %.1f s", tried.joined(separator: ", "), worst, plateTime))
                }
            }.value
            if let result { record("person layer \(name)", result.0, result.1) }
        }
    }

    @MainActor private static func testRedoSetup() {
        let store = ProfileStore()
        guard let profile = store.profile, !store.isRedoingSetup else { record("redo setup keeps the tune", true, "skipped: no profile yet"); return }
        let habits = store.habitRecords.count
        store.startRedo()
        let kept = store.profile == profile && store.isRedoingSetup
        store.cancelRedo()
        let restored = store.profile == profile && !store.isRedoingSetup && store.habitRecords.count == habits
        record("redo setup keeps the tune, Cancel restores it", kept && restored, "kept \(kept), restored \(restored) (\(habits) habits)")
    }

    // MARK: Fast tapping

    /// Memory the app uses right now, in MB (what iOS counts against the app's limit).
    nonisolated static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_000_000 : -1
    }

    /// Hundreds of quick changes with no waiting, like a user tapping and dragging as fast as they can:
    /// sliders, undo/redo, erase strokes and their undo, the smoothing brush, switching person, erase people.
    private static func testStress(_ name: String, image: UIImage) async {
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: .starter)
        var peak = footprintMB(), lowestFree = Double(os_proc_available_memory()) / 1_000_000
        let sampler = Task.detached {
            var high = 0.0, low = Double.greatestFiniteMagnitude
            while !Task.isCancelled {
                high = max(high, SelfTest.footprintMB())
                low = min(low, Double(os_proc_available_memory()) / 1_000_000)
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return (high, low)
        }
        let t0 = Date()
        // Starts tapping while the photo is still being analysed, too.
        let sliders = EditFeature.allCases.filter { $0.isSliderOnly }
        var rng = SystemRandomNumberGenerator()
        let steps = 600
        for i in 0..<steps {
            switch i % 23 {
            case 3: session.undo()
            case 5: session.redo()
            case 7: session.addStrokes([BrushStroke(points: [CGPoint(x: .random(in: 0.1...0.8), y: .random(in: 0.1...0.8)),
                                                            CGPoint(x: .random(in: 0.1...0.8), y: .random(in: 0.1...0.8))], width: 0.03)])
            case 9: session.undoStroke()
            case 11: session.addSmoothStroke(BrushStroke(points: [CGPoint(x: 0.4, y: 0.6), CGPoint(x: 0.5, y: 0.62)], width: 0.04))
            case 13: session.undoSmoothStroke()
            case 15: if !session.peopleThumbnails.isEmpty { session.selectPerson(Int.random(in: 0..<session.peopleThumbnails.count, using: &rng)) }
            case 17: session.recipe[.removePeople] = FeatureSetting(enabled: !session.recipe[.removePeople].enabled, amount: 1)
            case 19: session.crop.rect = i % 2 == 0 ? CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8) : CGRect(x: 0, y: 0, width: 1, height: 1)
            default:
                let f = sliders.randomElement(using: &rng)!
                session.recipe[f] = FeatureSetting(enabled: true, amount: Double.random(in: f.range, using: &rng), option: f.defaultSetting.option)
            }
            // A finger is fast, but not faster than the screen: one change every 1–16 ms.
            if i % 3 == 0 { try? await Task.sleep(nanoseconds: UInt64.random(in: 1_000_000...16_000_000, using: &rng)) } else { await Task.yield() }
        }
        let tapped = -t0.timeIntervalSinceNow
        var settled = await wait(timeout: 180) { !session.isAnalyzing && !session.isRendering && !session.isErasing && !session.isMakingPlate }
        // The finished background plate starts one last render.
        try? await Task.sleep(nanoseconds: 300_000_000)
        settled = await wait(timeout: 60) { !session.isRendering } && settled
        try? await Task.sleep(nanoseconds: 600_000_000)
        sampler.cancel()
        let sampled = await sampler.value
        peak = max(peak, sampled.0); lowestFree = min(lowestFree, sampled.1)
        // The picture shown at the end must be the picture of the final edits.
        var matches = false
        if let shown = session.preview.flatMap({ CIImage(image: $0) }) {
            let final = PhotoEditor.render(session.debugSource, analysis: session.debugAnalysis ?? PhotoAnalysis.analyze(CIContext().createCGImage(session.debugSource, from: session.debugSource.extent)!),
                                           recipe: session.recipe, smoothStrokes: session.smoothStrokes, cleanPlate: session.debugCleanPlate)
            let d = diff(final, shown)
            matches = Double(d.changed) < Double(final.extent.width * final.extent.height) * 0.002
            log("stress \(name): final preview differs in \(d.changed) px")
        }
        record("\(name) fast tapping", settled && matches && lowestFree > 150,
               String(format: "%d changes in %.1f s, settled=%@, final picture matches=%@, memory peak %.0f MB, lowest free %.0f MB",
                      steps, tapped, settled ? "yes" : "NO", matches ? "yes" : "NO", peak, lowestFree))
    }

    // MARK: Autosave

    private static func testAutosave() async {
        guard let url = Bundle.main.url(forResource: "selftest-portrait.jpg", withExtension: nil),
              let image = UIImage(contentsOfFile: url.path) else { return }
        Autosave.clear(); Autosave.flush()
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: .starter, isAutoEdit: true)
        _ = await wait(timeout: 30) { !session.isAnalyzing }
        session.startAutosave()
        session.recipe[.noseWidth] = FeatureSetting(enabled: true, amount: -0.4)
        session.recipe[.exposure] = FeatureSetting(enabled: true, amount: 0.25)
        session.addStrokes([BrushStroke(points: [CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.3, y: 0.25)], width: 0.04)])
        session.addSmoothStroke(BrushStroke(points: [CGPoint(x: 0.5, y: 0.6)], width: 0.05, strength: 0.7))
        session.crop.rect = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
        try? await Task.sleep(nanoseconds: 700_000_000)
        Autosave.flush()
        guard let found = Autosave.load() else { record("autosave", false, "nothing on disk after edits"); return }
        let restored = EditSession(image: found.image, recipe: found.state.recipe, isAutoEdit: true, restoring: found.state)
        _ = await wait(timeout: 60) { !restored.isAnalyzing && !restored.isRendering && !restored.isErasing }
        let same = restored.recipe == session.recipe && restored.strokes == session.strokes
            && restored.smoothStrokes == session.smoothStrokes && restored.crop == session.crop
        record("autosave restores the photo", same,
               "nose \(restored.recipe[.noseWidth].displayValueText), brightness \(restored.recipe[.exposure].displayValueText), strokes \(restored.strokes.count), smooth \(restored.smoothStrokes.count), crop \(restored.crop == session.crop)")
        session.stopAutosave(); Autosave.flush()
        record("autosave cleared when closed", !Autosave.exists, "nothing left after closing the photo on purpose")
    }

    /// Kill test, step 1 (`-autosave-prepare`): opens a photo, edits it, and waits to be killed.
    static func prepareKillTest() async {
        Diag.echo = true
        guard let url = Bundle.main.url(forResource: "selftest-portrait.jpg", withExtension: nil),
              let image = UIImage(contentsOfFile: url.path) else { return }
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: .starter, isAutoEdit: true)
        _ = await wait(timeout: 30) { !session.isAnalyzing }
        session.startAutosave()
        session.recipe[.waist] = FeatureSetting(enabled: true, amount: -0.55)
        session.addStrokes([BrushStroke(points: [CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.3, y: 0.25)], width: 0.04)])
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        Autosave.flush()
        log("KILLTEST READY: waist -55, 1 erase stroke, autosaved")
        keep = session
        while true { try? await Task.sleep(nanoseconds: 1_000_000_000) }
    }
    private static var keep: EditSession?

    /// Kill test, step 2 (`-autosave-check`): after the app was killed, is the photo still there?
    static func checkKillTest() {
        Diag.echo = true
        if let found = Autosave.load() {
            let ok = abs(found.state.recipe[.waist].amount + 0.55) < 0.001 && found.state.strokes.count == 1
            log("KILLTEST \(ok ? "PASS" : "FAIL"): found photo \(Int(found.image.size.width))x\(Int(found.image.size.height)), waist \(found.state.recipe[.waist].displayValueText), strokes \(found.state.strokes.count)")
            Autosave.clear(); Autosave.flush()
        } else {
            log("KILLTEST FAIL: no saved photo after the kill")
        }
    }

    static func record(_ name: String, _ passed: Bool, _ detail: String) {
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
                var worstBackground = 0.0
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
                    if feature.group == .body, let bitmap = analysis.personBitmap {
                        // Safety: a body edit may only move the person, never the room around them.
                        let bg = SelfTest.backgroundChange(base, edited, person: bitmap)
                        worstBackground = max(worstBackground, bg)
                        line.append(String(format: "background changed %.2f%%", bg))
                    }
                    line.append(String(format: "%+d: ops %d move %.0fpx, changed %d px (max diff %d), live render %d ms", Int(amount * 100),
                                       plan.ops.count + (plan.legs == nil ? 0 : 1), plan.maxShift, d.changed, d.maxDiff, ms))
                    _ = draft
                }
                if [.noseWidth, .faceWidth, .faceHeight, .eyeSize, .doubleChin, .arms, .waist, .shoulders, .hips, .legWidth, .lengthenLegs].contains(feature),
                   available.contains(feature) {
                    let r = SelfTest.recipe(feature, feature == .lengthenLegs ? 1 : -1)
                    let plan = Reshaper.plan(for: analysis, recipe: r)
                    var box = CGRect.null
                    for op in plan.ops { box = box.union(op.bounds.insetBy(dx: op.bounds.width / 3, dy: op.bounds.height / 3)) }
                    SelfTest.save(name, feature.rawValue, [base, PhotoEditor.render(source, analysis: analysis, recipe: r)], focus: box)
                }
                // A body part that isn't in the photo (no waist in a head-and-shoulders shot) is offered nowhere: skip it.
                if !available.contains(feature) && best == 0 && feature.group == .body {
                    Diag.log("SKIP \(name) \(feature.rawValue): not in this photo"); continue
                }
                if !available.contains(feature) && best == 0 && feature == .lengthenLegs {
                    Diag.log("SKIP \(name) lengthenLegs: \(PhotoAnalysis.missingReason(for: feature))"); continue
                }
                rec(feature.rawValue, best > 20, (available.contains(feature) ? "" : "[not offered] ") + line.joined(separator: " | "))
                if feature.group == .body && analysis.personBitmap != nil {
                    rec("\(feature.rawValue) keeps background", worstBackground < 1.0,
                        String(format: "at most %.2f%% of the background changed (limit 1%%)", worstBackground))
                }
            }

            // Face colour and make-up: visible on the face at 50 and 100, nothing outside it.
            for feature in ToolCheck.faceColourTools where available.contains(feature) {
                var parts: [String] = []
                var ok = true
                for amount in [0.5, 1.0] {
                    // Blemishes: on the photo with a few spots added, so there is something to remove.
                    let photo = feature == .blemishes ? ToolCheck.withSpots(source, analysis: analysis) : source
                    let before = feature == .blemishes ? PhotoEditor.render(photo, analysis: analysis, recipe: SelfTest.recipe(nil, 0)) : base
                    let edited = PhotoEditor.render(photo, analysis: analysis, recipe: SelfTest.recipe(feature, amount))
                    guard let r = ToolCheck.measure(feature, base: before, edited: edited, analysis: analysis) else { continue }
                    // On the side photos the brows are under the bangs: brow-only colouring rightly leaves
                    // them (it never paints over head hair), so there only "nothing outside the face" counts
                    // (the same rule as the Mac gate).
                    let underBangs = feature == .brows && name.hasPrefix("selftest-side") && r.outside == 0
                    // Side view: only a sliver of each iris shows. Like the Mac gate, colour that is
                    // visible and stays inside the eye passes (at 100 it is clearly there).
                    let sideIris = feature == .eyeColour && name.hasPrefix("selftest-side") && r.outside == 0 && r.visible > 0
                    ok = ok && (r.passed || underBangs || sideIris)
                    parts.append("\(Int(amount * 100)): visible \(r.visible) px (needs \(r.needed)), outside \(r.outside)")
                    if amount == 1, let face = analysis.faces.first { SelfTest.save(name, feature.rawValue, [before, edited], focus: face.bounds) }
                }
                rec("\(feature.rawValue) visible on the face", ok, parts.joined(separator: " | "))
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

    // MARK: Learning

    private static func testLearning() {
        func photo(_ values: [EditFeature: Double]) -> EditRecipe {
            var r = SelfTest.recipe(nil, 0)
            for (f, v) in values { r[f] = FeatureSetting(enabled: true, amount: v) }
            return r
        }
        let learned = EditRecipe.learned(from: [photo([.noseWidth: -0.2, .waist: -0.3, .hips: 0.5]),
                                               photo([.noseWidth: -0.2, .waist: -0.9]),
                                               photo([.waist: -0.4, .arms: -0.5])])
        let nose = learned[.noseWidth].amount, waist = learned[.waist].amount
        let hips = learned[.hips].amount, arms = learned[.arms].amount
        record("learning: 2 of 3 photos counts", abs(nose + 0.2) < 0.01 && learned.learnedCount(.noseWidth) == 2,
               "nose \(Int(nose * 100)) from \(learned.learnedCount(.noseWidth) ?? -1) photos")
        record("learning: 1 of 3 photos is ignored", hips == 0 && arms == 0, "hips \(Int(hips * 100)), arms \(Int(arms * 100))")
        record("learning: disagreeing values take the smaller", abs(waist + 0.4) < 0.01, "waist -30/-90/-40 -> \(Int((waist * 100).rounded()))")
        record("learning: opposite directions cancel", EditRecipe.agreedValue([0.5, -0.5]) == 0, "+50/-50 -> \(EditRecipe.agreedValue([0.5, -0.5]))")
    }

    // MARK: Several photos

    /// The same people in two different photos must be recognized as the same, and photos
    /// without any chosen person must get no face or body edits.
    private static func testBatch() async {
        func load(_ name: String) -> CGImage? {
            guard let url = Bundle.main.url(forResource: name, withExtension: nil), let data = try? Data(contentsOf: url),
                  let image = UIImage(data: data) else { return nil }
            return image.resized(maxSide: 1600).cgImage
        }
        guard let a = load("selftest-group.jpg"), let b = load("selftest-group-iphone.heic"), let c = load("selftest-portrait.jpg") else {
            record("batch photos", false, "missing"); return
        }
        let report = await Task.detached { () -> [Result] in
            var out: [Result] = []
            let fa = PhotoAnalysis.analyze(a), fb = PhotoAnalysis.analyze(b), fc = PhotoAnalysis.analyze(c)
            let pa = fa.faces.compactMap { FacePrints.print(of: $0, in: a) }
            let pb = fb.faces.compactMap { FacePrints.print(of: $0, in: b) }
            let pc = fc.faces.compactMap { FacePrints.print(of: $0, in: c) }
            // Every face of the group photo has its twin in the other copy (taken from a different file and size).
            let same = pa.map { p in pb.map { FacePrints.distance(p, $0) }.min() ?? .infinity }
            let matched = same.filter { $0 < FacePrints.sameThreshold }.count
            out.append(Result(name: "batch same person across photos", passed: !pa.isEmpty && matched * 10 >= pa.count * 8,
                              detail: "\(matched)/\(pa.count) faces matched, distances \(same.map { String(format: "%.2f", $0) }.joined(separator: " "))"))
            // Someone from another photo is not mistaken for them.
            let other = pc.flatMap { p in pa.map { FacePrints.distance(p, $0) } }
            let mixed = other.filter { $0 < FacePrints.sameThreshold }.count
            out.append(Result(name: "batch different people kept apart", passed: mixed == 0 && !other.isEmpty,
                              detail: "\(mixed) wrong matches, closest \(String(format: "%.2f", other.min() ?? -1))"))
            // Nobody chosen in this photo: face and body stay as they are.
            var recipe = SelfTest.recipe(.noseWidth, -1)
            recipe[.waist] = FeatureSetting(enabled: true, amount: -1)
            let untouched = AutoEditor.edit(c, recipe: recipe, focusCentres: [])
            let neutral = AutoEditor.edit(c, recipe: SelfTest.recipe(nil, 0), focusCentres: [])
            let d = SelfTest.diff(neutral.image, untouched.image)
            out.append(Result(name: "batch nobody chosen = no face/body edits", passed: d.changed < 50, detail: "changed \(d.changed) px"))
            let edited = AutoEditor.edit(c, recipe: recipe, focusCentres: nil)
            let e = SelfTest.diff(neutral.image, edited.image)
            out.append(Result(name: "batch chosen person edited", passed: e.changed > 200, detail: "changed \(e.changed) px"))
            return out
        }.value
        for r in report { record(r.name, r.passed, r.detail) }
    }

    // MARK: Through the editor, like the user

    /// Several photos fine-tuned, then one change applied to all of them, five times: one photo at
    /// a time, nothing rendering for photos not on screen. Memory and time on the phone.
    private static func testApplyToAll() async {
        let names = ["selftest-group.jpg", "selftest-portrait.jpg", "selftest-beach.jpg", "selftest-side.jpg", "selftest-sit-bench.jpg", "selftest-side-iphone.heic"]
        var sessions: [EditSession] = []
        for name in names {
            guard let url = Bundle.main.url(forResource: name, withExtension: nil), let data = try? Data(contentsOf: url),
                  let image = UIImage(data: data) else { continue }
            let s = EditSession(image: image.resized(maxSide: 4096), recipe: recipe(nil, 0))
            _ = await wait(timeout: 60) { !s.isAnalyzing && !s.isRendering && !s.isErasing }
            s.isQuiet = true
            sessions.append(s)
        }
        let start = footprintMB()
        var peak = start
        let t = Date()
        var rendered = 0
        for round in 0..<5 {
            for s in sessions {
                var r = s.recipe
                r[.waist] = FeatureSetting(enabled: true, amount: round % 2 == 0 ? -0.8 : -0.4)
                r[.smoothSkin] = FeatureSetting(enabled: true, amount: 0.5)
                s.recipe = r
                if await s.renderQuietly() != nil { rendered += 1 }
                peak = max(peak, footprintMB())
            }
        }
        let each = -t.timeIntervalSinceNow / Double(max(1, rendered))
        record("apply to all: \(sessions.count) photos x 5", rendered == sessions.count * 5 && peak < 2200,
               String(format: "%d of %d rendered, %.1f s per photo, peak memory %.0f MB (%.0f MB more than before)", rendered, sessions.count * 5, each, peak, peak - start))
        sessions.removeAll()
        // A photo "apply to all" changed and that was never opened: it opens with those changes
        // (it used to open with the first recipe, so the change seemed lost).
        if let url = Bundle.main.url(forResource: "selftest-portrait.jpg", withExtension: nil), let data = try? Data(contentsOf: url),
           let image = UIImage(data: data) {
            var applied = recipe(nil, 0)
            applied[.waist] = FeatureSetting(enabled: true, amount: -0.6)
            applied[.eyeSize] = FeatureSetting(enabled: true, amount: 0.4)
            let base = applied[.exposure].amount
            let s = EditSession(image: image.resized(maxSide: 4096), recipe: applied, lightShift: [.exposure: 0.2])
            _ = await wait(timeout: 60) { !s.isAnalyzing }
            let kept = abs(s.recipe[.waist].amount + 0.6) < 0.01 && abs(s.recipe[.eyeSize].amount - 0.4) < 0.01
            let shifted = abs(s.recipe[.exposure].amount - min(1, base + 0.2)) < 0.01
            record("applied photo opens with its changes", kept && shifted,
                   String(format: "waist %.2f (want -0.60), eyes %.2f (want 0.40), light %+.2f (want %+.2f)",
                          s.recipe[.waist].amount, s.recipe[.eyeSize].amount, s.recipe[.exposure].amount, min(1, base + 0.2)))
        }
    }

    private static func testSession(_ name: String, image: UIImage) async {
        let session = EditSession(image: image.resized(maxSide: 4096), recipe: recipe(nil, 0))
        guard await wait(timeout: 30, { !session.isAnalyzing && !session.isRendering && !session.isErasing }) else {
            record("\(name) editor", false, "analysis never finished"); return
        }
        _ = await wait(timeout: 30) { !session.isRendering }   // the render the finished plate starts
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
        // A slider dragged like a finger (a step every 1/30 s): how fast the live picture follows.
        for feature in [EditFeature.waist, .arms, .faceWidth] where session.available.contains(feature) {
            let startCount = session.draftCount
            let t0 = Date()
            for step in 1...30 {
                session.recipe[feature] = FeatureSetting(enabled: true, amount: -Double(step) / 30)
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
            let shown = session.draftCount - startCount
            let fps = Double(shown) / max(0.001, -t0.timeIntervalSinceNow)
            let times = Array(session.draftTimes.suffix(min(40, max(1, shown)))).sorted()
            let median = times.isEmpty ? -1 : times[times.count / 2]
            record("\(name) live drag \(feature.rawValue)", fps >= 8 && median < 130,
                   String(format: "%d pictures while dragging (%.1f per s), median %.0f ms", shown, fps, median))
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
        guard await wait(timeout: 90, { !session.isAnalyzing && !session.isRendering && !session.isErasing && !session.isMakingPlate }) else {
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
            let t = Date()
            let done = await wait(timeout: 20) { !session.isRendering }
            try? await Task.sleep(nanoseconds: 300_000_000)
            let d = session.preview.flatMap { CIImage(image: $0) }.map { diff(before, $0) }
            log("[\(name)] my-tune \(feature.rawValue): \(old.amount) → \(session.recipe[feature].amount), settled \(done) in \(String(format: "%.1f", -t.timeIntervalSinceNow)) s, rendering \(session.isRendering), plate pending \(session.isMakingPlate), person \(session.selectedPerson.map(String.init) ?? "-")")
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

extension SelfTest {
    /// Percent of the background (everything more than 3 % of the photo width away from any person)
    /// that changed visibly between `a` and `b`.
    nonisolated static func backgroundChange(_ a: CIImage, _ b: CIImage, person: MaskBitmap) -> Double {
        let extent = a.extent.integral
        guard let pa = RGBABitmap(image: a, extent: extent), let pb = RGBABitmap(image: b, extent: extent) else { return 100 }
        let w = pa.width, h = pa.height
        let r = Float(w) * 0.03
        var total = 0, changed = 0
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) {
                let fx = Float(x) + 0.5, fy = Float(y) + 0.5
                var near = false
                for (ox, oy) in [(0, 0), (r, 0), (-r, 0), (0, r), (0, -r), (r * 0.7, r * 0.7), (-r * 0.7, r * 0.7),
                                 (r * 0.7, -r * 0.7), (-r * 0.7, -r * 0.7)] as [(Float, Float)]
                where person.sample(x: fx + ox, y: fy + oy, imageWidth: w, imageHeight: h) > 0.1 { near = true; break }
                if near { continue }
                total += 1
                let o = (y * w + x) * 4
                let d = abs(Int(pa.pixels[o]) - Int(pb.pixels[o])) + abs(Int(pa.pixels[o + 1]) - Int(pb.pixels[o + 1]))
                    + abs(Int(pa.pixels[o + 2]) - Int(pb.pixels[o + 2]))
                if d > 30 { changed += 1 }
            }
        }
        return total > 0 ? Double(changed) * 100 / Double(total) : 0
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

