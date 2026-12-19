import CoreImage
import Foundation
import Vision

/// What MyTune keeps of one face to tell people apart: Vision's feature print of the face,
/// straightened and cut out the same way every time (and of its mirror image, so a face turned
/// left matches the same face turned right), plus the average colour of the hair beside the face
/// and of the clothes below it. Numbers only; never a photo. Stays on the phone.
struct FaceSignature {
    var print: VNFeaturePrintObservation
    var mirrored: VNFeaturePrintObservation?
    /// Average colour (sRGB 0...1) beside the face (hair), when there is enough of the person there.
    var hair: SIMD3<Float>?
    /// Average colour below the chin (clothes). Only compared within one set of photos.
    var clothes: SIMD3<Float>?
    /// Face width in pixels: tiny faces get less trust.
    var width: Float

    /// How different two faces look (lower is more alike); the closer of straight and mirrored.
    func distance(to other: FaceSignature) -> Float {
        var d = FacePrints.distance(print, other.print)
        if let m = other.mirrored { d = min(d, FacePrints.distance(print, m)) }
        if let m = mirrored { d = min(d, FacePrints.distance(m, other.print)) }
        return d
    }

    static func colourDistance(_ a: SIMD3<Float>?, _ b: SIMD3<Float>?) -> Float? {
        guard let a, let b else { return nil }
        let d = a - b
        return (d * d).sum().squareRoot()
    }

    // MARK: Storage

    func archived() -> Data? {
        guard let p = FacePrints.archive(print) else { return nil }
        var dict: [String: Any] = ["p": p, "w": width]
        if let mirrored, let m = FacePrints.archive(mirrored) { dict["m"] = m }
        if let hair { dict["h"] = [hair.x, hair.y, hair.z] }
        return try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    }

    init(print: VNFeaturePrintObservation, mirrored: VNFeaturePrintObservation?, hair: SIMD3<Float>?, clothes: SIMD3<Float>?, width: Float) {
        self.print = print
        self.mirrored = mirrored
        self.hair = hair
        self.clothes = clothes
        self.width = width
    }

    init?(archive data: Data) {
        guard let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let p = (dict["p"] as? Data).flatMap(FacePrints.unarchive) else { return nil }
        print = p
        mirrored = (dict["m"] as? Data).flatMap(FacePrints.unarchive)
        if let h = dict["h"] as? [Float], h.count == 3 { hair = SIMD3(h[0], h[1], h[2]) }
        width = dict["w"] as? Float ?? 100
    }
}

extension FacePrints {
    /// Straightened (eyes level), centred on the eyes, sized by the eye distance, grey.
    private static func alignedCrop(of face: FaceInfo, in image: CIImage, mirror: Bool) -> CGImage? {
        func centre(_ pts: [CGPoint]) -> CGPoint? {
            pts.isEmpty ? nil : CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
        }
        let b = face.bounds
        var l = centre(face.leftEye) ?? CGPoint(x: b.minX + b.width * 0.3, y: b.minY + b.height * 0.62)
        var r = centre(face.rightEye) ?? CGPoint(x: b.minX + b.width * 0.7, y: b.minY + b.height * 0.62)
        if l.x > r.x { swap(&l, &r) }
        let mid = CGPoint(x: (l.x + r.x) / 2, y: (l.y + r.y) / 2)
        let angle = atan2(r.y - l.y, r.x - l.x)
        // From the side the eyes are close together: never size the crop smaller than the face allows.
        let eyes = max(hypot(r.x - l.x, r.y - l.y), b.width * 0.3)
        let side = eyes * 2.6
        var t = CGAffineTransform(translationX: -mid.x, y: -mid.y).concatenating(CGAffineTransform(rotationAngle: -angle))
        if mirror { t = t.concatenating(CGAffineTransform(scaleX: -1, y: 1)) }
        t = t.concatenating(CGAffineTransform(scaleX: 224 / side, y: 224 / side))
            .concatenating(CGAffineTransform(translationX: 112, y: 112 + 224 * 0.12))
        let out = image.clampedToExtent().transformed(by: t)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        return PhotoEditor.context.createCGImage(out, from: CGRect(x: 0, y: 0, width: 224, height: 224))
    }

    private static func featurePrint(_ cg: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFill
        do { try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request]) } catch {
            Diag.error("face print", error)
            return nil
        }
        return request.results?.first
    }

    /// The signature of one face. `mask` is the person's outline (for the hair and clothes colours).
    static func signature(of face: FaceInfo, in image: CGImage, mask: MaskBitmap?) -> FaceSignature? {
        let source = CIImage(cgImage: image)
        guard let crop = alignedCrop(of: face, in: source, mirror: false), let print = featurePrint(crop) else { return nil }
        let mirrored = alignedCrop(of: face, in: source, mirror: true).flatMap(featurePrint)
        let b = face.bounds
        let hairRects = [CGRect(x: b.minX - b.width * 0.3, y: b.minY + b.height * 0.05, width: b.width * 0.24, height: b.height * 0.6),
                         CGRect(x: b.maxX + b.width * 0.06, y: b.minY + b.height * 0.05, width: b.width * 0.24, height: b.height * 0.6),
                         CGRect(x: b.minX + b.width * 0.2, y: b.maxY + b.height * 0.02, width: b.width * 0.6, height: b.height * 0.18)]
        let clothesRect = CGRect(x: b.midX - b.width * 0.6, y: b.minY - b.height * 1.4, width: b.width * 1.2, height: b.height * 0.9)
        return FaceSignature(print: print, mirrored: mirrored,
                             hair: averageColour(in: hairRects, of: source, mask: mask),
                             clothes: averageColour(in: [clothesRect], of: source, mask: mask),
                             width: Float(b.width))
    }

    /// Average colour of the person's pixels in the rects (nil when there are too few).
    private static func averageColour(in rects: [CGRect], of image: CIImage, mask: MaskBitmap?) -> SIMD3<Float>? {
        var sum = SIMD3<Float>(0, 0, 0)
        var count: Float = 0
        for rect in rects {
            let r = rect.intersection(image.extent).integral
            guard r.width >= 2, r.height >= 2 else { continue }
            // Sample at most ~40 x 40 points.
            let step = max(1, Int(max(r.width, r.height) / 40))
            let small = image.cropped(to: r)
            guard let bitmap = RGBABitmap(image: small, extent: r) else { continue }
            var y = 0
            while y < bitmap.height {
                var x = 0
                while x < bitmap.width {
                    let point = CGPoint(x: r.minX + CGFloat(x) + 0.5, y: r.maxY - CGFloat(y) - 0.5)
                    if mask?.contains(point) ?? true {
                        let i = (y * bitmap.width + x) * 4
                        sum += SIMD3(Float(bitmap.pixels[i]), Float(bitmap.pixels[i + 1]), Float(bitmap.pixels[i + 2])) / 255
                        count += 1
                    }
                    x += step
                }
                y += step
            }
        }
        return count >= 12 ? sum / count : nil
    }
}

/// Finds the same people across a set of photos and picks out the user.
/// Careful by design: it only says "this is you" when it is sure; otherwise it asks.
enum FaceMatch {
    /// Faces closer than this are the same person on their own.
    static let sameFace: Float = 0.42
    /// Closer than this, the same person when hair and clothes agree too (same day, same outfit).
    static let sameWithLook: Float = 0.56
    /// Colour distances (0...1.7) under which hair / clothes count as the same.
    static let sameHair: Float = 0.16
    static let sameClothes: Float = 0.14
    /// The user's face: sure under this (with matching hair), worth asking about under `maybeMe`.
    static let sureMe: Float = 0.47
    static let maybeMe: Float = 0.58

    struct Face {
        var photo: Int
        var signature: FaceSignature
    }

    enum Me: Equatable { case sure, maybe, no }

    /// Groups the faces into people: the same person never twice in one photo.
    static func cluster(_ faces: [Face]) -> [Int] {
        var parent = Array(faces.indices)
        func root(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        var pairs: [(Float, Int, Int)] = []
        for i in faces.indices {
            for j in faces.indices where j > i && faces[i].photo != faces[j].photo {
                let a = faces[i].signature, b = faces[j].signature
                let d = a.distance(to: b)
                let hair = FaceSignature.colourDistance(a.hair, b.hair)
                let clothes = FaceSignature.colourDistance(a.clothes, b.clothes)
                if let hair, hair > sameHair * 1.6 { continue }   // clearly different hair: never the same
                if d < sameFace || (d < sameWithLook && (hair ?? 1) < sameHair && (clothes ?? 1) < sameClothes) {
                    pairs.append((d, i, j))
                }
            }
        }
        // Closest pairs first; never join two groups that share a photo.
        var photosOf: [Int: Set<Int>] = Dictionary(uniqueKeysWithValues: faces.indices.map { ($0, [faces[$0].photo]) })
        for (_, i, j) in pairs.sorted(by: { $0.0 < $1.0 }) {
            let a = root(i), b = root(j)
            guard a != b, photosOf[a]!.isDisjoint(with: photosOf[b]!) else { continue }
            parent[b] = a
            photosOf[a]!.formUnion(photosOf[b]!)
        }
        // Number the groups 0, 1, 2… in order of first appearance.
        var ids: [Int: Int] = [:]
        return faces.indices.map { i in
            let r = root(i)
            if let id = ids[r] { return id }
            ids[r] = ids.count
            return ids[r]!
        }
    }

    /// How sure each face is the user, from the user's saved faces (and the faces they said
    /// are not them). Only the best face of a photo can be the user.
    static func me(_ faces: [Face], mine: [FaceSignature], notMine: [FaceSignature]) -> [Me] {
        guard !mine.isEmpty else { return faces.map { _ in .no } }
        let hairs = mine.compactMap(\.hair)
        // How far each face's hair colour is from the user's (nil: unknown).
        let hairDistance: [Float?] = faces.map { face in
            guard let h = face.signature.hair, !hairs.isEmpty else { return nil }
            return hairs.compactMap { FaceSignature.colourDistance(h, $0) }.min()
        }
        let scores: [Float] = faces.map { face in
            let d = mine.map { face.signature.distance(to: $0) }.sorted()
            // The closest, softened by the next closest when there are several saved faces.
            var score = d.count > 2 ? d[0] * 0.7 + d[1] * 0.3 : d[0]
            if let h = face.signature.hair, !hairs.isEmpty {
                let hd = hairs.map { FaceSignature.colourDistance(h, $0)! }.min()!
                if hd > sameHair * 1.6 { score += 0.3 }          // different hair: not the user
                else if hd < sameHair * 0.6 { score -= 0.02 }
            }
            // Closer to someone the user said is not them: not the user.
            if let notMe = notMine.map({ face.signature.distance(to: $0) }).min(), notMe < d[0] - 0.02 { score += 0.3 }
            // A tiny face is too uncertain to be sure about.
            if face.signature.width < 60 { score += 0.05 }
            return score
        }
        return faces.indices.map { i in
            let others = faces.indices.filter { $0 != i && faces[$0].photo == faces[i].photo }
            let best = others.allSatisfy { scores[$0] > scores[i] }
            guard best else { return .no }
            let margin = others.map { scores[$0] - scores[i] }.min() ?? 1
            // Sure only when nothing speaks against it: with someone else in the photo, the hair must
            // match too, and nobody else's hair may match clearly better. Otherwise MyTune asks.
            var doubt = false
            if !others.isEmpty, let mine = hairDistance[i] {
                if mine > sameHair { doubt = true }
                if others.contains(where: { j in hairDistance[j].map { $0 < mine - 0.04 } ?? false }) { doubt = true }
            }
            if scores[i] < sureMe && margin > 0.04 && !doubt { return .sure }
            if scores[i] < maybeMe { return .maybe }
            return .no
        }
    }

    /// The groups (from `cluster`) that are the user: `sure` ones (MyTune is certain) and
    /// `maybe` ones (MyTune asks). With nothing saved yet, the person in most photos is a maybe.
    static func meGroups(_ faces: [Face], groups: [Int], me: [Me], photoCount: Int) -> (sure: Set<Int>, maybe: Set<Int>) {
        let sure = Set(faces.indices.filter { me[$0] == .sure }.map { groups[$0] })
        if !sure.isEmpty { return (sure, []) }
        let maybe = Set(faces.indices.filter { me[$0] == .maybe }.map { groups[$0] })
        if !maybe.isEmpty { return ([], maybe) }
        let ids = Set(groups)
        func photos(_ g: Int) -> Int { Set(faces.indices.filter { groups[$0] == g }.map { faces[$0].photo }).count }
        if let g = ids.max(by: { photos($0) < photos($1) }), photos(g) * 2 > photoCount || ids.count == 1 { return ([], [g]) }
        return ([], [])
    }
}
