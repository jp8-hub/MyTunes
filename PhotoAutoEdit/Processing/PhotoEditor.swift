import CoreImage
import CoreImage.CIFilterBuiltins
#if canImport(UIKit)
import UIKit
#endif

/// Applies an edit recipe to a photo. Everything runs on the phone with Core Image.
enum PhotoEditor {
    /// Straightening only happens for a clearly tilted horizon: between 1° and 10°.
    static let minimumTilt = 1.0 * .pi / 180
    static let maximumTilt = 10.0 * .pi / 180

    static let context = CIContext(options: [.cacheIntermediates: false])

    /// The AI fill (LaMa) when the model is in the app; the Mac harness turns it off to compare.
    nonisolated(unsafe) static var useNeuralFill = true

    /// Removes other people and brushed areas. Slow-ish, so the editor keeps the result
    /// and only redoes it when the erase choices change.
    static func erase(_ source: CIImage, analysis: PhotoAnalysis, removePeople: Bool,
                      strokes: [BrushStroke]) -> CIImage {
        var hole: CIImage?
        if removePeople, let others = analysis.otherPeopleMask {
            hole = others
            // The finer all-people mask catches arms, hair and feet the per-person masks miss,
            // except around the main person.
            if let people = analysis.personMask, let main = analysis.mainPersonMask {
                let grow = max(source.extent.width, source.extent.height) * 0.012
                let notMain = main.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: grow])
                    .applyingFilter("CIColorInvert").cropped(to: source.extent)
                let rest = people.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: notMain])
                hole = rest.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: others])
            }
        }
        if !strokes.isEmpty {
            let brushed = MaskPainter(size: analysis.size).strokes(strokes)
            hole = hole.map { brushed.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? brushed
        }
        guard let hole else { return source }
        // Brushed areas may cover anyone; automatic removal never touches the main person.
        // Either way, the fill is never copied from people.
        let protect = strokes.isEmpty ? analysis.mainPersonMask : nil
        if useNeuralFill, let filled = NeuralInpainter.fill(source, hole: hole.cropped(to: source.extent), protect: protect) {
            return restoreTexture(filled, source: source, hole: hole.cropped(to: source.extent), protect: protect,
                                  avoid: analysis.personMask)
        }
        return Inpainter.fill(source, hole: hole.cropped(to: source.extent), protect: protect, avoid: analysis.personMask)
    }

    /// The AI fill rebuilds shapes and patterns (bricks, tiles, fences) well, but on fine random
    /// texture (grass, gravel, carpet, sand) it comes out as a smooth, blurry patch. When the fill
    /// has clearly less fine detail than the area around it, the fine grain of real texture copied
    /// from around the hole is laid over it, so the spot doesn't show.
    static func restoreTexture(_ filled: CIImage, source: CIImage, hole: CIImage, protect: CIImage?, avoid: CIImage?) -> CIImage {
        let extent = source.extent
        let maxSide = max(extent.width, extent.height)
        // The AI fill grows the hole a little; follow it.
        let region = hole.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(3, maxSide * 0.007) + 2])
            .cropped(to: extent)
        let around = region.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(8, maxSide * 0.03)])
            .cropped(to: extent)
        let ring = around.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: region.applyingFilter("CIColorInvert")]).cropped(to: extent)
        // Fine texture: what a blur of about a grass blade's width takes away.
        let sigma = Double(max(2, maxSide / 600))
        func blurred(_ image: CIImage) -> CIImage { image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent) }
        func detail(_ image: CIImage) -> CIImage {
            image.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: blurred(image)]).cropped(to: extent)
        }
        func mean(_ image: CIImage) -> Float {
            var pixel = [Float](repeating: 0, count: 4)
            let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: extent)])
            context.render(average, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: nil)
            return (pixel[0] + pixel[1] + pixel[2]) / 3
        }
        func energy(_ image: CIImage, in mask: CIImage) -> Float {
            let area = mean(mask)
            guard area > 0.0001 else { return 0 }
            return mean(detail(image).applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: mask])) / area
        }
        func scaled(_ image: CIImage, _ k: CGFloat) -> CIImage {
            image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
        }
        func add(_ a: CIImage, _ b: CIImage) -> CIImage {
            a.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: b])
        }
        let surroundings = energy(source, in: ring)
        let fill = energy(filled, in: region)
        // Random texture (grass, gravel, sand, carpet) around a hole that isn't huge: copying real
        // patches from nearby looks best. Straight lines and patterns (bricks, tiles, kerbs, fences):
        // the AI fill, which continues them.
        let (coherence, holeShare) = structure(of: source, ring: ring, hole: region)
        if surroundings > 0.006, fill < surroundings * 0.85, coherence < 0.3, holeShare < 0.1 {
            Diag.log(String(format: "Erase: random texture around (lines %.2f, hole %.1f%%): copying real texture", coherence, holeShare * 100))
            return Inpainter.fill(source, hole: hole, protect: protect, avoid: avoid)
        }
        if coherence >= 0.3 {
            Diag.log(String(format: "Erase: lines or pattern around (%.2f): AI fill kept", coherence))
            return filled
        }
        guard surroundings > 0.006, fill < surroundings * 0.8 else {
            Diag.log(String(format: "Erase: AI fill detail %.3f vs around %.3f, kept as is", fill, surroundings))
            return filled
        }
        // How much of the AI's own (too smooth) detail to swap for real texture.
        let swap = CGFloat(min(1, max(0, 2 * (1 - fill / surroundings))))
        let copied = Inpainter.fill(source, hole: hole, protect: protect, avoid: avoid)
        // AI fill + swap × (texture of the copy − texture of the AI fill): the AI keeps the colours and
        // shapes, the copy brings the grain.
        let textured = add(add(add(filled, scaled(copied, swap)), scaled(blurred(copied), -swap)),
                           add(scaled(filled, -swap), scaled(blurred(filled), swap)))
            .applyingFilter("CIColorClamp").cropped(to: extent)
        let missing = swap
        let soft = region.applyingGaussianBlur(sigma: 2).cropped(to: extent)
        Diag.log(String(format: "Erase: AI fill detail %.3f vs around %.3f, added real texture %.0f%%", fill, surroundings, missing * 100))
        return textured.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: filled, kCIInputMaskImageKey: soft]).cropped(to: extent)
    }

    /// How much the surroundings of a hole run in one direction (0 = every direction, like grass;
    /// 1 = all parallel lines, like bricks or a kerb), and how much of the photo the hole covers.
    static func structure(of source: CIImage, ring: CIImage, hole: CIImage) -> (Double, Double) {
        let extent = source.extent
        let scale = min(1, 400 / max(extent.width, extent.height))
        let small = CGRect(x: 0, y: 0, width: (extent.width * scale).rounded(), height: (extent.height * scale).rounded())
        func shrink(_ image: CIImage) -> CIImage {
            image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY).scaledBy(x: scale, y: scale))
                .cropped(to: small)
        }
        let grey = shrink(source.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0]))
        guard let g = GrayBitmap(grey, extent: small), let r = GrayBitmap(shrink(ring), extent: small),
              let h = GrayBitmap(shrink(hole), extent: small) else { return (1, 1) }
        var j11 = 0.0, j22 = 0.0, j12 = 0.0, inHole = 0, axis = 0.0
        let w = g.width
        for y in 1..<(g.height - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                if h.pixels[i] > 127 { inHole += 1 }
                guard r.pixels[i] > 127 else { continue }
                func p(_ dx: Int, _ dy: Int) -> Double { Double(g.pixels[i + dy * w + dx]) }
                let gx = (p(1, -1) + 2 * p(1, 0) + p(1, 1)) - (p(-1, -1) + 2 * p(-1, 0) + p(-1, 1))
                let gy = (p(-1, 1) + 2 * p(0, 1) + p(1, 1)) - (p(-1, -1) + 2 * p(0, -1) + p(1, -1))
                j11 += gx * gx; j22 += gy * gy; j12 += gx * gy
                // Edges running straight across or up (walls, tiles, kerbs, bricks, fences).
                let ax = abs(gx), ay = abs(gy)
                if max(ax, ay) > 0, min(ax, ay) < max(ax, ay) * 0.18 { axis += gx * gx + gy * gy }
            }
        }
        let total = j11 + j22
        let coherence = total > 0 ? ((j11 - j22) * (j11 - j22) + 4 * j12 * j12).squareRoot() / total : 1
        // Random texture puts about a fifth of its edges near straight across/up; a grid far more.
        let lines = max(coherence, total > 0 ? (axis / total - 0.2) / 0.4 : 1)
        return (lines, Double(inHole) / Double(max(1, g.width * g.height)))
    }

    /// Applies every edit except erasing (see `erase`).
    static func render(_ source: CIImage, analysis: PhotoAnalysis, recipe: EditRecipe,
                       smoothStrokes: [BrushStroke] = []) -> CIImage {
        let extent = source.extent
        var image = source

        // 0. The smoothing brush: the same texture-keeping smoothing as "Smooth skin", only where painted.
        if smoothStrokes.contains(where: { !$0.isEraser }) {
            let scale = analysis.faces.map(\.bounds.width).max() ?? max(extent.width, extent.height) * 0.15
            let mask = MaskPainter(size: analysis.size).strokes(smoothStrokes).scaled(to: extent.size)
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .clampedToExtent().applyingGaussianBlur(sigma: Double(max(1, scale * 0.012))).cropped(to: extent)
            image = smoothSkin(image, mask: mask, faceWidth: scale, strength: 1)
        }

        // 1. Face colour and skin.
        if recipe.isGroupEnabled(.face) {
            for face in analysis.faces {
                image = applyFace(face, to: image, recipe: recipe, size: analysis.size)
            }
        }

        // 2. Background blur, keeping people sharp.
        let blur = recipe.amount(.blurBackground)
        if blur > 0, let people = analysis.personMask {
            let blurred = image.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(max(extent.width, extent.height)) * 0.01 * blur)
                .cropped(to: extent)
            image = image.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: blurred,
                kCIInputMaskImageKey: people
            ])
        }

        // 3. Shape: real liquify moves on the face and body outline.
        let plan = Reshaper.plan(for: analysis, recipe: recipe)
        image = Warper.apply(plan, to: image.cropped(to: extent))

        // 4. Lighting and colour of the whole picture.
        image = applyLighting(to: image, recipe: recipe)

        // 5. Straighten a clearly tilted horizon (this crops the edges a little).
        if recipe.isActive(.straighten), let angle = analysis.horizonAngle,
           abs(angle) > minimumTilt, abs(angle) < maximumTilt {
            image = image.applyingFilter("CIStraightenFilter", parameters: [kCIInputAngleKey: -angle])
                .cropped(to: extent)
        }
        return image.cropped(to: extent)
    }

    // MARK: Face

    private static func applyFace(_ face: FaceInfo, to input: CIImage, recipe: EditRecipe, size: CGSize) -> CIImage {
        var image = input
        let extent = input.extent
        let faceWidth = face.bounds.width
        let painter = MaskPainter(size: size)
        let eyeBoxes = [face.leftEye.boundingBox, face.rightEye.boundingBox].filter { $0.width > 0 }

        let smooth = recipe.amount(.smoothSkin)
        if smooth > 0 {
            let skin = painter.mask(
                [.ellipse(face.bounds.grown(by: 1.1))],
                cutouts: eyeBoxes.map { .ellipse($0.grown(by: 1.8)) } + [.polygon(face.outerLips)],
                feather: faceWidth * 0.04)
            image = smoothSkin(image, mask: skin, faceWidth: faceWidth, strength: smooth)
        }

        let eyes = recipe.amount(.brightenEyes)
        if eyes > 0, !eyeBoxes.isEmpty {
            let mask = painter.mask(eyeBoxes.map { .ellipse($0.grown(by: 1.3)) }, feather: faceWidth * 0.015)
            let bright = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.7 * eyes])
                .applyingFilter("CIVibrance", parameters: ["inputAmount": 0.4 * eyes])
            image = blend(bright, over: image, mask: mask, strength: 1)
        }

        let teeth = recipe.amount(.whitenTeeth)
        if teeth > 0, face.innerLips.count > 2 {
            let mask = painter.mask([.polygon(face.innerLips)], feather: faceWidth * 0.01)
            let white = image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1 - 0.7 * teeth,
                kCIInputBrightnessKey: 0.07 * teeth,
                kCIInputContrastKey: 1.0
            ])
            image = blend(white, over: image, mask: mask, strength: 1)
        }

        let lipColour = recipe.amount(.lipColour)
        if lipColour > 0, face.outerLips.count > 2 {
            let shade = LipShade(rawValue: recipe[.lipColour].option ?? 0) ?? .rose
            let mask = painter.mask([.polygon(face.outerLips)], cutouts: [.polygon(face.innerLips)],
                                    feather: faceWidth * 0.008)
            let colour = CIColor(red: shade.rgb.red, green: shade.rgb.green, blue: shade.rgb.blue)
            // Tints the lips while keeping their own light and shadow.
            let tinted = image.applyingFilter("CIColorMonochrome", parameters: [
                kCIInputColorKey: colour,
                kCIInputIntensityKey: 1.0
            ])
            image = blend(tinted, over: image, mask: mask, strength: 0.75 * lipColour)
        }

        return image
    }

    /// Evens out blotches, pores and fine lines inside `mask` but keeps real edges (nose, brows,
    /// jaw): only areas where the blurred skin is close to the original get smoothed.
    static func smoothSkin(_ input: CIImage, mask skin: CIImage, faceWidth: CGFloat, strength smooth: Double) -> CIImage {
        let extent = input.extent
        var image = input
        let clamped = image.clampedToExtent()
        let even = clamped.applyingGaussianBlur(sigma: max(1.6, Double(faceWidth) * 0.012)).cropped(to: extent)
        let flatAreas = image.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: even])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 3, y: 3, z: 3, w: 0),
                "inputGVector": CIVector(x: 3, y: 3, z: 3, w: 0),
                "inputBVector": CIVector(x: 3, y: 3, z: 3, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ])
            .applyingFilter("CIColorClamp")
            .applyingFilter("CIColorInvert")
            .applyingGaussianBlur(sigma: Double(max(1, faceWidth * 0.004)))
            .cropped(to: extent)
        let skinMask = skin.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: flatAreas])
            .cropped(to: extent)
        image = blend(even, over: image, mask: skinMask, strength: smooth)
        // A touch of the original grain on top, so it doesn't look plastic.
        let grain = image.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.4 * smooth])
        return blend(grain, over: image, mask: skinMask, strength: 1)
    }

    // MARK: Lighting

    static func applyLighting(to input: CIImage, recipe: EditRecipe) -> CIImage {
        var image = input
        let exposure = recipe.amount(.exposure)
        if exposure != 0 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
        }
        let warmth = recipe.amount(.warmth)
        if warmth != 0 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1 + 0.1 * warmth, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1 + 0.02 * warmth, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1 - 0.1 * warmth, w: 0)
            ])
        }
        let contrast = recipe.amount(.contrast)
        let saturation = recipe.amount(.saturation)
        if contrast != 0 || saturation != 0 {
            // Contrast pivots around mid grey as the eye sees it. Core Image works in linear
            // light, where 0.5 is a light grey, so more contrast would darken most photos.
            image = image.applyingFilter("CILinearToSRGBToneCurve")
                .applyingFilter("CIColorControls", parameters: [
                    kCIInputContrastKey: 1 + 0.35 * contrast,
                    kCIInputSaturationKey: 1 + 0.6 * saturation,
                    kCIInputBrightnessKey: 0.0
                ])
                .applyingFilter("CISRGBToneCurveToLinear")
        }
        return image.cropped(to: input.extent)
    }

    // MARK: Helpers

    /// Shows `top` where the mask is white, scaled by `strength` (0...1).
    static func blend(_ top: CIImage, over bottom: CIImage, mask: CIImage, strength: Double) -> CIImage {
        let k = CGFloat(min(max(strength, 0), 1))
        let scaledMask = mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0)
        ])
        return top.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: bottom,
            kCIInputMaskImageKey: scaledMask
        ]).cropped(to: bottom.extent)
    }

    #if canImport(UIKit)
    static func makeUIImage(_ image: CIImage) -> UIImage? {
        guard let cg = context.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
    #endif
}
