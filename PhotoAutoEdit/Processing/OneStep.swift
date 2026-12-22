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
                     editMainPerson: Bool, maxSide: CGFloat = 4096, analysisSide: CGFloat = 1600) -> Result? {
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
            if let me, let person = analysis.personIndex(of: faces[me].0), analysis.people.count > 1 {
                analysis = analysis.focused(on: person)
            } else if me == nil && !editMainPerson && (analysis.people.count > 1 || faces.count > 1) {
                // Several people and none of them is surely the user: nobody's face or body is changed.
                // (One person alone in a photo the user chose to tune: that is them, so it gets the full tune.)
                analysis = analysis.focused(onPeople: [])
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
            let edited = PhotoEditor.render(full, analysis: analysis.scaled(by: 1 / small), recipe: tuned, cleanPlate: plate)
            guard let out = PhotoEditor.context.createCGImage(edited, from: full.extent, format: .RGBA8,
                                                              colorSpace: CGColorSpace(name: CGColorSpace.displayP3)) else { return nil }
            let alone = analysis.people.count <= 1 && faces.count <= 1
            return Result(image: out, recipe: tuned, recognized: me != nil || (alone && hasPeople), hasPeople: hasPeople, analysis: analysis, preview: preview)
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
