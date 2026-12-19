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
    static func edit(_ cgImage: CGImage, recipe: EditRecipe, focusCentres: [CGPoint]? = nil) -> Result {
        let source = CIImage(cgImage: cgImage)
        let analysis = PhotoAnalysis.analyze(cgImage).focused(onCentres: focusCentres)
        var recipe = recipe
        if let target = recipe.lookTarget, recipe.isTuneOn(.background) {
            recipe = LookMatcher.match(source, recipe: recipe, target: target)
        }
        let erased = PhotoEditor.erase(source, analysis: analysis,
                                       removePeople: recipe.isActive(.removePeople), strokes: [])
        // The person as their own layer: only computed when there are shape edits for them.
        let plate = Reshaper.plan(for: analysis, recipe: recipe).isEmpty ? nil : PersonLayer.cleanPlate(erased, analysis: analysis)
        return Result(image: PhotoEditor.render(erased, analysis: analysis, recipe: recipe, cleanPlate: plate), recipe: recipe)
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
