import CoreImage
import CoreGraphics
import Vision

/// A visible armpit: where it is, how big, and the colour of the skin next to it (the upper arm),
/// which darker or discoloured armpit skin is evened toward.
struct ArmpitSpot {
    var centre: CGPoint       // image pixels, bottom-left origin
    var radius: CGFloat
    var skin: CIVector        // linear RGB of the nearby arm skin
}

/// "Even armpits": evens out darker or discoloured skin in the user's armpits, keeping its texture
/// and natural shading. Only where an arm is lifted away from the body and the skin there is bare.
enum Armpits {
    private typealias Joint = VNHumanBodyPoseObservation.JointName

    /// The armpits of one body that can be seen in this photo.
    static func find(_ body: BodyInfo, faces: [FaceInfo], in image: CIImage) -> [ArmpitSpot] {
        let j = body.joints
        guard let ls = j[.leftShoulder], let rs = j[.rightShoulder] else { return [] }
        let sw = hypot(ls.x - rs.x, ls.y - rs.y)
        guard sw > 20 else { return [] }
        // The face skin is what tells skin from clothing.
        guard let face = faces.max(by: { $0.bounds.width < $1.bounds.width }) else { return [] }
        let b = face.bounds
        guard let faceSkin = average(image, CGRect(x: b.midX - b.width * 0.18, y: b.minY + b.height * 0.28,
                                                    width: b.width * 0.36, height: b.height * 0.16)) else { return [] }
        let hips = [j[.leftHip], j[.rightHip]].compactMap { $0 }
        var spots: [ArmpitSpot] = []
        for (shoulder, elbow, hip) in [(Joint.leftShoulder, Joint.leftElbow, Joint.leftHip), (.rightShoulder, .rightElbow, .rightHip)] {
            guard let s = j[shoulder], let e = j[elbow] else { continue }
            let armLength = hypot(e.x - s.x, e.y - s.y)
            guard armLength > sw * 0.3 else { continue }
            let arm = CGVector(dx: (e.x - s.x) / armLength, dy: (e.y - s.y) / armLength)
            var down = CGVector(dx: 0, dy: -1)
            if let h = j[hip] ?? hips.first {
                let d = hypot(h.x - s.x, h.y - s.y)
                if d > sw * 0.3 { down = CGVector(dx: (h.x - s.x) / d, dy: (h.y - s.y) / d) }
            }
            // A hanging arm hides the armpit: it shows once the arm is lifted well away from the body.
            let cosine = arm.dx * down.dx + arm.dy * down.dy
            guard cosine < 0.72 else { continue }
            var mid = CGVector(dx: arm.dx + down.dx, dy: arm.dy + down.dy)
            let m = hypot(mid.dx, mid.dy)
            let centre: CGPoint
            if m > 0.5 {
                // Arm out to the side: the hollow between arm and body.
                mid = CGVector(dx: mid.dx / m, dy: mid.dy / m)
                centre = CGPoint(x: s.x + mid.dx * sw * 0.3, y: s.y + mid.dy * sw * 0.3)
            } else {
                // Arm straight up: the hollow is just below the shoulder joint.
                centre = CGPoint(x: s.x + down.dx * sw * 0.22, y: s.y + down.dy * sw * 0.22)
            }
            let radius = sw * 0.16
            // The upper arm's inner skin, a little along the arm: the tone to even toward.
            let armPoint = CGPoint(x: s.x + arm.dx * armLength * 0.5 + down.dx * sw * 0.04, y: s.y + arm.dy * armLength * 0.5 + down.dy * sw * 0.04)
            guard let armSkin = average(image, CGRect(x: armPoint.x - radius * 0.45, y: armPoint.y - radius * 0.45, width: radius * 0.9, height: radius * 0.9)),
                  let pit = average(image, CGRect(x: centre.x - radius * 0.5, y: centre.y - radius * 0.5, width: radius, height: radius)) else { continue }
            // Bare skin on the arm and in the armpit (same kind of colour as the face; sleeves are not).
            // (The arm is lit differently from the face: a looser match there; the armpit must match the arm.)
            guard sameHue(armSkin, faceSkin, 0.08), sameHue(pit, faceSkin, 0.1), sameHue(pit, armSkin, 0.06),
                  lum(armSkin) > lum(faceSkin) * 0.35, lum(pit) > lum(faceSkin) * 0.12 else { continue }
            spots.append(ArmpitSpot(centre: centre, radius: radius, skin: armSkin))
        }
        return spots
    }

    /// Evens the armpit skin toward the arm's tone: darker and greyer parts are lifted, the skin's
    /// texture and the natural shadow of the fold stay (it is never painted flat).
    static func apply(_ spots: [ArmpitSpot], to input: CIImage, amount: Double) -> CIImage {
        guard amount > 0, !spots.isEmpty else { return input }
        var image = input
        let extent = input.extent
        for spot in spots {
            let c = CGPoint(x: extent.minX + spot.centre.x, y: extent.minY + spot.centre.y)
            let r = spot.radius
            let area = CGRect(x: c.x - r * 2, y: c.y - r * 2, width: r * 4, height: r * 4).intersection(extent)
            guard area.width > 2, area.height > 2 else { continue }
            let disc = CIFilter(name: "CIRadialGradient", parameters: [
                kCIInputCenterKey: CIVector(x: c.x, y: c.y), "inputRadius0": r * 0.55, "inputRadius1": r * 1.15,
                "inputColor0": CIColor(red: 1, green: 1, blue: 1), "inputColor1": CIColor(red: 0, green: 0, blue: 0)
            ])!.outputImage!.cropped(to: extent)
            // Only skin-coloured pixels (no hair of the head, no clothing edge, no background).
            let skinMask = skinKernel.apply(extent: extent, arguments: [image, spot.skin])?
                .clampedToExtent().applyingGaussianBlur(sigma: Double(max(1, r * 0.08))).cropped(to: extent) ?? disc
            let mask = disc.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: skinMask]).cropped(to: extent)
            // Evening, not painting: the skin's own pixels get a little brighter where the area is
            // darker than the arm (a gain, so pores, hairs and the fold's shading stay), and its colour
            // moves part of the way toward the arm's. Never more than +35 % light.
            let local = image.clampedToExtent().applyingGaussianBlur(sigma: Double(max(2, r * 0.35))).cropped(to: extent)
            let target = CIVector(x: spot.skin.x * 0.92, y: spot.skin.y * 0.92, z: spot.skin.z * 0.92)
            let evened = evenKernel.apply(extent: extent, arguments: [image, local, target, Float(0.45 * amount), Float(0.6 * amount)]) ?? image
            image = evened.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask])
                .cropped(to: extent)
        }
        return image
    }

    // MARK: Helpers

    private static let evenKernel = CIColorKernel(source: """
        kernel vec4 evenPit(__sample s, __sample local, vec3 target, float k, float chroma) {
            vec3 w = vec3(0.2126, 0.7152, 0.0722);
            float l = max(dot(local.rgb, w), 0.0001);
            float tl = max(dot(target, w), 0.0001);
            float gain = clamp(pow(tl / l, k), 1.0, 1.35);
            vec3 c = s.rgb * gain;
            float cl = dot(c, w);
            vec3 tc = target / tl * cl;
            c = mix(c, tc, chroma * 0.6);
            return vec4(clamp(c, 0.0, 1.0), s.a);
        }
        """)!

    private static let skinKernel = CIColorKernel(source: """
        kernel vec4 armSkin(__sample s, vec3 ref) {
            float a = s.r + s.g + s.b + 0.0001;
            float b = ref.r + ref.g + ref.b + 0.0001;
            vec2 c = vec2(s.r / a - ref.r / b, s.g / a - ref.g / b);
            float d = length(c);
            float k = 1.0 - smoothstep(0.035, 0.09, d);
            return vec4(k, k, k, 1.0);
        }
        """)!

    private static func average(_ image: CIImage, _ rect: CGRect) -> CIVector? {
        let r = rect.offsetBy(dx: image.extent.minX, dy: image.extent.minY).intersection(image.extent)
        guard r.width >= 2, r.height >= 2 else { return nil }
        let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: r)])
        var px = [Float](repeating: 0, count: 4)
        PhotoEditor.context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        return CIVector(x: CGFloat(px[0]), y: CGFloat(px[1]), z: CGFloat(px[2]))
    }

    private static func lum(_ v: CIVector) -> CGFloat { 0.2126 * v.x + 0.7152 * v.y + 0.0722 * v.z }

    private static func sameHue(_ a: CIVector, _ b: CIVector, _ limit: CGFloat) -> Bool {
        let sa = a.x + a.y + a.z + 0.0001, sb = b.x + b.y + b.z + 0.0001
        return hypot(a.x / sa - b.x / sb, a.y / sa - b.y / sb) < limit
    }
}
