import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Applies a user's MyTune to a photo in one go, without the editor: used for editing
/// several photos at once. Does exactly what opening the photo in the editor does.
enum AutoEditor {
    struct Result {
        var image: CIImage
        var recipe: EditRecipe
    }

    /// `focusCentres`: where the chosen people are (0...1, bottom-left). Nil: the main person.
    /// Empty: nobody in this photo gets face or body edits.
    /// `lightShift`: a change the user made by hand on another photo of a batch, added to the
    /// light sliders after they are matched to this photo (so the photo keeps its own exposure).
    static func edit(_ cgImage: CGImage, recipe: EditRecipe, focusCentres: [CGPoint]? = nil,
                     lightShift: [EditFeature: Double] = [:]) -> Result {
        let source = CIImage(cgImage: cgImage)
        // Exactly as the editor does it: everything is found on a 1600 px copy (the same people, the
        // same waist, the same clean background), then the full-size photo is rendered from that.
        let k = min(1, 1600 / max(source.extent.width, source.extent.height))
        var preview = source
        if k < 1 {
            preview = source.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            preview = preview.cropped(to: preview.extent.integral)
        }
        guard let previewCG = PhotoEditor.context.createCGImage(preview, from: preview.extent) else {
            return Result(image: source, recipe: recipe)
        }
        preview = CIImage(cgImage: previewCG)
        let analysis = PhotoAnalysis.analyze(previewCG).focused(onCentres: focusCentres)
        var recipe = recipe
        if let target = recipe.lookTarget, recipe.isTuneOn(.background) {
            recipe = LookMatcher.match(preview, recipe: recipe, target: target)
        }
        for (feature, shift) in lightShift {
            recipe[feature] = FeatureSetting(enabled: true, amount: min(1, max(-1, recipe[feature].amount + shift)), option: recipe[feature].option)
        }
        var photo = source
        var erasedPreview = preview
        if recipe.isActive(.removePeople) {
            erasedPreview = PhotoEditor.erase(preview, analysis: analysis, removePeople: true, strokes: [])
            photo = PhotoEditor.upscaledErase(original: source, preview: preview, erased: erasedPreview)
        }
        // The person as their own layer: only computed when there are shape edits for them.
        let plate = Reshaper.plan(for: analysis, recipe: recipe).isEmpty ? nil : PersonLayer.cleanPlate(erasedPreview, analysis: analysis)
        let full = analysis.scaled(by: source.extent.width / max(preview.extent.width, 1))
        // The quality check for the slimming on the 1600 px copy, as the editor's preview does it;
        // the full-size photo then gets exactly that (and is many times faster).
        var ease: PersonLayer.Ease?
        if plate != nil {
            PersonLayer.lastEase = 1
            _ = PhotoEditor.render(erasedPreview, analysis: analysis, recipe: recipe, cleanPlate: plate)
            ease = PersonLayer.lastSides
        }
        let image = PersonLayer.withEase(ease) { PhotoEditor.render(photo, analysis: full, recipe: recipe, cleanPlate: plate) }
        return Result(image: image, recipe: recipe)
    }

    /// Writes the image as a JPEG file.
    @discardableResult
    static func writeJPEG(_ image: CIImage, to url: URL, quality: Double = 0.92) -> Bool {
        guard let cg = PhotoEditor.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }
}
