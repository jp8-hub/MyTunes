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
        // Behind a reshape only a thin strip along the outline ever shows. Patches of the real
        // background (copied, never painted) keep that strip as sharp as the photo; the AI fill
        // works on a smaller copy of the whole person and came out visibly softer there (measured:
        // sharpness 0.3–0.8 of the background against 0.6–1.4). So the patch fill, also in the app.
        _ = neural
        return render(Inpainter.fill(source, hole: hole, protect: nil, avoid: nil), extent: extent)
    }

    /// The copied patches come from elsewhere in the photo, often a little lighter or darker than the
    /// background right next to the person: a slimmer outline then showed a pale (or dark) strip
    /// along the old outline. Inside `area` (the uncovered strip) the fill's brightness and colour are
    /// pulled to the real background that stays visible right beside it (`around`), smoothly, so
    /// the copied texture stays as it is and the strip has no seam.
    static func matching(_ plate: CIImage, to photo: CIImage, area: CIImage, around: CIImage) -> CIImage {
        let extent = photo.extent
        let side = max(extent.width, extent.height)
        let sigma = Double(max(2, side * 0.005))
        func times(_ a: CIImage, _ m: CIImage) -> CIImage {
            a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]).cropped(to: extent)
        }
        // Worked out on a small copy (smooth by nature, no seams between render tiles), then scaled up.
        let k = min(1, 640 / side)
        func soft(_ a: CIImage) -> CIImage {
            let small = a.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: sigma * Double(k)).cropped(to: small.extent)
            return blurred.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .cropped(to: extent)
        }
        let outside = soft(times(photo, around)), outsideWeight = soft(around)
        let inside = soft(times(plate, area)), insideWeight = soft(area)
        guard let kernel = matchKernel,
              let fixed = kernel.apply(extent: extent, arguments: [plate, outside, outsideWeight, inside, insideWeight, area]) else { return plate }
        return fixed
    }

    private static let matchKernel = CIColorKernel(source: """
        kernel vec4 matchFill(__sample plate, __sample a, __sample ra, __sample p, __sample rp, __sample h) {
            vec3 around = a.rgb / max(ra.r, 0.001);
            vec3 fill = p.rgb / max(rp.r, 0.001);
            float w = clamp(ra.r * 5.0, 0.0, 1.0) * clamp(rp.r * 5.0, 0.0, 1.0) + 0.0 * h.r;
            return vec4(max(plate.rgb + w * (around - fill), vec3(0.0)), plate.a);
        }
        """)

    private static func render(_ image: CIImage, extent: CGRect) -> CIImage? {
        guard let cg = PhotoEditor.context.createCGImage(image, from: extent, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    /// The person moved by `plan`, laid over the untouched background; uncovered parts from `plate`.
    static func apply(_ plan: WarpPlan, to image: CIImage, plate: CIImage, mask bitmap: MaskBitmap, others: CIImage? = nil) -> CIImage {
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
            // Only where the person really was (and their soft edge): real background next to the
            // uncovered strip stays the photo's own, never the filled plate (that looked blurred).
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey:
                mask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0012)]).cropped(to: extent)])
            .cropped(to: extent)
        // The real background that stays visible right beside the uncovered strip (never the person).
        let personNow = mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: movedMask])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side * 0.0015)])
            .cropped(to: extent)
        let ring = gone.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey:
                gone.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.006)]).cropped(to: extent)])
            .applyingFilter("CIColorClamp").cropped(to: extent)   // wider − strip
        let beside = personNow.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: ring])
            .applyingFilter("CIColorClamp").cropped(to: extent)   // ring − person
        let matched = matching(plate.cropped(to: extent), to: image, area: gone, around: beside)
        let background = matched.cropped(to: extent)
            .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: gone])
        // Narrow gaps between two parts of the person (an armpit, an arm resting on the body): what
        // shows there is mostly the person, never real background, so it comes from the moved photo
        // itself instead of the AI-filled background (which painted a background-coloured patch
        // into the armpit). A closing of the moved outline finds those gaps.
        let gapRadius = max(2, side * 0.01)
        let closed = movedMask.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: gapRadius])
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: gapRadius])
            .cropped(to: extent)
        // Never someone else: an arm around the user, or a friend standing close, stays exactly as it was.
        // Only where the person was before (an armpit they leave): a real slit of background
        // between arm and body stays background and never moves.
        var gaps = closed.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: mask]).cropped(to: extent)
        if let others {
            let sized = others.transformed(by: CGAffineTransform(translationX: -others.extent.minX, y: -others.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: extent.width / max(others.extent.width, 1), y: extent.height / max(others.extent.height, 1)))
            let away = sized.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(2, side * 0.004)])
                .applyingFilter("CIColorInvert").cropped(to: extent)
            gaps = gaps.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: away]).cropped(to: extent)
        }
        let keep = gaps.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: movedMask]).cropped(to: extent)
        let layered = movedPerson.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background,
                                                                                 kCIInputMaskImageKey: keep])
            .cropped(to: extent)
        // Nothing can change beyond where the moves reach: there the photo stays exactly as it was.
        var reach = CGRect.null
        for op in plan.ops { reach = reach.union(op.bounds) }
        guard plan.legs == nil, !reach.isNull else { return layered }
        let area = reach.offsetBy(dx: extent.minX, dy: extent.minY).insetBy(dx: -side * 0.01, dy: -side * 0.01).intersection(extent)
        return layered.cropped(to: area).composited(over: image).cropped(to: extent)
    }
}
