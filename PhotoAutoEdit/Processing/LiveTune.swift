import CoreImage
import Foundation
import Vision
import simd

/// Live Photos, version 1: the face, skin, make-up and light tools on every frame of the movie.
///
/// Stable by design: the face shape is measured once, on the key photo, where it is sharp. In each
/// movie frame MyTune only follows how the face moved (shift, size, turn), smoothed over time, and
/// carries the key photo's face outline along. So a reshaped nose or jaw never wobbles from frame
/// to frame. Only the eyes and lips follow the frame itself (blinks, a smile), also smoothed.
/// Body tools and erasing are not part of Live yet: they are left out of the movie.
enum LiveTune {
    /// The tools that work on every frame: face, make-up and the light look (not body, not erase,
    /// not background blur or straightening, which need the person's outline frame by frame).
    static func liveRecipe(_ recipe: EditRecipe) -> (recipe: EditRecipe, leftOut: [EditFeature]) {
        var r = recipe
        var leftOut: [EditFeature] = []
        for f in EditFeature.allCases where !isLive(f) {
            if recipe.isActive(f) { leftOut.append(f) }
            r[f] = FeatureSetting(enabled: false, amount: f.isSwitchOnly ? r[f].amount : 0, option: r[f].option)
        }
        return (r, leftOut)
    }

    static func isLive(_ feature: EditFeature) -> Bool {
        switch feature.group {
        case .face, .makeup: return true
        case .body: return false
        case .background: return [.exposure, .warmth, .contrast, .saturation, .highlights, .shadows, .sharpness, .vignette].contains(feature)
        }
    }
}

/// A similarity transform (shift, uniform scale, turn) in image pixels.
struct FaceMotion: Equatable {
    var scale: CGFloat = 1
    var angle: CGFloat = 0
    var tx: CGFloat = 0
    var ty: CGFloat = 0

    var affine: CGAffineTransform {
        let c = cos(angle) * scale, s = sin(angle) * scale
        return CGAffineTransform(a: c, b: s, c: -s, d: c, tx: tx, ty: ty)
    }

    /// The best similarity from `from` to `to` (least squares, Umeyama in 2-D).
    static func fit(from: [CGPoint], to: [CGPoint]) -> (FaceMotion, residual: CGFloat)? {
        let n = min(from.count, to.count)
        guard n >= 3 else { return nil }
        let a = Array(from.prefix(n)), b = Array(to.prefix(n))
        let ca = CGPoint(x: a.map(\.x).reduce(0, +) / CGFloat(n), y: a.map(\.y).reduce(0, +) / CGFloat(n))
        let cb = CGPoint(x: b.map(\.x).reduce(0, +) / CGFloat(n), y: b.map(\.y).reduce(0, +) / CGFloat(n))
        var sxx: CGFloat = 0, sxy: CGFloat = 0, varA: CGFloat = 0
        for i in 0..<n {
            let ax = a[i].x - ca.x, ay = a[i].y - ca.y, bx = b[i].x - cb.x, by = b[i].y - cb.y
            sxx += ax * bx + ay * by
            sxy += ax * by - ay * bx
            varA += ax * ax + ay * ay
        }
        guard varA > 1e-6 else { return nil }
        let angle = atan2(sxy, sxx)
        let scale = hypot(sxx, sxy) / varA
        let c = cos(angle) * scale, s = sin(angle) * scale
        let tx = cb.x - (c * ca.x - s * ca.y), ty = cb.y - (s * ca.x + c * ca.y)
        let m = FaceMotion(scale: scale, angle: angle, tx: tx, ty: ty)
        var err: CGFloat = 0
        for i in 0..<n { let p = a[i].applying(m.affine); err += hypot(p.x - b[i].x, p.y - b[i].y) }
        return (m, err / CGFloat(n))
    }

    func blended(toward next: FaceMotion, _ k: CGFloat) -> FaceMotion {
        FaceMotion(scale: scale + (next.scale - scale) * k, angle: angle + (next.angle - angle) * k,
                   tx: tx + (next.tx - tx) * k, ty: ty + (next.ty - ty) * k)
    }
}

/// Follows the edited face through the frames of a Live Photo's movie.
///
/// Two ways: `measure` every frame first, then `analysis(at:)` (smoothed both ways in time, so the
/// edit never lags behind the face: the app), or `analysis(for:)` frame by frame (smoothed over the
/// frames so far: the Photos extension, which gets the frames one at a time).
final class LiveFaceTracker {
    /// The key photo's analysis at the movie's frame size.
    let key: PhotoAnalysis
    /// Per frame: the face's motion from the key photo (nil: not found) and the main face's eyes and lips.
    private var raw: [[FaceMotion?]] = []
    private var rawParts: [[[CGPoint]]?] = []
    private var smooth: [[FaceMotion]] = []
    private var causal: [FaceMotion]
    private var causalParts: [[CGPoint]]?
    private var causalStarted = false
    /// Frames where the face could not be found (the motion around them is used).
    private(set) var lostFrames = 0

    /// - Parameters:
    ///   - keyAnalysis: the key photo's analysis (the same one the still edit used).
    ///   - frameSize: the movie's frame size (upright).
    ///   - keyImage: the key photo at the movie's frame size (lines the key photo up with the
    ///     movie picture to picture; without it, by face points).
    init(keyAnalysis: PhotoAnalysis, frameSize: CGSize, keyImage: CGImage? = nil) {
        self.keyImage = keyImage
        // The movie shows the same picture as the key photo, smaller: scale it over, centred.
        let s = min(frameSize.width / keyAnalysis.size.width, frameSize.height / keyAnalysis.size.height)
        var k = keyAnalysis.scaled(by: s)
        let dx = (frameSize.width - k.size.width) / 2, dy = (frameSize.height - k.size.height) / 2
        k = k.transformed(by: CGAffineTransform(translationX: dx, y: dy), size: frameSize)
        key = k
        causal = key.faces.map { _ in FaceMotion() }
    }

    static func anchors(_ f: FaceInfo) -> [CGPoint] {
        // Points that move with the head, not with the expression.
        f.contour + f.nose + f.leftBrow + f.rightBrow + [f.leftEye.center, f.rightEye.center]
    }

    /// The first frame: every later frame is lined up against it, picture to picture (much steadier
    /// than face points found anew in every frame), and the key photo is placed on it once.
    private var reference: CGImage?
    private var keyToReference: [FaceMotion?] = []
    private let keyImage: CGImage?

    /// How each key face moved to reach this frame (nil where it wasn't found), and the main face's
    /// eyes, lips and pupils as seen in the frame.
    private func observe(_ frame: CGImage, near guess: [FaceMotion]) -> ([FaceMotion?], [[CGPoint]]?) {
        let (byPoints, parts) = observeByPoints(frame, near: guess)
        guard let reference else {
            reference = frame
            keyToReference = byPoints
            // Key photo onto the first frame, picture to picture, where the key photo is known.
            if let keyImage {
                for (i, keyFace) in key.faces.enumerated() {
                    let box = keyFace.bounds.insetBy(dx: -keyFace.bounds.width * 0.3, dy: -keyFace.bounds.height * 0.3)
                    if let h = Self.register(keyImage, to: frame, around: box),
                       let (m, _) = FaceMotion.fit(from: Self.anchors(keyFace), to: Self.anchors(keyFace).map { Self.apply(h, $0) }) {
                        keyToReference[i] = m
                    }
                }
            }
            return (keyToReference, parts)
        }
        // Picture to picture: the face area of this frame against the first frame.
        var motions: [FaceMotion?] = []
        for (i, keyFace) in key.faces.enumerated() {
            guard keyToReference.indices.contains(i), let toRef = keyToReference[i] else { motions.append(byPoints[i]); continue }
            let refBox = keyFace.bounds.applying(toRef.affine).insetBy(dx: -keyFace.bounds.width * 0.3, dy: -keyFace.bounds.height * 0.3)
            if let h = Self.register(reference, to: frame, around: refBox) {
                let refPoints = Self.anchors(keyFace).map { $0.applying(toRef.affine) }
                let moved = refPoints.map { Self.apply(h, $0) }
                if let (m, _) = FaceMotion.fit(from: Self.anchors(keyFace), to: moved) { motions.append(m); continue }
            }
            motions.append(byPoints[i])
        }
        return (motions, parts)
    }

    /// Where the picture inside `box` (reference pixels, bottom-left origin) went in `frame`: a
    /// homography from reference pixels to frame pixels. Both pictures are cut to the box first
    /// (Vision lines up whole pictures only), so only the face area counts.
    private static func register(_ reference: CGImage, to frame: CGImage, around box: CGRect) -> Homography? {
        let full = CGRect(x: 0, y: 0, width: reference.width, height: reference.height)
        // Vision needs enough picture to line up reliably: at least 360 pixels each way.
        let side = min(min(full.width, full.height), max(360, box.width, box.height))
        var r = CGRect(x: box.midX - max(side, box.width) / 2, y: box.midY - max(side, box.height) / 2,
                       width: max(side, box.width), height: max(side, box.height))
        r.origin.x = min(max(0, r.minX), full.width - r.width)
        r.origin.y = min(max(0, r.minY), full.height - r.height)
        r = r.intersection(full).integral
        guard r.width > 24, r.height > 24, frame.width == reference.width, frame.height == reference.height else { return nil }
        let topLeft = CGRect(x: r.minX, y: full.height - r.maxY, width: r.width, height: r.height)
        guard let a = reference.cropping(to: topLeft), let b = frame.cropping(to: topLeft) else { return nil }
        let request = VNHomographicImageRegistrationRequest(targetedCGImage: b, options: [:])
        let handler = VNImageRequestHandler(cgImage: a, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil,
              let result = request.results?.first as? VNImageHomographicAlignmentObservation else { return nil }
        // Vision's matrix takes the targeted (frame) picture onto the reference: turned round here.
        return Homography(matrix: result.warpTransform.inverse, origin: r.origin)
    }

    struct Homography {
        var matrix: simd_float3x3
        var origin: CGPoint
    }

    private static func apply(_ h: Homography, _ p: CGPoint) -> CGPoint {
        let v = h.matrix * SIMD3<Float>(Float(p.x - h.origin.x), Float(p.y - h.origin.y), 1)
        return CGPoint(x: CGFloat(v.x / v.z) + h.origin.x, y: CGFloat(v.y / v.z) + h.origin.y)
    }

    private func observeByPoints(_ frame: CGImage, near guess: [FaceMotion]) -> ([FaceMotion?], [[CGPoint]]?) {
        let found = Self.detect(frame)
        var motions: [FaceMotion?] = []
        var parts: [[CGPoint]]?
        for (i, keyFace) in key.faces.enumerated() {
            let predicted = keyFace.bounds.applying(guess[i].affine)
            let face = found.min { a, b in
                hypot(a.bounds.midX - predicted.midX, a.bounds.midY - predicted.midY) < hypot(b.bounds.midX - predicted.midX, b.bounds.midY - predicted.midY)
            }
            guard let face, hypot(face.bounds.midX - predicted.midX, face.bounds.midY - predicted.midY) < predicted.width * 0.8,
                  let (m, residual) = FaceMotion.fit(from: Self.anchors(keyFace), to: Self.anchors(face)),
                  residual < keyFace.bounds.width * 0.08 else {
                motions.append(nil); continue
            }
            motions.append(m)
            if i == 0 { parts = [face.leftEye, face.rightEye, face.innerLips, face.outerLips, face.leftPupil, face.rightPupil] }
        }
        if motions.contains(where: { $0 == nil }) { lostFrames += 1 }
        return (motions, parts)
    }

    // MARK: Two passes (the app)

    func measure(_ frame: CGImage) {
        let guess = raw.last.map { last in last.enumerated().map { $1 ?? (smoothGuess(index: $0)) } } ?? key.faces.map { _ in FaceMotion() }
        let (m, p) = observe(frame, near: guess)
        raw.append(m)
        rawParts.append(p)
    }

    private func smoothGuess(index face: Int) -> FaceMotion {
        raw.reversed().lazy.compactMap { $0[face] }.first ?? FaceMotion()
    }

    var measuredFrames: Int { raw.count }

    /// Smooths the measured motion over time, centred (no lag): a Gaussian over ±3 frames;
    /// frames where the face was lost take their neighbours' motion.
    func finishMeasuring() {
        let n = raw.count
        smooth = Array(repeating: key.faces.map { _ in FaceMotion() }, count: n)
        for f in key.faces.indices {
            for i in 0..<n {
                // A weighted straight-line fit over ±3 frames, read at frame i: follows steady movement
                // without lagging (also at the first and last frames) and evens out the jitter.
                var w = [CGFloat](), t = [CGFloat](), vals = [[CGFloat]]()
                for j in max(0, i - 3)...min(n - 1, i + 3) {
                    guard let m = raw[j][f] else { continue }
                    w.append(exp(-CGFloat((j - i) * (j - i)) / 4.5)); t.append(CGFloat(j - i))
                    vals.append([m.scale, m.angle, m.tx, m.ty])
                }
                let wsum = w.reduce(0, +)
                var acc = FaceMotion(scale: 0, angle: 0, tx: 0, ty: 0)
                if wsum > 0 {
                    let tm = zip(w, t).map { $0 * $1 }.reduce(0, +) / wsum
                    let tt = zip(w, t).map { $0 * ($1 - tm) * ($1 - tm) }.reduce(0, +)
                    var out = [CGFloat](repeating: 0, count: 4)
                    for k in 0..<4 {
                        let vm = zip(w, vals).map { $0 * $1[k] }.reduce(0, +) / wsum
                        let slope = tt > 1e-6 ? zip(zip(w, t), vals).map { $0.0 * ($0.1 - tm) * ($1[k] - vm) }.reduce(0, +) / tt : 0
                        out[k] = vm + slope * (0 - tm)
                    }
                    acc = FaceMotion(scale: out[0] * wsum, angle: out[1] * wsum, tx: out[2] * wsum, ty: out[3] * wsum)
                }
                if wsum > 0 {
                    smooth[i][f] = FaceMotion(scale: acc.scale / wsum, angle: acc.angle / wsum, tx: acc.tx / wsum, ty: acc.ty / wsum)
                } else {
                    // Lost for a while: the nearest frame that has it.
                    let near = (0..<n).filter { raw[$0][f] != nil }.min { abs($0 - i) < abs($1 - i) }
                    smooth[i][f] = near.flatMap { raw[$0][f] } ?? FaceMotion()
                }
            }
        }
    }

    /// The analysis for measured frame `i` (after `finishMeasuring`).
    func analysis(at i: Int) -> PhotoAnalysis {
        guard smooth.indices.contains(i) else { return key }
        // Eyes and lips: this frame's own, averaged with its neighbours (a blink still shows).
        var parts: [[CGPoint]]?
        let near = (max(0, i - 1)...min(rawParts.count - 1, i + 1)).compactMap { rawParts[$0] }
        if let mine = rawParts[i] {
            parts = mine.indices.map { k in
                let same = near.map { $0[k] }.filter { $0.count == mine[k].count }
                guard same.count > 1 else { return mine[k] }
                return mine[k].indices.map { p in
                    CGPoint(x: same.map { $0[p].x }.reduce(0, +) / CGFloat(same.count), y: same.map { $0[p].y }.reduce(0, +) / CGFloat(same.count))
                }
            }
        }
        return build(smooth[i], parts: parts)
    }

    // MARK: One pass (the Photos extension)

    /// The analysis for the next frame, from the frames so far.
    func analysis(for frame: CGImage) -> PhotoAnalysis {
        let (m, p) = observe(frame, near: causal)
        for i in causal.indices {
            guard let new = m[i] else { continue }
            causal[i] = causalStarted ? causal[i].blended(toward: new, 0.6) : new
        }
        if let p {
            if let old = causalParts, old.count == p.count {
                causalParts = zip(old, p).map { o, n in
                    o.count == n.count ? zip(o, n).map { CGPoint(x: $0.x + ($1.x - $0.x) * 0.6, y: $0.y + ($1.y - $0.y) * 0.6) } : n
                }
            } else { causalParts = p }
        }
        causalStarted = true
        return build(causal, parts: causalParts)
    }

    // MARK: Building

    private func build(_ motions: [FaceMotion], parts: [[CGPoint]]?) -> PhotoAnalysis {
        var result = key
        for i in result.faces.indices where motions.indices.contains(i) {
            result.faces[i] = PhotoAnalysis.moved(key.faces[i], by: motions[i].affine)
        }
        if let parts, parts.count == 6, !result.faces.isEmpty {
            if parts[0].count >= 6 { result.faces[0].leftEye = parts[0] }
            if parts[1].count >= 6 { result.faces[0].rightEye = parts[1] }
            if parts[2].count > 2 { result.faces[0].innerLips = parts[2] }
            if parts[3].count > 2 { result.faces[0].outerLips = parts[3] }
            if !parts[4].isEmpty { result.faces[0].leftPupil = parts[4] }
            if !parts[5].isEmpty { result.faces[0].rightPupil = parts[5] }
        }
        // The outlines move with the main face.
        if let m = motions.first {
            let frame = CGRect(origin: .zero, size: key.size)
            result.personMask = key.personMask?.transformed(by: m.affine).cropped(to: frame)
            result.mainPersonMask = key.mainPersonMask?.transformed(by: m.affine).cropped(to: frame)
            result.otherPeopleMask = key.otherPeopleMask?.transformed(by: m.affine).cropped(to: frame)
        }
        return result
    }

    private static func detect(_ cg: CGImage) -> [FaceInfo] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
        try? handler.perform([request])
        let size = CGSize(width: cg.width, height: cg.height)
        return (request.results ?? []).compactMap { PhotoAnalysis.faceInfo($0, size: size) }
    }
}

extension LiveTune {
    /// Edits one movie frame with the tracked analysis (face, make-up and light only).
    static func render(_ frame: CIImage, analysis: PhotoAnalysis, recipe: EditRecipe) -> CIImage {
        // A Live Photo gets face edits only. Those move freely (a hair of the background right at the
        // jaw moves along, smoothly), never against the person outline: an outline that is a pixel
        // off from frame to frame made a slimmer jawline flicker at its edge.
        var faceOnly = analysis
        faceOnly.personBitmap = nil
        // A small face in the movie (under about 150 pixels) can only be followed to a pixel or two:
        // its shape edits are gentler there, so they never jitter (colour and skin stay as they are).
        var gentle = recipe
        if let fw = analysis.faces.map({ $0.bounds.width }).max(), fw < 150 {
            let k = min(1, max(0.35, (fw - 40) / 110))
            for f in EditFeature.allCases where f.isShape && f.group == .face { gentle[f].amount *= k }
        }
        return PhotoEditor.render(frame, analysis: faceOnly, recipe: gentle)
    }
}
