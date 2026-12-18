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

    static func edit(_ cgImage: CGImage, recipe: EditRecipe) -> Result {
        let source = CIImage(cgImage: cgImage)
        var analysis = PhotoAnalysis.analyze(cgImage)
        // Several people: the edits are for the main one (biggest, nearest the middle).
        if analysis.people.count > 1, let main = analysis.mainIndex { analysis = analysis.focused(on: main) }
        var recipe = recipe
        if let target = recipe.lookTarget, recipe.isGroupEnabled(.background) {
            recipe = LookMatcher.match(source, recipe: recipe, target: target)
        }
        let erased = PhotoEditor.erase(source, analysis: analysis,
                                       removePeople: recipe.isActive(.removePeople), strokes: [])
        return Result(image: PhotoEditor.render(erased, analysis: analysis, recipe: recipe), recipe: recipe)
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
