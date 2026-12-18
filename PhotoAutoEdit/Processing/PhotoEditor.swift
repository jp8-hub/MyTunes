import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Vision

/// Applies an edit recipe to a photo. Everything runs on the phone with Core Image.
enum PhotoEditor {
    static let context = CIContext(options: [.cacheIntermediates: false])

    /// - Parameters:
    ///   - erasePoints: spots the user tapped to erase an object (normalized, bottom-left origin).
    static func render(_ source: CIImage, analysis: PhotoAnalysis, recipe: EditRecipe,
                       erasePoints: [CGPoint] = []) -> CIImage {
        let extent = source.extent
        var image = source

        // 1. Erase other people and anything the user tapped.
        var labels = IndexSet()
        if recipe.isActive(.removePeople) { labels.formUnion(analysis.extraPeopleInstances()) }
        for point in erasePoints {
            if let label = analysis.instance(at: point) { labels.insert(label) }
        }
        if let mask = analysis.mask(for: labels) {
            image = Inpainter.fill(image, hole: mask)
        }

        // 2. Face.
        if recipe.isGroupEnabled(.face) {
            for face in analysis.faces {
                image = applyFace(face, to: image, recipe: recipe, size: analysis.size)
            }
        }

        // 3. Body shape (waist). Legs come later because that changes the photo's size.
        let mainBody = analysis.bodies.max { $0.joints.count < $1.joints.count }
        if let body = mainBody, recipe.isGroupEnabled(.body) {
            image = applyWaist(body, to: image, amount: recipe.amount(.slimWaist))
            image = applyShoulders(body, to: image, amount: recipe.amount(.slimShoulders))
            image = applyArms(body, to: image, amount: recipe.amount(.slimArms))
            image = applyButt(body, to: image, amount: recipe.amount(.biggerButt))
        }

        // 4. Background blur, keeping people sharp.
        let blur = recipe.amount(.blurBackground)
        if blur > 0, let people = analysis.personMask {
            let blurred = image.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(extent.width) * 0.012 * blur)
                .cropped(to: extent)
            image = image.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: blurred,
                kCIInputMaskImageKey: people
            ])
        }

        // 5. Lighting and colour of the whole picture.
        image = applyLighting(to: image, recipe: recipe)

        // 6. Longer legs.
        if let body = mainBody, recipe.isGroupEnabled(.body) {
            image = applyLegs(body, to: image, amount: recipe.amount(.lengthenLegs))
        }

        // 7. Straighten a tilted horizon.
        if recipe.isActive(.straighten), let angle = analysis.horizonAngle,
           abs(angle) > 0.005, abs(angle) < 0.26 {
            image = image.applyingFilter("CIStraightenFilter", parameters: [kCIInputAngleKey: -angle])
                .cropped(to: image.extent)
        }
        return image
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
            let smoothed = image.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(faceWidth) * 0.012)
                .cropped(to: extent)
            image = blend(smoothed, over: image, mask: skin, strength: 0.85 * smooth)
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

        let enlarge = recipe.amount(.enlargeEyes)
        if enlarge > 0 {
            for box in eyeBoxes {
                image = image.applyingFilter("CIBumpDistortion", parameters: [
                    kCIInputCenterKey: CIVector(cgPoint: box.center),
                    kCIInputRadiusKey: box.width * 1.3,
                    kCIInputScaleKey: 0.35 * enlarge
                ]).cropped(to: extent)
            }
        }

        let nose = recipe.amount(.slimNose)
        if nose > 0, face.nose.count > 2 {
            let box = face.nose.boundingBox
            image = image.applyingFilter("CIPinchDistortion", parameters: [
                kCIInputCenterKey: CIVector(cgPoint: box.center),
                kCIInputRadiusKey: box.width * 1.1,
                kCIInputScaleKey: 0.5 * nose
            ]).cropped(to: extent)
        }

        let lips = recipe.amount(.fullerLips)
        if lips > 0, face.outerLips.count > 2 {
            let box = face.outerLips.boundingBox
            image = image.applyingFilter("CIBumpDistortion", parameters: [
                kCIInputCenterKey: CIVector(cgPoint: box.center),
                kCIInputRadiusKey: max(box.width, box.height) * 0.75,
                kCIInputScaleKey: 0.3 * lips
            ]).cropped(to: extent)
        }

        let neck = recipe.amount(.slimNeck)
        if neck > 0, let chin = face.contour.min(by: { $0.y < $1.y }) {
            let center = CGPoint(x: chin.x, y: chin.y - face.bounds.height * 0.3)
            image = image.applyingFilter("CIPinchDistortion", parameters: [
                kCIInputCenterKey: CIVector(cgPoint: center),
                kCIInputRadiusKey: faceWidth * 0.45,
                kCIInputScaleKey: 0.4 * neck
            ]).cropped(to: extent)
        }

        let slim = recipe.amount(.slimFace)
        if slim > 0 {
            let center = CGPoint(x: face.bounds.midX, y: face.bounds.minY + face.bounds.height * 0.35)
            image = image.applyingFilter("CIPinchDistortion", parameters: [
                kCIInputCenterKey: CIVector(cgPoint: center),
                kCIInputRadiusKey: faceWidth * 0.75,
                kCIInputScaleKey: 0.3 * slim
            ]).cropped(to: extent)
        }
        return image
    }

    // MARK: Body

    private static func applyWaist(_ body: BodyInfo, to image: CIImage, amount: Double) -> CIImage {
        guard amount > 0,
              let left = body.joints[.leftHip], let right = body.joints[.rightHip] else { return image }
        let hipWidth = hypot(left.x - right.x, left.y - right.y)
        guard hipWidth > 0 else { return image }
        var center = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
        if let neck = body.joints[.neck] {
            // The waist sits a little above the hips.
            center.x += (neck.x - center.x) * 0.2
            center.y += (neck.y - center.y) * 0.2
        }
        return image.applyingFilter("CIPinchDistortion", parameters: [
            kCIInputCenterKey: CIVector(cgPoint: center),
            kCIInputRadiusKey: hipWidth * 1.6,
            kCIInputScaleKey: 0.35 * amount
        ]).cropped(to: image.extent)
    }

    /// Pulls each shoulder's outer edge in a little.
    private static func applyShoulders(_ body: BodyInfo, to input: CIImage, amount: Double) -> CIImage {
        guard amount > 0, let left = body.joints[.leftShoulder], let right = body.joints[.rightShoulder] else { return input }
        let width = hypot(left.x - right.x, left.y - right.y)
        guard width > 0 else { return input }
        let mid = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
        var image = input
        for shoulder in [left, right] {
            // Slightly inside the shoulder joint, so the outline moves inward.
            let center = CGPoint(x: shoulder.x + (mid.x - shoulder.x) * 0.2, y: shoulder.y + (mid.y - shoulder.y) * 0.2)
            image = image.applyingFilter("CIPinchDistortion", parameters: [
                kCIInputCenterKey: CIVector(cgPoint: center),
                kCIInputRadiusKey: width * 0.35,
                kCIInputScaleKey: 0.4 * amount
            ]).cropped(to: input.extent)
        }
        return image
    }

    /// Slims upper and lower arms. Works from the front and from the side.
    private static func applyArms(_ body: BodyInfo, to input: CIImage, amount: Double) -> CIImage {
        guard amount > 0 else { return input }
        let chains: [[VNHumanBodyPoseObservation.JointName]] = [
            [.leftShoulder, .leftElbow, .leftWrist],
            [.rightShoulder, .rightElbow, .rightWrist]
        ]
        var image = input
        for chain in chains {
            for (from, to) in zip(chain, chain.dropFirst()) {
                guard let a = body.joints[from], let b = body.joints[to] else { continue }
                let length = hypot(a.x - b.x, a.y - b.y)
                guard length > 0 else { continue }
                // Two pinches along each arm section so the whole length gets slimmer.
                for t in [0.33, 0.67] {
                    let center = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                    image = image.applyingFilter("CIPinchDistortion", parameters: [
                        kCIInputCenterKey: CIVector(cgPoint: center),
                        kCIInputRadiusKey: length * 0.35,
                        kCIInputScaleKey: 0.3 * amount
                    ]).cropped(to: input.extent)
                }
            }
        }
        return image
    }

    /// Gently enlarges the area around the hips and bottom.
    private static func applyButt(_ body: BodyInfo, to image: CIImage, amount: Double) -> CIImage {
        guard amount > 0 else { return image }
        let hips = [body.joints[.leftHip], body.joints[.rightHip], body.joints[.root]].compactMap { $0 }
        guard !hips.isEmpty else { return image }
        let center = hips.center
        // Size it from the torso so it also works from the side, where the hips overlap.
        let torso = body.joints[.neck].map { hypot($0.x - center.x, $0.y - center.y) } ?? image.extent.height * 0.2
        let target = CGPoint(x: center.x, y: center.y - torso * 0.12)
        return image.applyingFilter("CIBumpDistortion", parameters: [
            kCIInputCenterKey: CIVector(cgPoint: target),
            kCIInputRadiusKey: torso * 0.45,
            kCIInputScaleKey: 0.3 * amount
        ]).cropped(to: image.extent)
    }

    /// Stretches everything below the hips, which makes the legs look longer.
    /// The photo gets a little taller.
    private static func applyLegs(_ body: BodyInfo, to image: CIImage, amount: Double) -> CIImage {
        guard amount > 0,
              let left = body.joints[.leftHip], let right = body.joints[.rightHip],
              body.joints[.leftKnee] != nil || body.joints[.rightKnee] != nil else { return image }
        let extent = image.extent
        let hipY = (left.y + right.y) / 2 - extent.minY
        guard hipY > extent.height * 0.1, hipY < extent.height * 0.9 else { return image }
        let stretch = 1 + 0.12 * amount
        let lower = image.cropped(to: CGRect(x: extent.minX, y: extent.minY, width: extent.width, height: hipY))
            .transformed(by: CGAffineTransform(translationX: 0, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: 1, y: stretch))
        let upper = image.cropped(to: CGRect(x: extent.minX, y: extent.minY + hipY,
                                             width: extent.width, height: extent.height - hipY))
            .transformed(by: CGAffineTransform(translationX: 0, y: -extent.minY + hipY * (stretch - 1)))
        let newExtent = CGRect(x: 0, y: 0, width: extent.width, height: extent.height + hipY * (stretch - 1))
        return upper.composited(over: lower).cropped(to: newExtent)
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
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1 + 0.35 * contrast,
                kCIInputSaturationKey: 1 + 0.6 * saturation,
                kCIInputBrightnessKey: 0.0
            ])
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

    static func makeUIImage(_ image: CIImage) -> UIImage? {
        guard let cg = context.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Fills in the spot where something was erased, using the surrounding picture.
/// Works well for skies, walls, grass and other plain backgrounds.
enum Inpainter {
    static func fill(_ image: CIImage, hole: CIImage) -> CIImage {
        let extent = image.extent
        let size = max(extent.width, extent.height)
        // Grow the hole a little so the object's edges go too.
        let grown = hole.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(3, size * 0.006)])
            .cropped(to: extent)
        let keep = grown.applyingFilter("CIColorInvert")
        let clear = CIImage(color: .clear).cropped(to: extent)
        let holed = image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: clear,
            kCIInputMaskImageKey: keep
        ]).cropped(to: extent)

        // Spread the surrounding colours into the hole, from coarse to fine.
        var filled = holed.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(size) * 0.15)
            .unpremultiplyingAlpha()
            .settingAlphaOne(in: extent)
            .cropped(to: extent)
        for fraction in [0.06, 0.025, 0.01, 0.004] {
            let layer = holed.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(size) * fraction)
                .cropped(to: extent)
            filled = layer.composited(over: filled)
        }
        let edge = grown.clampedToExtent().applyingGaussianBlur(sigma: Double(size) * 0.003).cropped(to: extent)
        return filled.settingAlphaOne(in: extent)
            .applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: image,
                kCIInputMaskImageKey: edge
            ]).cropped(to: extent)
    }
}
