import CoreImage
import Foundation
import ImageIO

/// The learned tune in one step, from a photo file: for the "Edit with MyTune" Photos extension.
/// Memory-safe for any camera (48 MP included): the photo is read straight at its working size
/// (never decoded in full), the analysis runs on a small copy, and there is no AI erasing.
/// Face and body edits go to the user only (recognized from their saved face numbers); when the
/// user isn't recognized, only light and colour are applied, unless `editMainPerson` is set.
enum OneStep {
    struct Result {
        var image: CGImage
        var recipe: EditRecipe
        /// The user was found in the photo.
        var recognized: Bool
        /// There is someone in the photo at all.
        var hasPeople: Bool
        /// What was found (for the people who are edited), on `preview`.
        var analysis: PhotoAnalysis
        /// The unedited photo, small (at most 1600 px).
        var preview: CGImage
        /// Several people and none surely the user: only light and colour were tuned. The faces
        /// (0…1, top-left origin) are offered to tap: "this is me".
        var needsPick: Bool = false
        var faceBoxes: [CGRect] = []
    }

    /// The photo, upright, at most `maxSide` pixels long.
    static func load(_ url: URL, maxSide: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxSide),
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func edit(_ url: URL, recipe: EditRecipe, mine: [FaceSignature], notMine: [FaceSignature],
                     editMainPerson: Bool, pickFace: Int? = nil, maxSide: CGFloat = 4096, analysisSide: CGFloat = 1600) -> Result? {
        autoreleasepool { () -> Result? in
            guard let photo = load(url, maxSide: maxSide) else { return nil }
            let full = CIImage(cgImage: photo)
            // The analysis and the recognition on a small copy.
            let small = min(1, analysisSide / max(full.extent.width, full.extent.height))
            let previewImage = full.transformed(by: CGAffineTransform(scaleX: small, y: small))
            guard let preview = PhotoEditor.context.createCGImage(previewImage, from: previewImage.extent.integral) else { return nil }
            var analysis = PhotoAnalysis.analyze(preview)
            let faces = analysis.faces.compactMap { face -> (FaceInfo, FaceSignature)? in
                let mask = analysis.personIndex(of: face).map { analysis.people[$0].mask } ?? analysis.personBitmap
                return FacePrints.signature(of: face, in: preview, mask: mask).map { (face, $0) }
            }
            let votes = FaceMatch.me(faces.map { FaceMatch.Face(photo: 0, signature: $0.1) }, mine: mine, notMine: notMine)
            let me = faces.indices.first { votes[$0] == .sure }
            if Bundle.main.bundleIdentifier?.hasSuffix(".edit") == true || Bundle.main.bundleIdentifier?.hasSuffix(".share") == true {
                // Numbers only: how many faces, saved prints, and how close the nearest one is.
                let nearest = faces.map { f in mine.map { f.1.distance(to: $0) }.min() ?? -1 }
                SharedStore.trace("match: faces \(faces.count) of \(analysis.faces.count), saved prints \(mine.count)/\(notMine.count), nearest " +
                                  nearest.map { String(format: "%.3f", $0) }.joined(separator: " ") + ", votes " + votes.map { "\($0)" }.joined(separator: " "))
            }
            let hasPeople = !analysis.faces.isEmpty || !analysis.bodies.isEmpty
            let size = CGSize(width: preview.width, height: preview.height)
            let boxes = faces.map { f in
                CGRect(x: f.0.bounds.minX / size.width, y: 1 - f.0.bounds.maxY / size.height,
                       width: f.0.bounds.width / size.width, height: f.0.bounds.height / size.height)
            }
            var needsPick = false
            // Whose face and body get the tune: the face the user tapped, else the user surely
            // recognized, else the one face in the photo (a photo with one person that the user chose
            // to tune is theirs: face prints can miss in side light, with sunglasses or a small face,
            // and then the photo used to come out unchanged), else the main person if asked.
            // Several faces and none surely the user: nobody, until the user taps who.
            let chosen: Int? = pickFace.flatMap { faces.indices.contains($0) ? $0 : nil }
                ?? me ?? (faces.count == 1 ? 0 : nil)
            if let chosen, let person = analysis.personIndex(of: faces[chosen].0) {
                if analysis.people.count > 1 { analysis = analysis.focused(on: person) }
            } else if chosen == nil && !editMainPerson && faces.count > 1 {
                analysis = analysis.focused(onPeople: [])
                needsPick = true
            } else if analysis.people.count > 1, let main = analysis.mainIndex {
                analysis = analysis.focused(on: main)
            }
            var tuned = recipe
            tuned[.removePeople] = FeatureSetting(enabled: false, amount: tuned[.removePeople].amount)
            if let target = tuned.lookTarget, tuned.isTuneOn(.background) {
                tuned = LookMatcher.match(CIImage(cgImage: preview), recipe: tuned, target: target)
            }
            // The person as their own layer, the background filled behind them with the patch fill
            // (the AI fill needs more memory than the Photos app gives an extension).
            var plate: CIImage?
            if !Reshaper.plan(for: analysis, recipe: tuned).isEmpty {
                // (In the extension the AI model isn't there, so this is the patch fill.)
                plate = PersonLayer.cleanPlate(CIImage(cgImage: preview), analysis: analysis, neural: false)
            }
            // The slimming's quality check on the small copy, then the full photo with that decision.
            var ease: PersonLayer.Ease?
            if plate != nil {
                PersonLayer.lastEase = 1
                _ = PhotoEditor.render(CIImage(cgImage: preview), analysis: analysis, recipe: tuned, cleanPlate: plate)
                ease = PersonLayer.lastSides
            }
            let edited = PersonLayer.withEase(ease) {
                PhotoEditor.render(full, analysis: analysis.scaled(by: 1 / small), recipe: tuned, cleanPlate: plate)
            }
            guard let out = PhotoEditor.context.createCGImage(edited, from: full.extent, format: .RGBA8,
                                                              colorSpace: CGColorSpace(name: CGColorSpace.displayP3)) else { return nil }
            if Bundle.main.bundleIdentifier?.hasSuffix(".edit") == true || Bundle.main.bundleIdentifier?.hasSuffix(".share") == true {
                SharedStore.trace("match: tuned \(needsPick ? "nobody yet (pick)" : "one person"), people \(analysis.people.count)")
            }
            return Result(image: out, recipe: tuned, recognized: !needsPick && hasPeople, hasPeople: hasPeople, analysis: analysis,
                          preview: preview, needsPick: needsPick, faceBoxes: needsPick ? boxes : [])
        }
    }

    /// Writes a JPEG with the original file's date, place and camera details (upright).
    static func writeJPEG(_ image: CGImage, like original: URL?, to url: URL) -> Bool {
        let origin = original.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }.flatMap(PhotoOrigin.init(data:))
        var ci = CIImage(cgImage: image)
        if let properties = origin?.properties { ci = ci.settingProperties(properties) }
        do {
            try PhotoEditor.context.writeJPEGRepresentation(of: ci, to: url, colorSpace: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                                            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
            return true
        } catch {
            Diag.error("one step JPEG", error)
            return false
        }
    }
}
