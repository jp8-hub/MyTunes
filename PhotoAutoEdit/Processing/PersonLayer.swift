import CoreImage
import Foundation

/// Shape edits on the person only, like a separate layer: the person (cut out with their outline)
/// is reshaped, the background is never moved, and what a slimmer arm, waist or leg uncovers is
/// filled from a "clean plate": the photo with the person removed (AI fill, done once per photo).
/// Every background pixel the person didn't cover stays exactly as it was.
enum PersonLayer {
    /// Where the person is after the last move (for the checks: that's person, not background).
    nonisolated(unsafe) static var lastMovedMask: CIImage?

    /// The photo with the edited people removed: the background behind them, filled.
    static func cleanPlate(_ source: CIImage, analysis: PhotoAnalysis, neural: Bool = PhotoEditor.useNeuralFill) -> CIImage? {
        guard let mask = analysis.personBitmap?.ciImage else { return nil }
        let extent = source.extent
        let side = max(extent.width, extent.height)
        // A little wider than the outline, so no edge of the person is left in the plate.
        let hole = mask.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.008)])
            .cropped(to: extent)
        if neural, let filled = NeuralInpainter.fill(source, hole: hole, protect: nil) {
            return render(filled, extent: extent)
        }
        return render(Inpainter.fill(source, hole: hole, protect: nil, avoid: nil), extent: extent)
    }

    private static func render(_ image: CIImage, extent: CGRect) -> CIImage? {
        guard let cg = PhotoEditor.context.createCGImage(image, from: extent, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    /// The person moved by `plan`, laid over the untouched background; uncovered parts from `plate`.
    static func apply(_ plan: WarpPlan, to image: CIImage, plate: CIImage, mask bitmap: MaskBitmap) -> CIImage {
        guard !plan.isEmpty else { return image }
        let extent = image.extent
        var free = plan
        free.mask = nil   // the layer moves freely: the background isn't in it
        // Faint traces of an outline (a soft edge, or one pulled along by a move) are not person.
        func firm(_ m: CIImage) -> CIImage {
            // Opaque where the outline says "probably person" (from about 0.25), so a thin, faint arm
            // never turns see-through over the filled background.
            m.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 3.2, y: 0, z: 0, w: 0),
                                                           "inputGVector": CIVector(x: 0, y: 3.2, z: 0, w: 0),
                                                           "inputBVector": CIVector(x: 0, y: 0, z: 3.2, w: 0),
                                                           "inputBiasVector": CIVector(x: -0.75, y: -0.75, z: -0.75, w: 0)])
                .applyingFilter("CIColorClamp").cropped(to: extent)
        }
        let mask = firm(bitmap.ciImage.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)).cropped(to: extent))
        let solid = mask.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                                       "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            .cropped(to: extent)
        let movedPerson = Warper.applyUnchecked(free, to: image)
        // The person can only end up near where they were (a fuller arm grows a little): stray
        // outline noise dragged along by a move (at the photo's edge, say) never counts as person.
        let side0 = max(extent.width, extent.height)
        let nearby = mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side0 * 0.03)]).cropped(to: extent)
        let movedMask = firm(Warper.applyUnchecked(free, to: solid))
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: nearby]).cropped(to: extent)
        lastMovedMask = movedMask
        // Uncovered: was the person, isn't any more (a touch wider, for the soft edge of hair and outline).
        let side = max(extent.width, extent.height)
        let gone = movedMask.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: mask])   // mask − movedMask
            .applyingFilter("CIColorClamp")
            // Tiny differences (8-bit rounding of the soft outline) are not uncovered background.
            .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 1.25, y: 0, z: 0, w: 0),
                                                          "inputGVector": CIVector(x: 0, y: 1.25, z: 0, w: 0),
                                                          "inputBVector": CIVector(x: 0, y: 0, z: 1.25, w: 0),
                                                          "inputBiasVector": CIVector(x: -0.08, y: -0.08, z: -0.08, w: 0)])
            .applyingFilter("CIColorClamp")
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.004)])
            .applyingGaussianBlur(sigma: Double(max(1, side * 0.002)))
            .cropped(to: extent)
        let background = plate.cropped(to: extent)
            .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: gone])
        let layered = movedPerson.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background,
                                                                                 kCIInputMaskImageKey: movedMask])
            .cropped(to: extent)
        // Nothing can change beyond where the moves reach: there the photo stays exactly as it was.
        var reach = CGRect.null
        for op in plan.ops { reach = reach.union(op.bounds) }
        guard plan.legs == nil, !reach.isNull else { return layered }
        let area = reach.offsetBy(dx: extent.minX, dy: extent.minY).insetBy(dx: -side * 0.01, dy: -side * 0.01).intersection(extent)
        return layered.cropped(to: area).composited(over: image).cropped(to: extent)
    }
}
