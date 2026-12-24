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

    /// Set while several photos are edited with the app in the background: iOS doesn't let apps use
    /// the graphics chip there, so the same filters run on the processor (slower, the same picture).
    nonisolated(unsafe) static var useCPU = ProcessInfo.processInfo.environment["CPUCI"] != nil
    private static let gpuContext = CIContext(options: [.cacheIntermediates: false])
    private static let cpuContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
    static var context: CIContext { useCPU ? cpuContext : gpuContext }

    /// The AI fill (LaMa) when the model is in the app; the Mac harness turns it off to compare.
    nonisolated(unsafe) static var useNeuralFill = true

    /// Removes other people and brushed areas. Slow-ish, so the editor keeps the result
    /// and only redoes it when the erase choices change.
    static func erase(_ source: CIImage, analysis: PhotoAnalysis, removePeople: Bool,
                      strokes: [BrushStroke]) -> CIImage {
        lastEraseLooksGood = true
        var hole: CIImage?
        if removePeople, let others = analysis.otherPeopleMask {
            // A little wider all round (hair, motion blur), and further down for the shadow on the
            // ground: a removed person must not leave a grey ghost of themselves behind.
            let side = max(source.extent.width, source.extent.height)
            let wider = others.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: side * 0.006])
            var shadowed = wider
            for k in [0.012, 0.024, 0.036] {
                shadowed = wider.transformed(by: CGAffineTransform(translationX: 0, y: -side * k))
                    .applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: shadowed])
            }
            hole = shadowed.cropped(to: source.extent)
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
            var brushed = MaskPainter(size: analysis.size).strokes(strokes)
            if let shadow = castShadow(of: brushed.cropped(to: source.extent), in: source) {
                brushed = shadow.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: brushed])
            }
            hole = hole.map { brushed.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? brushed
        }
        guard let hole else { return source }
        // Brushed areas may cover anyone; automatic removal never touches the main person.
        // Either way, the fill is never copied from people.
        let protect = strokes.isEmpty ? analysis.mainPersonMask : nil
        if useNeuralFill, var filled = NeuralInpainter.fill(source, hole: hole.cropped(to: source.extent), protect: protect) {
            let share = coverage(hole.cropped(to: source.extent))
            if share > 0.04 {
                // A big hole: the middle comes back as a soft grey shape. A second pass on the inner
                // part, with the first fill around it as context, rebuilds it from real surroundings.
                let side = max(source.extent.width, source.extent.height)
                let inner = hole.cropped(to: source.extent)
                    .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: side * 0.02])
                if coverage(inner) > 0.005, let again = NeuralInpainter.fill(filled, hole: inner.cropped(to: source.extent), protect: protect) {
                    filled = again
                }
            }
            let result = restoreTexture(filled, source: source, hole: hole.cropped(to: source.extent), protect: protect,
                                        avoid: analysis.personMask)
            judgeErase(result, source: source, hole: hole.cropped(to: source.extent), share: share)
            return result
        }
        return Inpainter.fill(source, hole: hole.cropped(to: source.extent), protect: protect, avoid: analysis.personMask)
    }

    /// The shadow a brushed-out thing casts next to it (on the floor, a wall): a darker patch touching
    /// the painted area, clearly darker than the ground a little further away. Nil when there is none,
    /// or when everything around is dark (then it's the ground itself, not a shadow).
    static func castShadow(of painted: CIImage, in source: CIImage) -> CIImage? {
        let extent = source.extent
        let side = max(extent.width, extent.height)
        let near = painted.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: side * 0.03]).cropped(to: extent)
        let far = painted.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: side * 0.06]).cropped(to: extent)
        func minus(_ a: CIImage, _ b: CIImage) -> CIImage {
            a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: b.applyingFilter("CIColorInvert")]).cropped(to: extent)
        }
        let band = minus(near, painted), ring = minus(far, near)
        let luma = source.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0), "inputGVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
            "inputBVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)]).cropped(to: extent)
        func mean(_ image: CIImage) -> Float {
            var pixel = [Float](repeating: 0, count: 4)
            let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: extent)])
            context.render(average, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return pixel[0]
        }
        let ringArea = mean(ring), bandArea = mean(band)
        guard ringArea > 0.00001, bandArea > 0.00001 else { return nil }
        let ground = mean(luma.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: ring])) / ringArea
        guard ground > 0.08 else { return nil }
        // Darker than 78 % of the ground around: shadow.
        let dark = luma.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": ground * 0.78])
            .applyingFilter("CIColorInvert").cropped(to: extent)
        var shadow = dark.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: band]).cropped(to: extent)
        // Specks away, small gaps closed.
        let speck = max(1, side * 0.003)
        shadow = shadow.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: speck])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: speck * 2]).cropped(to: extent)
        let share = mean(shadow) / bandArea
        // Hardly any (no shadow) or most of the band (dark ground, not a shadow): left alone.
        guard share > 0.06, share < 0.6 else { return nil }
        Diag.log(String(format: "Erase: shadow beside the painted area, %.0f%% of the band, taken too", share * 100))
        return shadow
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
        // Random texture (grass, gravel, carpet) around a small hole: the AI fill still decides what is
        // there (so the spot makes sense with its surroundings: light, shapes, edges running through),
        // and the grain of real patches from nearby replaces its too-smooth detail entirely.
        let randomTexture = surroundings > 0.006 && fill < surroundings * 0.85 && coherence < 0.3 && holeShare < 0.1
        if randomTexture {
            Diag.log(String(format: "Erase: random texture around (lines %.2f, hole %.1f%%): AI fill with real grain", coherence, holeShare * 100))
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
        let swap = randomTexture ? 1 : CGFloat(min(1, max(0, 2 * (1 - fill / surroundings))))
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
                       smoothStrokes: [BrushStroke] = [], pushes: [LiquifyPush] = [], cleanPlate: CIImage? = nil) -> CIImage {
        let extent = source.extent
        var image = source

        // 0. The smoothing brush: the same texture-keeping smoothing as "Smooth skin", only where painted.
        if smoothStrokes.contains(where: { !$0.isEraser }) {
            let scale = analysis.faces.map(\.bounds.width).max() ?? max(extent.width, extent.height) * 0.15
            let mask = MaskPainter(size: analysis.size).strokes(smoothStrokes).scaled(to: extent.size)
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                .clampedToExtent().applyingGaussianBlur(sigma: Double(max(1, scale * 0.012))).cropped(to: extent)
            image = brushSmooth(image, mask: mask, faceWidth: scale)
        }

        // 1. Face colour and skin.
        if recipe.isGroupEnabled(.face) || recipe.isGroupEnabled(.makeup) {
            for face in analysis.faces {
                image = applyFace(face, to: image, recipe: recipe, size: analysis.size)
            }
        }

        // 1b. Even armpits (skin tone only, before any shape move so it moves along).
        if recipe.isGroupEnabled(.body), recipe.amount(.evenArmpits) > 0 {
            let spots = analysis.armpits.map { spot -> ArmpitSpot in
                // The analysis may be of a smaller copy: spots in this image's pixels.
                let k = extent.width / max(analysis.size.width, 1)
                return ArmpitSpot(centre: CGPoint(x: spot.centre.x * k, y: spot.centre.y * k), radius: spot.radius * k, skin: spot.skin)
            }
            image = Armpits.apply(spots, to: image, amount: recipe.amount(.evenArmpits))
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
        // The finger liquify pushes join the shape moves (on the person only).
        let pushOps = pushes.filter { !$0.movesAnything }.compactMap { $0.op(size: analysis.size, mask: analysis.personBitmap) }
        // Reshape pushes move whatever lies under the finger (and only there): done last, on the whole picture.
        let freeOps = pushes.filter(\.movesAnything).compactMap { $0.op(size: analysis.size, mask: nil) }
        var plan = Reshaper.plan(for: analysis, recipe: recipe)
        plan.ops += pushOps
        if !plan.isEmpty, var plate = cleanPlate, plan.mask != nil {
            // The person as their own layer over the untouched background (see PersonLayer).
            // "Longer legs" moves the feet over the floor: it keeps its own checked method.
            var shapeRecipe = recipe, legRecipe = recipe
            shapeRecipe[.lengthenLegs] = FeatureSetting(enabled: true, amount: 0)
            for feature in EditFeature.allCases where feature.isShape && feature != .lengthenLegs {
                legRecipe[feature] = FeatureSetting(enabled: true, amount: 0)
            }
            plate = plate.transformed(by: CGAffineTransform(scaleX: extent.width / plate.extent.width, y: extent.height / plate.extent.height))
            plate = plate.transformed(by: CGAffineTransform(translationX: extent.minX - plate.extent.minX, y: extent.minY - plate.extent.minY))
            if blur > 0 {
                plate = plate.clampedToExtent().applyingGaussianBlur(sigma: Double(max(extent.width, extent.height)) * 0.01 * blur).cropped(to: extent)
            }
            Warper.lastLimited = false
            var shapes = Reshaper.plan(for: analysis, recipe: shapeRecipe)
            shapes.ops += pushOps
            if let mask = shapes.mask, !shapes.isEmpty {
                image = PersonLayer.apply(shapes, to: image.cropped(to: extent), plate: plate, mask: mask, others: analysis.otherPeopleMask)
            }
            let legs = Reshaper.plan(for: analysis, recipe: legRecipe)
            if !legs.isEmpty { image = Warper.apply(legs, to: image.cropped(to: extent)) }
        } else {
            image = Warper.apply(plan, to: image.cropped(to: extent))
        }
        if !freeOps.isEmpty {
            image = Warper.applyFree(WarpPlan(ops: freeOps), to: image.cropped(to: extent))
        }

        // 4. Lighting and colour of the whole picture.
        image = applyLighting(to: image, recipe: recipe)

        // 5. Straighten a clearly tilted horizon (this crops the edges a little).
        if recipe.isActive(.straighten), let angle = analysis.horizonAngle,
           abs(angle) > minimumTilt, abs(angle) < maximumTilt {
            image = image.applyingFilter("CIStraightenFilter", parameters: [kCIInputAngleKey: angle])
                .cropped(to: extent)
        }
        return image.cropped(to: extent)
    }

    /// How much a pixel looks like a tooth: light and with little colour (white, ivory, light grey).
    static let teethKernel: CIColorKernel? = CIColorKernel(source: """
    kernel vec4 teeth(__sample c) {
        float mx = max(c.r, max(c.g, c.b)), mn = min(c.r, min(c.g, c.b));
        float l = dot(c.rgb, vec3(0.299, 0.587, 0.114));
        float sat = (mx - mn) / max(mx, 0.001);
        float w = smoothstep(0.28, 0.45, l) * (1.0 - smoothstep(0.28, 0.5, sat));
        return vec4(w, w, w, 1.0);
    }
    """)

    // MARK: Face

    private static func applyFace(_ face: FaceInfo, to input: CIImage, recipe original: EditRecipe, size: CGSize) -> CIImage {
        var recipe = original
        if face.sunglasses {
            // Behind sunglasses there are no eyes to edit: nothing is painted onto the lenses.
            for feature in [EditFeature.brightenEyes, .eyeColour, .mascara, .darkCircles] {
                recipe[feature] = FeatureSetting(enabled: false, amount: 0, option: recipe[feature].option)
            }
        }
        var image = input
        let extent = input.extent
        let faceWidth = face.bounds.width
        let painter = MaskPainter(size: size)
        let eyeBoxes = [face.leftEye.boundingBox, face.rightEye.boundingBox].filter { $0.width > 0 }

        let smooth = recipe.amount(.smoothSkin)
        if smooth > 0 {
            // The whole face: cheeks, nose, chin and the forehead up to the hairline (the face box
            // often stops mid-forehead, so the forehead is added above it, on skin-coloured pixels
            // only: a fringe or a hat stays as it is). Eyes, brows and lips stay sharp.
            let b = face.bounds
            let brows = [face.leftBrow, face.rightBrow].filter { $0.count >= 3 }
            let browTop = brows.flatMap { $0 }.map(\.y).max() ?? (b.minY + b.height * 0.8)
            // Eyes stay sharp: at least an eye-sized area, also when they are half closed or looking down.
            let sharp: [MaskPainter.Shape] = eyeBoxes.map { box in
                let w = max(box.width * 1.8, faceWidth * 0.26), h = max(box.height * 1.8, faceWidth * 0.14)
                return .ellipse(CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h))
            } + [.polygon(face.outerLips)]
                + brows.map { .ellipse($0.boundingBox.grown(by: 1.4)) }
            let main = painter.mask([.ellipse(b.grown(by: 1.1))], cutouts: sharp, feather: faceWidth * 0.04)
            let forehead = CGRect(x: b.minX + b.width * 0.12, y: browTop, width: b.width * 0.76,
                                  height: max(b.height * 0.12, b.maxY + b.height * 0.07 - browTop))
            let top = painter.mask([.ellipse(forehead)], cutouts: sharp, feather: faceWidth * 0.04)
            let skinColour = skinLike(image, at: [CGPoint(x: b.midX, y: browTop + b.height * 0.08),
                                                  CGPoint(x: b.minX + b.width * 0.28, y: b.minY + b.height * 0.38),
                                                  CGPoint(x: b.maxX - b.width * 0.28, y: b.minY + b.height * 0.38)], radius: faceWidth * 0.04)
            let topOnSkin = top.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: skinColour])
            let skin = main.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: topOnSkin]).cropped(to: extent)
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
            var mask = painter.mask([.polygon(face.innerLips)], feather: faceWidth * 0.01)
            // Only the teeth: light and nearly colourless. A tongue (pink, stuck out or in the open
            // mouth), the gums and the dark inside of the mouth keep their own colour.
            if let teethOnly = Self.teethKernel?.apply(extent: image.extent, arguments: [image]) {
                mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey:
                    teethOnly.applyingGaussianBlur(sigma: Double(max(0.5, faceWidth * 0.004))).cropped(to: image.extent)]).cropped(to: image.extent)
            }
            let white = image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1 - 0.7 * teeth,
                kCIInputBrightnessKey: 0.07 * teeth,
                kCIInputContrastKey: 1.0
            ])
            image = blend(white, over: image, mask: mask, strength: 1)
        }

        let lipColour = recipe.amount(.lipColour)
        if lipColour > 0, face.outerLips.count > 2 {
            let shade = EditFeature.lipColour.shade(recipe[.lipColour].option)
            let mask = painter.mask([.polygon(face.outerLips)], cutouts: [.polygon(face.innerLips)],
                                    feather: faceWidth * 0.008)
            let colour = CIColor(red: shade.rgb.red, green: shade.rgb.green, blue: shade.rgb.blue)
            // Tints the lips while keeping their own light and shadow.
            let tinted = image.applyingFilter("CIColorMonochrome", parameters: [
                kCIInputColorKey: colour,
                kCIInputIntensityKey: 1.0
            ])
            image = blend(tinted, over: image, mask: mask, strength: min(1, 0.85 * lipColour + 0.05))
        }

        if face.bounds.width >= 70 { image = applyMakeup(face, to: image, recipe: recipe, size: size) }
        return image
    }

    // MARK: Make-up, eye colour, dark circles, blemishes

    /// A colour as a flat image.
    private static func colour(_ shade: Shade, _ extent: CGRect) -> CIImage {
        CIImage(color: CIColor(red: shade.rgb.red, green: shade.rgb.green, blue: shade.rgb.blue)).cropped(to: extent)
    }

    /// Light-to-dark of the image as a grey image (0 black … 1 white), in the working (linear) space.
    private static func luminance(_ image: CIImage) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
    }

    /// `a * k + b` on every colour channel (for building masks), clamped to 0…1.
    private static func levels(_ image: CIImage, _ k: CGFloat, _ b: CGFloat) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: b, y: b, z: b, w: 0)]).applyingFilter("CIColorClamp")
    }

    private static func multiply(_ a: CIImage, _ b: CIImage) -> CIImage {
        a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: b])
    }

    /// The eye's outline, its centre, width and opening height (nil when the landmarks are unusable).
    /// Iris and pupil circles of the last eye-colour edit (for the self-test's checks).
    nonisolated(unsafe) static var lastIrises: [(iris: CGRect, pupil: CGRect)] = []

    private struct Eye { var points: [CGPoint]; var centre: CGPoint; var width: CGFloat; var height: CGFloat; var pupil: CGPoint }

    private static func eyes(of face: FaceInfo) -> [Eye] {
        [(face.leftEye, face.leftPupil), (face.rightEye, face.rightPupil)].compactMap { points, pupil in
            guard points.count >= 6 else { return nil }
            let box = points.boundingBox
            guard box.width > face.bounds.width * 0.06, box.width < face.bounds.width * 0.5 else { return nil }
            let centre = points.center
            var p = pupil.first ?? centre
            if !box.insetBy(dx: -box.width * 0.1, dy: -box.height * 0.3).contains(p) { p = centre }
            return Eye(points: points, centre: centre, width: box.width, height: max(box.height, box.width * 0.12), pupil: p)
        }
    }

    private static func applyMakeup(_ face: FaceInfo, to input: CIImage, recipe: EditRecipe, size: CGSize) -> CIImage {
        var image = input
        let extent = input.extent
        let fw = face.bounds.width
        let painter = MaskPainter(size: size)
        let eyeList = eyes(of: face)
        let lipBox = face.outerLips.count > 2 ? face.outerLips.boundingBox : nil
        let noseLow = face.nose.min(by: { $0.y < $1.y })

        // Blush: a soft gradient on the apple of each cheek, swept up along the cheekbone toward the
        // temple, below the outer eye corner and clear of nose, mouth, eyes and hair. Its size follows
        // each eye, so on a turned face the far cheek gets a narrower (foreshortened) touch.
        let blush = recipe.amount(.blush)
        if blush > 0, eyeList.count == 2 {
            let shade = EditFeature.blush.shade(recipe[.blush].option)
            let faceMidX = eyeList.map(\.centre.x).reduce(0, +) / 2
            let widest = eyeList.map(\.width).max() ?? 1
            let noseTipY = noseLow?.y ?? (eyeList[0].centre.y - fw * 0.25)
            var spots: [MaskPainter.Shape] = []
            var centres: [CGPoint] = []
            for eye in eyeList {
                let out: CGFloat = eye.centre.x < faceMidX ? -1 : 1
                // A cheek turned away (eye much narrower) is mostly hidden: only a small touch, or none.
                let facing = eye.width / widest
                guard facing > 0.45 else { continue }
                let drop = max(eye.width * 0.5, eye.centre.y - noseTipY)
                let c = CGPoint(x: eye.centre.x + out * eye.width * 0.3, y: eye.centre.y - drop * 0.72)
                let a = eye.width * 0.78, b = a * 0.5
                let tilt = out * 0.33   // rises outward, toward the temple
                let ring = (0..<24).map { i -> CGPoint in
                    let t = CGFloat(i) / 24 * 2 * .pi
                    let x = a * cos(t), y = b * sin(t)
                    return CGPoint(x: c.x + x * cos(tilt) - y * sin(tilt), y: c.y + x * sin(tilt) + y * cos(tilt))
                }
                spots.append(.polygon(ring))
                centres.append(c)
            }
            var keepOut: [MaskPainter.Shape] = eyeList.map { .ellipse($0.points.boundingBox.grown(by: 1.7)) }
            if face.nose.count > 2 { keepOut.append(.ellipse(face.nose.boundingBox.grown(by: 1.25))) }
            if let lipBox { keepOut.append(.ellipse(lipBox.grown(by: 1.35))) }
            if !spots.isEmpty {
                let soft = painter.mask(spots, cutouts: keepOut, feather: widest * 0.32)
                // Only on skin: pixels whose colour is close to the cheek's own (no hair, no background).
                // Each cheek against its own colour: with a shadow across the face, the two differ a lot.
                let skin = centres.map { skinLike(image, at: [$0], radius: widest * 0.25) }
                    .reduce(nil as CIImage?) { sum, next in sum.map { next.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? next }
                let mask = multiply(soft, skin ?? CIImage(color: .white).cropped(to: extent)).cropped(to: extent)
                let tint = colour(shade, extent).applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.75, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.75, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.75, w: 0), "inputBiasVector": CIVector(x: 0.25, y: 0.25, z: 0.25, w: 0)])
                let tinted = multiply(image, tint).cropped(to: extent)
                image = blend(tinted, over: image, mask: mask, strength: 0.45 + 0.55 * blush)
            }
        }

        // Mascara: works on the lashes themselves. Lash pixels (darker than the lid skin around them,
        // in a band over the upper lid) get darker, and a little longer and fuller by growing each lash
        // upward a few pixels. Skin between the lashes stays skin: never a painted bar.
        let mascara = recipe.amount(.mascara)
        if mascara > 0, !eyeList.isEmpty {
            let shade = EditFeature.mascara.shade(recipe[.mascara].option)
            var bands: [MaskPainter.Shape] = []
            var lower: [MaskPainter.Shape] = []
            for eye in eyeList {
                let upper = eye.points.filter { $0.y >= eye.centre.y - eye.height * 0.1 }.sorted { $0.x < $1.x }
                guard upper.count >= 2 else { continue }
                bands.append(.line(upper.map { CGPoint(x: $0.x, y: $0.y + eye.height * 0.35) }, width: eye.height * 0.95))
                let low = eye.points.filter { $0.y < eye.centre.y }.sorted { $0.x < $1.x }
                if low.count >= 2 { lower.append(.line(low.map { CGPoint(x: $0.x, y: $0.y - eye.height * 0.1) }, width: eye.height * 0.3)) }
            }
            let inside = eyeList.map { MaskPainter.Shape.polygon($0.points) }
            let h = eyeList.map(\.height).max() ?? fw * 0.05
            let band = painter.mask(bands, cutouts: inside, feather: max(0.8, h * 0.12))
            let lowBand = painter.mask(lower, cutouts: inside, feather: max(0.6, h * 0.08))
            let lashes = darkDetail(image, sigma: max(1.5, h * 0.35), gain: 5)
            let upperLashes = multiply(band, lashes).cropped(to: extent)
            // Longer, fuller: each lash's mask grown upward and sideways by a hair's width only.
            let grown = upperLashes.clampedToExtent()
                .applyingFilter("CIMorphologyRectangleMaximum", parameters: ["inputWidth": max(1, h * 0.06), "inputHeight": max(3, h * 0.3)])
                .transformed(by: CGAffineTransform(translationX: 0, y: h * 0.1))
                .cropped(to: extent)
            let ink = multiply(image, colour(shade, extent).applyingFilter("CIColorMatrix", parameters: [
                "inputBiasVector": CIVector(x: 0.12, y: 0.12, z: 0.12, w: 0)])).cropped(to: extent)
            image = blend(ink, over: image, mask: multiply(grown, band).cropped(to: extent), strength: 0.35 * mascara)
            image = blend(ink, over: image, mask: upperLashes, strength: min(1, 0.45 + 0.5 * mascara))
            image = blend(ink, over: image, mask: multiply(lowBand, lashes).cropped(to: extent), strength: 0.3 * mascara)
        }

        // Brows: only the brow hairs themselves (darker than the skin around them, inside the brow's
        // own outline) take the chosen colour; their texture stays, and only tiny gaps between hairs
        // are filled. Nothing is painted beyond the natural brow.
        let brows = recipe.amount(.brows)
        if brows > 0 {
            let shade = EditFeature.brows.shade(recipe[.brows].option)
            let lines = [face.leftBrow, face.rightBrow].filter { $0.count >= 3 }
            if !lines.isEmpty {
                let thickness = fw * 0.03
                let shapes: [MaskPainter.Shape] = lines.flatMap { pts -> [MaskPainter.Shape] in
                    [.polygon(pts), .line(pts.sorted { $0.x < $1.x }, width: thickness)]
                }
                let region = painter.mask(shapes, cutouts: eyeList.map { .ellipse($0.points.boundingBox.grown(by: 1.3)) }, feather: fw * 0.012)
                let hair = darkDetail(image, sigma: max(2, fw * 0.03), gain: 5)
                // Tiny gaps between hairs: the hair mask blurred by about one hair's width.
                let gaps = hair.clampedToExtent().applyingGaussianBlur(sigma: Double(max(0.6, fw * 0.003))).cropped(to: extent)
                var hairs = multiply(region, hair.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: levels(gaps, 0.7, 0)]))
                    .clampedToExtent().applyingGaussianBlur(sigma: Double(max(0.5, fw * 0.002))).cropped(to: extent)
                // Brows sit in skin: where the surroundings are mostly head hair (a strand over the
                // forehead), nothing is coloured.
                if eyeList.count == 2 {
                    let cheeks = eyeList.map { CGPoint(x: $0.centre.x, y: $0.centre.y - fw * 0.15) }
                    let skin = skinLike(image, at: cheeks, radius: fw * 0.06).clampedToExtent()
                        .applyingGaussianBlur(sigma: Double(fw * 0.035)).cropped(to: extent)
                    // Softly: a cheek in shade or under make-up must not switch the brows off entirely.
                    hairs = multiply(hairs, levels(levels(skin, 2.2, -0.15), 0.4, 0.6)).cropped(to: extent)
                }
                let local = image.clampedToExtent().applyingGaussianBlur(sigma: Double(max(2, fw * 0.02))).cropped(to: extent)
                let coloured = Self.recolourKernel?.apply(extent: extent, arguments: [image, local,
                    CIVector(x: pow(shade.rgb.red, 2.2), y: pow(shade.rgb.green, 2.2), z: pow(shade.rgb.blue, 2.2))]) ?? image
                // Brows already about that colour still get fuller: the hairs a little deeper too.
                let deeper = coloured.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.6 * brows])
                image = blend(deeper, over: image, mask: hairs, strength: 0.5 + 0.5 * brows)
            }
        }

        // Eye colour: only the iris ring. The iris is a circle around the pupil, cut by the eyelids
        // (the eye opening). The pupil, the white of the eye, the lids and the shine stay exactly as
        // they are; inside the iris only hue and saturation change, so its texture and light stay real.
        let eyeColour = recipe.amount(.eyeColour)
        if eyeColour > 0 {
            let shade = EditFeature.eyeColour.shade(recipe[.eyeColour].option)
            let open = eyeList.filter { $0.height > $0.width * 0.18 }
            if !open.isEmpty {
                // Both eyes get the same iris size (the bigger eye's), so they match.
                let r = open.map { max($0.width * 0.21, $0.height * 0.48) }.max() ?? 0
                let irisRects = open.map { CGRect(x: $0.pupil.x - r, y: $0.pupil.y - r, width: r * 2, height: r * 2) }
                // The pupil: at least a pixel more than its share on small eyes (soft pixels blur into it).
                let pr = max(r * 0.42, min(r * 0.56, r * 0.42 + 1.0))
                let pupilRects = open.map { CGRect(x: $0.pupil.x - pr, y: $0.pupil.y - pr, width: pr * 2, height: pr * 2) }
                lastIrises.append(contentsOf: zip(irisRects, pupilRects).map { ($0, $1) })
                if lastIrises.count > 16 { lastIrises.removeFirst(lastIrises.count - 16) }   // never grows
                // A soft limbal edge (the iris fades into the white, as real eyes do).
                let circle = painter.mask(irisRects.map { .ellipse($0.insetBy(dx: r * 0.09, dy: r * 0.09)) }, feather: max(0.6, r * 0.1))
                // Hard at the lids: colour never spills onto the eyelid or lashes.
                let opening = painter.mask(open.map { .polygon($0.points) }, feather: max(0.5, fw * 0.002))
                    .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: max(0.5, r * 0.03)]).cropped(to: extent)
                let pupils = painter.mask(pupilRects.map { .ellipse($0) }, feather: max(0.35, r * 0.06))
                let notPupil = pupils.applyingFilter("CIColorInvert")
                // The white of the eye and the shine (catch lights) are bright: kept. Iris tones are below about 0.5.
                // In shadow the whole eye is dark: brightness is measured against the eye's own light,
                // so a shaded iris still counts as iris (and its pupil still as the darkest part).
                var lum = luminance(image)
                var gains: [(CIImage, CGFloat)] = []
                for eye in open {
                    let around = eye.points.boundingBox.grown(by: 2.2).intersection(extent)
                    guard around.width >= 2, around.height >= 2 else { continue }
                    let avg = lum.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: around)])
                    var px = [Float](repeating: 0, count: 4)
                    context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                    let gain = min(3.5, max(1, 0.38 / max(CGFloat(px[0]), 0.01)))
                    if gain > 1.05 { gains.append((painter.mask([.ellipse(eye.points.boundingBox.grown(by: 2.4))], feather: r * 0.3), gain)) }
                }
                for (area, gain) in gains {
                    let brighter = lum.applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0)])
                    lum = brighter.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: lum, kCIInputMaskImageKey: area]).cropped(to: extent)
                }
                let notBright = levels(lum, -5, 3.0)
                // The pupil is the darkest part, wherever the landmark put it: near-black stays black.
                // (Fully kept below about 4 % brightness, fully coloured from about 11 %.)
                let notBlack = levels(lum, 30, -0.5)
                let mask = multiply(multiply(circle, opening), multiply(multiply(notBright, notBlack), notPupil)).cropped(to: extent)
                // Dark irises need a little light to show any colour; the texture stays (a gentle gamma, no flat fill).
                // (An eye in shadow gets a little more light, or its new colour can't be seen.)
                let lifted = image.applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 - 0.22 * eyeColour * (gains.isEmpty ? 1 : 1.5)])
                let tint = CIImage(color: CIColor(red: shade.rgb.red, green: shade.rgb.green, blue: shade.rgb.blue)).cropped(to: extent)
                // Colour blend: hue and saturation from the shade, brightness from the eye itself.
                let tinted = tint.applyingFilter("CIColorBlendMode", parameters: [kCIInputBackgroundImageKey: lifted]).cropped(to: extent)
                image = blend(tinted, over: image, mask: mask, strength: 0.62 + 0.3 * eyeColour)
            }
        }

        // Dark circles: the shadow under each eye is brought up to the cheek's own tone; texture stays.
        let circles = recipe.amount(.darkCircles)
        if circles > 0, !eyeList.isEmpty {
            var shapes: [MaskPainter.Shape] = []
            var cheekSamples: [CGRect] = []
            for eye in eyeList {
                let top = eye.points.map(\.y).min() ?? eye.centre.y
                shapes.append(.ellipse(CGRect(x: eye.centre.x - eye.width * 0.62, y: top - eye.height * 2.1,
                                              width: eye.width * 1.24, height: eye.height * 2.1)))
                cheekSamples.append(CGRect(x: eye.centre.x - eye.width * 0.3, y: top - eye.height * 4.2,
                                           width: eye.width * 0.6, height: eye.height * 1.1))
            }
            let mask = painter.mask(shapes, cutouts: eyeList.map { eye in
                let b = eye.points.boundingBox
                return .ellipse(CGRect(x: b.minX - b.width * 0.15, y: b.minY - b.height * 0.35, width: b.width * 1.3, height: b.height * 1.9))
            }, feather: fw * 0.035)
            let sample = (cheekSamples.first ?? .null).intersection(face.bounds).intersection(extent)
            if !sample.isEmpty {
                var avg = [Float](repeating: 0, count: 4)
                let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: sample)])
                context.render(average, toBitmap: &avg, rowBytes: 16, bounds: average.extent, format: .RGBAf, colorSpace: nil)
                let cheek = CIImage(color: CIColor(red: CGFloat(avg[0]), green: CGFloat(avg[1]), blue: CGFloat(avg[2]),
                                                   colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!) ?? .white)
                    .cropped(to: extent)
                let sigma = Double(max(1.5, (eyeList.map(\.height).max() ?? fw * 0.05) * 0.5))
                let local = image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
                // Lift = how much darker the under-eye is than the cheek (only darker parts are lifted),
                // measured on the blurred skin so the texture stays.
                // Only the soft shadow of a dark circle is lifted, never more than real skin would be:
                // much darker spots (hair over the eye, lashes, the deep fold at the nose) are left
                // alone, and nothing is brightened beyond the cheek, so no pale patch appears.
                let evened = (underEyeKernel?.apply(extent: extent, arguments: [image, cheek, local, 0.85]) ?? image)
                    .applyingFilter("CIColorClamp").cropped(to: extent)
                image = blend(evened, over: image, mask: mask, strength: min(1, 0.72 + 0.28 * circles))
            }
        }

        // Blemishes: small spots darker or redder than the skin around them are filled with the
        // surrounding skin; the fine grain stays, so the skin keeps its texture.
        let spots = recipe.amount(.blemishes)
        if spots > 0 {
            let clamped = image.clampedToExtent()
            let small = clamped.applyingGaussianBlur(sigma: Double(max(0.7, fw * 0.004))).cropped(to: extent)
            let around = clamped.applyingGaussianBlur(sigma: Double(max(2.5, fw * 0.022))).cropped(to: extent)
            // Green drops for dark and for red spots alike: spot = around.g - small.g, relative to the skin.
            let darkness = small.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: around])
            let g = darkness.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            // (CIDivideBlendMode gives background ÷ input.)
            let relative = around.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 1, z: 0, w: 0), "inputBiasVector": CIVector(x: 0.01, y: 0.01, z: 0.01, w: 0)])
                .applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: g])
            // A spot is a little darker than the skin around it; much darker is hair, a shadow or an edge.
            let notEdge = levels(relative, -8, 2.6)
            let spotMask = multiply(levels(relative, 16, -0.4 + 0.25 * spots), notEdge)
                .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, fw * 0.006)])
                .clampedToExtent().applyingGaussianBlur(sigma: Double(max(0.7, fw * 0.004))).cropped(to: extent)
            // Skin only: the face without eyes, brows, nostrils and mouth.
            var cut: [MaskPainter.Shape] = eyeList.map { .ellipse($0.points.boundingBox.grown(by: 2.2)) }
            cut += [face.leftBrow, face.rightBrow].filter { $0.count >= 3 }.map { .line($0.sorted { $0.x < $1.x }, width: fw * 0.08) }
            if face.outerLips.count > 2 { cut.append(.ellipse(face.outerLips.boundingBox.grown(by: 1.35))) }
            if let n = noseLow, face.nose.count > 2 {
                let nb = face.nose.boundingBox
                cut.append(.ellipse(CGRect(x: nb.minX - nb.width * 0.25, y: n.y - nb.height * 0.2, width: nb.width * 1.5, height: nb.height * 0.6)))
            }
            let skin = painter.mask([.ellipse(face.bounds.insetBy(dx: fw * 0.12, dy: face.bounds.height * 0.06))], cutouts: cut, feather: fw * 0.03)
            let mask = multiply(spotMask, skin).cropped(to: extent)
            // The skin around + the photo's finest grain.
            let repaired = mixDetail(around, image, small, 1).applyingFilter("CIColorClamp")
            image = blend(repaired, over: image, mask: mask, strength: min(1, 0.8 + 0.4 * spots))
        }
        return image.cropped(to: extent)
    }

    // Core Image's own blend filters clamp below 0 and add alpha, so signed maths needs small kernels.
    /// Grey: how much darker each pixel is than its surroundings (lashes, brow hairs), 0…1.
    private static let darkKernel = CIColorKernel(source: """
        kernel vec4 darkDetail(__sample a, __sample b, float k) {
            float la = dot(a.rgb, vec3(0.2126, 0.7152, 0.0722));
            float lb = dot(b.rgb, vec3(0.2126, 0.7152, 0.0722));
            float d = clamp(((lb - la) / max(lb, 0.05) - 0.06) * k, 0.0, 1.0);
            return vec4(d, d, d, 1.0);
        }
        """)
    /// Hair in a new colour with its own light and dark strands: colour × (pixel ÷ local average).
    private static let recolourKernel = CIColorKernel(source: """
        kernel vec4 recolour(__sample a, __sample b, vec3 shade) {
            float la = dot(a.rgb, vec3(0.2126, 0.7152, 0.0722));
            float lb = dot(b.rgb, vec3(0.2126, 0.7152, 0.0722));
            float t = clamp(la / max(lb, 0.03), 0.35, 1.2);
            vec3 hair = shade * t;
            // Never lighter than the hair already is: the brow only gets darker and takes the colour.
            float lh = dot(hair, vec3(0.2126, 0.7152, 0.0722));
            // and always a little deeper than before, so already dark brows get richer too.
            if (lh > la * 0.8) { hair *= la * 0.8 / max(lh, 0.001); }
            return vec4(clamp(hair, 0.0, 1.0), a.a);
        }
        """)
    /// Grey: how close each pixel's colour is to the average skin colour at `points` (1 = same).
    private static let skinKernel = CIColorKernel(source: """
        kernel vec4 skinLike(__sample a, vec3 ref) {
            float d = distance(a.rgb, ref);
            float v = clamp(1.0 - (d - 0.1) * 5.0, 0.0, 1.0);
            return vec4(v, v, v, 1.0);
        }
        """)

    private static func darkDetail(_ image: CIImage, sigma: CGFloat, gain: CGFloat) -> CIImage {
        let extent = image.extent
        let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: extent)
        return darkKernel?.apply(extent: extent, arguments: [image, blurred, gain]) ?? CIImage(color: .black).cropped(to: extent)
    }

    private static func skinLike(_ image: CIImage, at points: [CGPoint], radius: CGFloat) -> CIImage {
        let extent = image.extent
        var sum = (0.0, 0.0, 0.0), n = 0.0
        for p in points {
            let box = CGRect(x: extent.minX + p.x - radius, y: extent.minY + p.y - radius, width: radius * 2, height: radius * 2).intersection(extent)
            guard !box.isNull, box.width >= 1 else { continue }
            let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: box)])
            var px = [Float](repeating: 0, count: 4)
            context.render(avg, toBitmap: &px, rowBytes: 16, bounds: avg.extent, format: .RGBAf, colorSpace: nil)
            sum.0 += Double(px[0]); sum.1 += Double(px[1]); sum.2 += Double(px[2]); n += 1
        }
        guard n > 0 else { return CIImage(color: .white).cropped(to: extent) }
        let ref = CIVector(x: sum.0 / n, y: sum.1 / n, z: sum.2 / n)
        return (skinKernel?.apply(extent: extent, arguments: [image, ref]) ?? CIImage(color: .white))
            .clampedToExtent().applyingGaussianBlur(sigma: Double(max(1, radius * 0.15))).cropped(to: extent)
    }

    private static let mixKernel = CIColorKernel(source:
        "kernel vec4 mixDetail(__sample a, __sample b, __sample c, float k) { return vec4(a.rgb + k * (b.rgb - c.rgb), a.a); }")
    private static let underEyeKernel = CIColorKernel(source: """
        kernel vec4 underEye(__sample a, __sample cheek, __sample local, float k) {
            float lc = dot(cheek.rgb, vec3(0.3, 0.59, 0.11));
            float ll = dot(local.rgb, vec3(0.3, 0.59, 0.11));
            float ratio = ll / max(lc, 0.001);
            float soft = smoothstep(0.5, 0.68, ratio);
            vec3 lift = clamp(cheek.rgb - local.rgb, vec3(0.0), vec3(0.11));
            // Plus a touch of concealer: a slight, even lift of the skin under the eye.
            vec3 glow = a.rgb * 0.08;
            return vec4(a.rgb + k * soft * (lift + glow), a.a);
        }
        """)
    private static let liftKernel = CIColorKernel(source:
        "kernel vec4 liftDark(__sample a, __sample b, __sample c, float k) { return vec4(a.rgb + k * max(b.rgb - c.rgb, vec3(0.0)), a.a); }")

    /// `a + k·(b − c)`, keeping a's alpha (frequency separation: a base plus another image's detail).
    static func mixDetail(_ a: CIImage, _ b: CIImage, _ c: CIImage, _ k: CGFloat) -> CIImage {
        mixKernel?.apply(extent: a.extent, arguments: [a, b, c, k]) ?? a
    }

    /// `a + k·max(0, b − c)`: brightens a only where b is brighter than c.
    static func liftDark(_ a: CIImage, _ b: CIImage, _ c: CIImage, _ k: CGFloat) -> CIImage {
        liftKernel?.apply(extent: a.extent, arguments: [a, b, c, k]) ?? a
    }

    /// The smoothing brush: clearly evens out the painted skin (blotches, pores, fine lines, shine)
    /// while keeping its finest grain, so it never looks plastic. Strong edges (brows, lashes, lips,
    /// nostrils) inside the painted area are kept.
    static func brushSmooth(_ input: CIImage, mask: CIImage, faceWidth: CGFloat) -> CIImage {
        let extent = input.extent
        let clamped = input.clampedToExtent()
        let big = max(2.0, Double(faceWidth) * 0.02)
        let fine = max(0.7, Double(faceWidth) * 0.0035)
        let low = clamped.applyingGaussianBlur(sigma: big).cropped(to: extent)
        let fineBlur = clamped.applyingGaussianBlur(sigma: fine).cropped(to: extent)
        // Blotches and redness are bigger than pores: even them out toward the wider skin tone too.
        let wide = clamped.applyingGaussianBlur(sigma: big * 3).cropped(to: extent)
        let base = mixDetail(low, wide, low, 0.4)
        // Even skin = the smooth base + about half the finest grain: clearly smoother where painted, never plastic.
        let smooth = mixDetail(base, input, fineBlur, 0.45).applyingFilter("CIColorClamp").cropped(to: extent)
        // Where the base differs a lot from the detail (a real edge), keep the photo.
        let edges = fineBlur.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: low])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 3, y: 3, z: 3, w: 0),
                "inputGVector": CIVector(x: 3, y: 3, z: 3, w: 0),
                "inputBVector": CIVector(x: 3, y: 3, z: 3, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
            .applyingFilter("CIColorClamp")
            .applyingFilter("CIColorInvert")
            .clampedToExtent().applyingGaussianBlur(sigma: fine * 2).cropped(to: extent)
        let where_ = mask.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: edges]).cropped(to: extent)
        return blend(smooth, over: input, mask: where_, strength: 1)
    }

    /// Evens out blotches, pores and fine lines inside `mask` but keeps real edges (nose, brows,
    /// jaw): only areas where the blurred skin is close to the original get smoothed.
    static func smoothSkin(_ input: CIImage, mask skin: CIImage, faceWidth: CGFloat, strength smooth: Double) -> CIImage {
        let extent = input.extent
        var image = input
        let clamped = image.clampedToExtent()
        let blurred = clamped.applyingGaussianBlur(sigma: max(1.6, Double(faceWidth) * 0.012)).cropped(to: extent)
        // Only the blotchy middle scale is evened out: the finest texture (pores, single hairs,
        // lashes over the skin) is kept, so the skin stays sharp and real, never waxy or soft.
        let fine = clamped.applyingGaussianBlur(sigma: max(0.7, Double(faceWidth) * 0.0022)).cropped(to: extent)
        let keepsDetail = min(1, max(0, (faceWidth - 140) / 260))   // a small face has no lashes or pores to keep
        let even = mixDetail(blurred, image, fine, CGFloat(max(0.15, 1 - 0.95 * smooth)) * keepsDetail)
        let flatAreas = image.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: blurred])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 5, y: 5, z: 5, w: 0),
                "inputGVector": CIVector(x: 5, y: 5, z: 5, w: 0),
                "inputBVector": CIVector(x: 5, y: 5, z: 5, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ])
            .applyingFilter("CIColorClamp")
            .applyingFilter("CIColorInvert")
            .applyingGaussianBlur(sigma: Double(max(1, faceWidth * 0.004)))
            .cropped(to: extent)
        let skinMask = skin.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: flatAreas])
            .cropped(to: extent)
        return blend(even, over: image, mask: skinMask, strength: smooth)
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
        image = applyTones(to: image.cropped(to: input.extent), recipe: recipe)
        return image.cropped(to: input.extent)
    }

    /// Highlights, shadows, sharpness and vignette. Sizes follow the photo, so a 12 MP photo and its
    /// small preview look the same.
    static func applyTones(to input: CIImage, recipe: EditRecipe) -> CIImage {
        var image = input
        let extent = input.extent
        let side = Double(min(extent.width, extent.height))
        let highlights = recipe.amount(.highlights), shadows = recipe.amount(.shadows)
        if highlights < 0 || shadows > 0 {
            // Local tone mapping: lifts the shadows / calms the highlights by area, keeping detail.
            image = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputShadowAmount": max(0, min(1, shadows * 0.75)),
                "inputHighlightAmount": 1 + min(0, highlights) * 0.85,
                kCIInputRadiusKey: max(2, side * 0.01)
            ]).cropped(to: extent)
        }
        if highlights > 0 || shadows < 0 {
            // The other way round, gently: a curve on brightness only (colours keep their mix).
            let h = CGFloat(max(0, highlights)), d = CGFloat(max(0, -shadows))
            let curved = image.applyingFilter("CILinearToSRGBToneCurve")
                .applyingFilter("CIToneCurve", parameters: [
                    "inputPoint0": CIVector(x: 0, y: 0),
                    "inputPoint1": CIVector(x: 0.25, y: 0.25 - 0.1 * d),
                    "inputPoint2": CIVector(x: 0.5, y: 0.5 - 0.05 * d + 0.02 * h),
                    "inputPoint3": CIVector(x: 0.75, y: 0.75 + 0.08 * h),
                    "inputPoint4": CIVector(x: 1, y: 1)
                ])
                .applyingFilter("CISRGBToneCurveToLinear")
            // Keep the colour of the original, take the new brightness.
            image = curved.applyingFilter("CILuminosityBlendMode", parameters: [kCIInputBackgroundImageKey: image])
                .cropped(to: extent)
        }
        let sharpness = recipe.amount(.sharpness)
        if sharpness > 0 {
            image = image.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: max(1, side * 0.0016),
                kCIInputIntensityKey: 0.9 * sharpness
            ]).cropped(to: extent)
        }
        let vignette = recipe.amount(.vignette)
        if vignette != 0 {
            // A soft oval from the middle out: the edges get darker (or lighter) by up to about
            // 1.1 stops in the corners, the middle stays as it is.
            let halfDiagonal = hypot(extent.width, extent.height) / 2
            let ring = CIFilter(name: "CIRadialGradient", parameters: [
                kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY),
                "inputRadius0": halfDiagonal * 0.42,
                "inputRadius1": halfDiagonal * 1.0,
                "inputColor0": CIColor(red: 0, green: 0, blue: 0),
                "inputColor1": CIColor(red: 1, green: 1, blue: 1)
            ])!.outputImage!.cropped(to: extent)
            let shifted = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: vignette > 0 ? -1.1 * vignette : -0.6 * vignette])
            image = shifted.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: ring
            ]).cropped(to: extent)
        }
        return image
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

    private static let changedKernel = CIColorKernel(source: """
        kernel vec4 changed(__sample a, __sample b) {
            float d = max(max(abs(a.r - b.r), abs(a.g - b.g)), abs(a.b - b.b));
            float v = clamp((d - 0.004) * 400.0, 0.0, 1.0);
            return vec4(v, v, v, 1.0);
        }
        """)

    /// The full-size photo with the preview's erase fill scaled up into the erased areas only, so
    /// the saved photo shows exactly what the preview showed (and nothing is erased twice).
    static func upscaledErase(original: CIImage, preview: CIImage, erased: CIImage) -> CIImage {
        guard let kernel = changedKernel,
              let changed = kernel.apply(extent: preview.extent, arguments: [preview, erased]) else { return original }
        let sx = original.extent.width / preview.extent.width, sy = original.extent.height / preview.extent.height
        let scale = CGAffineTransform(scaleX: sx, y: sy)
        let mask = changed
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 2])
            .applyingGaussianBlur(sigma: 1.5)
            .cropped(to: preview.extent)
            .transformed(by: scale)
            .cropped(to: original.extent)
        let fill = erased.transformed(by: scale).cropped(to: original.extent)
        return fill.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: original, kCIInputMaskImageKey: mask])
            .cropped(to: original.extent)
    }

    /// After erasing: was the result good? False when a big area was filled and it still stands
    /// out from its surroundings (a ghost of the person): the app then says so honestly.
    static var lastEraseLooksGood: Bool {
        get { Thread.current.threadDictionary["MyTune.eraseGood"] as? Bool ?? true }
        set { Thread.current.threadDictionary["MyTune.eraseGood"] = newValue }
    }

    /// Share of the picture that a mask covers (0...1).
    static func coverage(_ mask: CIImage) -> Float {
        var pixel = [Float](repeating: 0, count: 4)
        let average = mask.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: mask.extent)])
        context.render(average, toBitmap: &pixel, rowBytes: 16, bounds: average.extent, format: .RGBAf, colorSpace: nil)
        return pixel[0]
    }

    private static func judgeErase(_ result: CIImage, source: CIImage, hole: CIImage, share: Float) {
        lastEraseLooksGood = true
        guard share > 0.03 else { return }
        let extent = source.extent
        let side = max(extent.width, extent.height)
        let ring = hole.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: side * 0.03])
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: hole.applyingFilter("CIColorInvert")])
            .cropped(to: extent)
        let inner = hole.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: side * 0.01]).cropped(to: extent)
        func meanColour(_ image: CIImage, in mask: CIImage) -> SIMD3<Float>? {
            let area = coverage(mask)
            guard area > 0.0005 else { return nil }
            var pixel = [Float](repeating: 0, count: 4)
            let product = image.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: mask]).cropped(to: extent)
            let average = product.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: extent)])
            context.render(average, toBitmap: &pixel, rowBytes: 16, bounds: average.extent, format: .RGBAf, colorSpace: nil)
            return SIMD3(pixel[0], pixel[1], pixel[2]) / area
        }
        guard let fill = meanColour(result, in: inner), let around = meanColour(source, in: ring) else { return }
        let d = fill - around
        let distance = (d * d).sum().squareRoot()
        // Large and clearly different from what surrounds it: it will show.
        lastEraseLooksGood = !(share > 0.12 || (share > 0.05 && distance > 0.12))
        Diag.log(String(format: "Erase check: hole %.1f%%, fill vs around %.2f, good %@", share * 100, distance, lastEraseLooksGood ? "yes" : "no"))
    }
}
