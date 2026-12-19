import CoreGraphics
import Vision

/// Turns the shape sliders (face width, waist, …) into liquify moves. Each move grabs
/// the real outline of the body or face (found by the on-device AI) and pulls it in
/// or pushes it out. Nothing is zoomed. Bottom-left image pixels.
/// Slider values are -1...1: plus means bigger, wider or longer.
enum Reshaper {
    static func plan(for analysis: PhotoAnalysis, recipe: EditRecipe) -> WarpPlan {
        var plan = WarpPlan()
        plan.mask = analysis.personBitmap
        if recipe.isGroupEnabled(.face) {
            for face in analysis.faces {
                plan.ops += faceOps(face, recipe: recipe, mask: analysis.personBitmap)
            }
        }
        if recipe.isGroupEnabled(.body), let body = analysis.mainBody {
            let mask = analysis.personBitmap
            plan.ops += waist(body, mask: mask, value: recipe.amount(.waist))
            plan.ops += shoulders(body, mask: mask, value: recipe.amount(.shoulders))
            plan.ops += arms(body, mask: mask, value: recipe.amount(.arms))
            plan.ops += hips(body, mask: mask, value: recipe.amount(.hips))
            plan.legs = legs(body, analysis: analysis, amount: recipe.amount(.lengthenLegs))
        }
        return plan
    }

    // MARK: Face

    private static func faceOps(_ face: FaceInfo, recipe: EditRecipe, mask: MaskBitmap?) -> [WarpOp] {
        var ops: [WarpOp] = []
        let fw = face.bounds.width, fh = face.bounds.height
        let centreX = face.contour.isEmpty ? face.bounds.midX : face.contour.center.x
        let chin = face.contour.min(by: { $0.y < $1.y }) ?? CGPoint(x: face.bounds.midX, y: face.bounds.minY)
        func value(_ feature: EditFeature) -> CGFloat { CGFloat(recipe.amount(feature)) }

        /// The face outline's x position at a height, on one side (-1 left, +1 right).
        func sideX(atY y: CGFloat, side: CGFloat) -> CGFloat {
            let points = face.contour.filter { ($0.x - centreX) * side > 0 }
            if let x = outlineX(points, atY: y) { return x }
            return side < 0 ? face.bounds.minX + fw * 0.06 : face.bounds.maxX - fw * 0.06
        }

        // Face size: scale the whole face around its centre, fading out into hair and neck.
        let size = value(.faceSize)
        if size != 0 {
            let centre = CGPoint(x: centreX, y: face.bounds.midY - fh * 0.05)
            ops.append(WarpOp(kind: .magnify(strength: 0.2 * size), center: centre,
                              reachInside: max(fw, fh) * 0.5, reachOutside: 0, reachAlong: 0))
        }

        // Face width: move cheeks and jaw sideways.
        let width = value(.faceWidth)
        if width != 0 {
            for (level, share) in [(0.2, 1.0), (0.45, 0.85), (0.68, 0.5)] as [(CGFloat, CGFloat)] {
                let y = chin.y + fh * level
                for side in [-1, 1] as [CGFloat] {
                    ops.append(.pull(CGPoint(x: sideX(atY: y, side: side), y: y), toward: CGVector(dx: -side, dy: 0),
                                     by: -width * fw * 0.06 * share,
                                     inside: fw * 0.12, outside: fw * 0.16, along: fh * 0.12))
                }
            }
        }

        // Face height: chin down and hairline up (longer), or both towards the middle (shorter).
        let height = value(.faceHeight)
        if height != 0 {
            ops.append(.pull(chin, toward: CGVector(dx: 0, dy: -1), by: height * fh * 0.07,
                             inside: fh * 0.3, outside: fh * 0.25, along: fw * 0.45))
            let top = CGPoint(x: centreX, y: face.bounds.maxY)
            ops.append(.pull(top, toward: CGVector(dx: 0, dy: 1), by: height * fh * 0.06,
                             inside: fh * 0.35, outside: fh * 0.3, along: fw * 0.55))
        }

        // Jawline: pull the jaw corners in and up for a sharper line (or out for softer).
        let jaw = value(.jawline)
        if jaw != 0 {
            let y = chin.y + fh * 0.22
            for side in [-1, 1] as [CGFloat] {
                ops.append(.pull(CGPoint(x: sideX(atY: y, side: side), y: y), toward: CGVector(dx: -side, dy: 0.45),
                                 by: jaw * fw * 0.08,
                                 inside: fw * 0.08, outside: fw * 0.1, along: fh * 0.09))
            }
        }

        // Chin: move the chin tip down (longer) or up (shorter).
        let chinValue = value(.chin)
        if chinValue != 0 {
            ops.append(.pull(chin, toward: CGVector(dx: 0, dy: -1), by: chinValue * fh * 0.07,
                             inside: fh * 0.15, outside: fh * 0.18, along: fw * 0.22))
        }

        // Double chin: lift the soft area under the jaw up towards the chin and pull its sides in
        // (slimmer), or let it hang lower and wider (fuller). Minus = slimmer.
        let doubleChin = value(.doubleChin)
        if doubleChin != 0 {
            let under = CGPoint(x: chin.x, y: chin.y - fh * 0.1)
            ops.append(.pull(under, toward: CGVector(dx: 0, dy: -1), by: doubleChin * fh * 0.07,
                             inside: fh * 0.14, outside: fh * 0.16, along: fw * 0.3))
            for side in [-1, 1] as [CGFloat] {
                let y = chin.y - fh * 0.04
                let x = chin.x + side * fw * 0.24
                ops.append(.pull(CGPoint(x: x, y: y), toward: CGVector(dx: -side, dy: 0.5),
                                 by: -doubleChin * fw * 0.045,
                                 inside: fw * 0.1, outside: fw * 0.12, along: fh * 0.12))
            }
        }

        // Forehead: move the hairline up (longer) or down (shorter).
        let forehead = value(.forehead)
        if forehead != 0 {
            let browY = ([face.leftEye, face.rightEye].flatMap { $0 }.map(\.y).max() ?? face.bounds.midY) + fh * 0.08
            let hairline = CGPoint(x: centreX, y: max(browY + fh * 0.15, face.bounds.maxY))
            ops.append(.pull(hairline, toward: CGVector(dx: 0, dy: 1), by: forehead * fh * 0.08,
                             inside: (hairline.y - browY) * 0.7, outside: fh * 0.25, along: fw * 0.45))
        }

        // Eye size: magnify or shrink just the eyes.
        let eyes = value(.eyeSize)
        if eyes != 0 {
            for eye in [face.leftEye, face.rightEye] where eye.count > 2 {
                let box = eye.boundingBox
                ops.append(WarpOp(kind: .magnify(strength: 0.42 * eyes), center: box.center,
                                  reachInside: max(box.width * 0.62, 2), reachOutside: 0, reachAlong: 0))
            }
        }

        // Nose width and length.
        if face.nose.count > 2 {
            let box = face.nose.boundingBox
            let noseWidth = value(.noseWidth)
            if noseWidth != 0 {
                // The nose wings (most of the width) and, more gently, the middle of the nose.
                let bw = max(box.width, fw * 0.18)
                for (level, share) in [(0.25, 1.0), (0.6, 0.55)] as [(CGFloat, CGFloat)] {
                    let y = box.minY + box.height * level
                    for side in [-1, 1] as [CGFloat] {
                        let x = box.midX + side * bw / 2
                        ops.append(.pull(CGPoint(x: x, y: y), toward: CGVector(dx: -side, dy: 0),
                                         by: -noseWidth * bw * 0.2 * share,
                                         inside: bw * 0.38, outside: bw * 0.42, along: box.height * 0.3))
                    }
                }
            }
            let noseLength = value(.noseLength)
            if noseLength != 0, let tip = face.nose.min(by: { $0.y < $1.y }) {
                let height = max(box.height, fh * 0.2)
                ops.append(.pull(CGPoint(x: box.midX, y: tip.y), toward: CGVector(dx: 0, dy: -1),
                                 by: noseLength * height * 0.16,
                                 inside: height * 0.4, outside: height * 0.3, along: box.width * 0.5))
            }
        }

        // Lips: push the top of the upper lip up and the bottom of the lower lip down (or back in).
        let lips = value(.lips)
        if lips != 0, face.outerLips.count > 4 {
            let box = face.outerLips.boundingBox
            let h = max(box.height, fw * 0.08)
            for side in [-1, 1] as [CGFloat] {
                let edge = CGPoint(x: box.midX, y: side > 0 ? box.maxY : box.minY)
                ops.append(.pull(edge, toward: CGVector(dx: 0, dy: side), by: lips * h * 0.24,
                                 inside: h * 0.4, outside: h * 0.5, along: box.width * 0.34))
            }
        }

        // Neck: find the neck's outline below the chin and move it in or out.
        let neck = value(.neckWidth)
        if neck != 0 {
            let y = chin.y - fh * 0.22
            let start = CGPoint(x: chin.x, y: y)
            for side in [-1, 1] as [CGFloat] {
                var edge = CGPoint(x: chin.x + side * fw * 0.26, y: y)
                if let mask, let found = mask.edge(from: start, direction: CGVector(dx: side, dy: 0), maxDistance: fw * 0.5) {
                    edge = found
                }
                let half = max(abs(edge.x - start.x), fw * 0.12)
                ops.append(.pull(edge, toward: CGVector(dx: -side, dy: 0), by: -neck * half * 0.18,
                                 inside: half * 0.45, outside: half * 0.7, along: fh * 0.18))
            }
        }
        return ops
    }

    /// Where an outline (a list of points) crosses a given height.
    private static func outlineX(_ points: [CGPoint], atY y: CGFloat) -> CGFloat? {
        let sorted = points.sorted { $0.y < $1.y }
        for (a, b) in zip(sorted, sorted.dropFirst()) where a.y <= y && b.y >= y {
            let t = b.y > a.y ? (y - a.y) / (b.y - a.y) : 0
            return a.x + (b.x - a.x) * t
        }
        return nil
    }

    // MARK: Body

    private typealias Joint = VNHumanBodyPoseObservation.JointName

    private static func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }

    /// Hip centre, shoulder centre and torso length, when the joints were found.
    private static func torso(_ body: BodyInfo) -> (hip: CGPoint, shoulder: CGPoint, length: CGFloat)? {
        let j = body.joints
        let hip: CGPoint? = {
            if let l = j[.leftHip], let r = j[.rightHip] { return mid(l, r) }
            return j[.root] ?? j[.leftHip] ?? j[.rightHip]
        }()
        let shoulder: CGPoint? = {
            if let l = j[.leftShoulder], let r = j[.rightShoulder] { return mid(l, r) }
            return j[.neck] ?? j[.leftShoulder] ?? j[.rightShoulder]
        }()
        guard let hip, let shoulder else { return nil }
        let length = hypot(shoulder.x - hip.x, shoulder.y - hip.y)
        return length > 4 ? (hip, shoulder, length) : nil
    }

    private static func shoulderWidth(_ body: BodyInfo) -> CGFloat? {
        guard let l = body.joints[.leftShoulder], let r = body.joints[.rightShoulder] else { return nil }
        let width = hypot(l.x - r.x, l.y - r.y)
        return width > 4 ? width : nil
    }

    private typealias Side = (edge: CGPoint, inward: CGVector, half: CGFloat)

    /// The two sides of the body at `point`, looking across. Uses the real outline when
    /// it is found within `maxDistance`, otherwise a typical width (`typicalHalf`).
    private static func sides(at point: CGPoint, across: CGVector, mask: MaskBitmap?, maxDistance: CGFloat,
                              typicalHalf: CGFloat) -> [Side] {
        let unit = across.normalized
        return [-1, 1].map { (sign: CGFloat) -> Side in
            let dir = CGVector(dx: unit.dx * sign, dy: unit.dy * sign)
            var edge = CGPoint(x: point.x + dir.dx * typicalHalf, y: point.y + dir.dy * typicalHalf)
            if let mask, let found = mask.edge(from: point, direction: dir, maxDistance: maxDistance) {
                edge = found
            }
            let half = hypot(edge.x - point.x, edge.y - point.y)
            return (edge, CGVector(dx: -dir.dx, dy: -dir.dy), half)
        }
    }

    private static func waist(_ body: BodyInfo, mask: MaskBitmap?, value: Double) -> [WarpOp] {
        guard value != 0, let t = torso(body) else { return [] }
        let v = CGFloat(value)
        // The natural waist sits about a third of the way from the hips to the shoulders.
        let point = CGPoint(x: t.hip.x + (t.shoulder.x - t.hip.x) * 0.33, y: t.hip.y + (t.shoulder.y - t.hip.y) * 0.33)
        let up = CGVector(from: t.hip, to: t.shoulder).normalized
        let across = CGVector(dx: up.dy, dy: -up.dx)
        let typical = (shoulderWidth(body) ?? t.length * 0.7) * 0.4
        return sides(at: point, across: across, mask: mask, maxDistance: t.length * 0.6, typicalHalf: typical).map { side in
            .pull(side.edge, toward: side.inward, by: -v * side.half * 0.2,
                  inside: side.half * 0.5, outside: side.half * 0.9, along: t.length * 0.3)
        }
    }

    private static func shoulders(_ body: BodyInfo, mask: MaskBitmap?, value: Double) -> [WarpOp] {
        guard value != 0, let l = body.joints[.leftShoulder], let r = body.joints[.rightShoulder],
              let width = shoulderWidth(body) else { return [] }
        let v = CGFloat(value)
        let centre = mid(l, r)
        var ops: [WarpOp] = []
        for joint in [l, r] {
            let out = CGVector(from: centre, to: joint).normalized
            var edge = CGPoint(x: joint.x + out.dx * width * 0.12, y: joint.y + out.dy * width * 0.12)
            let start = (mask?.contains(joint) ?? false) ? joint : centre
            if let mask, let found = mask.edge(from: start, direction: out, maxDistance: width * 0.8) { edge = found }
            ops.append(.pull(edge, toward: CGVector(dx: -out.dx, dy: -out.dy), by: -v * width * 0.1,
                             inside: width * 0.18, outside: width * 0.25, along: width * 0.18))
        }
        return ops
    }

    private static func arms(_ body: BodyInfo, mask: MaskBitmap?, value: Double) -> [WarpOp] {
        guard value != 0 else { return [] }
        let v = CGFloat(value)
        let j = body.joints
        let torsoLength = torso(body)?.length
        // From the side the shoulders overlap, so their distance says little about how thick an
        // arm is: the torso length is the steadier measure there.
        let reference = max(shoulderWidth(body) ?? 0, (torsoLength ?? (shoulderWidth(body) ?? 100) / 0.8) * 0.8)
        var segments: [(CGPoint, CGPoint, Bool)] = []   // from, to, upper arm
        for (s, e, w) in [(Joint.leftShoulder, Joint.leftElbow, Joint.leftWrist), (.rightShoulder, .rightElbow, .rightWrist)] {
            switch (j[s], j[e], j[w]) {
            case let (sh?, el?, wr?): segments += [(sh, el, true), (el, wr, false)]
            case let (sh?, el?, nil): segments.append((sh, el, true))
            case let (nil, el?, wr?): segments.append((el, wr, false))
            case let (sh?, nil, wr?): segments.append((sh, wr, true))
            case let (sh?, nil, nil):
                // Only the shoulder was found (often from the side): follow the arm down the outline.
                if let torsoLength, let mask {
                    let end = CGPoint(x: sh.x, y: sh.y - torsoLength * 0.45)
                    if mask.contains(end) { segments.append((sh, end, true)) }
                }
            default: break
            }
        }
        var ops: [WarpOp] = []
        for (p, q, upper) in segments {
            let length = hypot(q.x - p.x, q.y - p.y)
            guard length > 4 else { continue }
            let along = CGVector(from: p, to: q).normalized
            let across = CGVector(dx: along.dy, dy: -along.dx)
            let typical = reference * (upper ? 0.11 : 0.085)
            for t in (upper ? [0.4, 0.72] : [0.35, 0.7]) as [CGFloat] {
                let point = CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
                // The real outline on each side, when it is near enough to belong to the arm.
                let found: [CGFloat?] = [-1, 1].map { (sign: CGFloat) -> CGFloat? in
                    guard let mask else { return nil }
                    let dir = CGVector(dx: across.dx * sign, dy: across.dy * sign)
                    guard let edge = mask.edge(from: point, direction: dir, maxDistance: typical * 2.4) else { return nil }
                    let half = hypot(edge.x - point.x, edge.y - point.y)
                    return half > typical * 0.25 ? half : nil
                }
                let known = found.compactMap { $0 }
                let armHalf = known.isEmpty ? typical : min(known.max()!, typical * 1.8)
                for (index, sign) in ([-1, 1] as [CGFloat]).enumerated() {
                    // The side touching the body (no outline found) moves less, so the body keeps its shape.
                    let half = found[index].map { min($0, typical * 1.8) } ?? armHalf
                    let weight: CGFloat = found[index] == nil && !known.isEmpty ? 0.55 : 1
                    let outward = CGVector(dx: across.dx * sign, dy: across.dy * sign)
                    let edge = CGPoint(x: point.x + outward.dx * half, y: point.y + outward.dy * half)
                    ops.append(.pull(edge, toward: CGVector(dx: -outward.dx, dy: -outward.dy), by: -v * half * 0.42 * weight,
                                     inside: half * 0.85, outside: half * 1.1, along: length * 0.26))
                }
            }
        }
        return ops
    }

    private static func hips(_ body: BodyInfo, mask: MaskBitmap?, value: Double) -> [WarpOp] {
        guard value != 0, let t = torso(body) else { return [] }
        let v = CGFloat(value)
        let sw = shoulderWidth(body) ?? 0
        // Just below the hip joints is where the hips and bottom are widest.
        let down = CGVector(from: t.shoulder, to: t.hip).normalized
        let point = CGPoint(x: t.hip.x + down.dx * t.length * 0.1, y: t.hip.y + down.dy * t.length * 0.1)
        let across = CGVector(dx: down.dy, dy: -down.dx)
        let isSideView = sw < t.length * 0.4
        var found = sides(at: point, across: across, mask: mask, maxDistance: t.length * 0.8,
                          typicalHalf: isSideView ? t.length * 0.3 : max(sw * 0.45, t.length * 0.3))
        if isSideView, let nose = body.joints[.nose] ?? body.joints[.leftEar] ?? body.joints[.rightEar] {
            // From the side, only the back: the side facing away from where the nose points.
            let facing = CGVector(dx: nose.x - t.shoulder.x, dy: 0)
            found = found.filter { ($0.inward.dx * facing.dx) > 0 }
        }
        return found.map { side in
            let reach = max(side.half, t.length * 0.15)
            return .pull(side.edge, toward: side.inward, by: -v * reach * (isSideView ? 0.22 : 0.12),
                         inside: reach * 0.5, outside: reach * 0.8, along: t.length * 0.25)
        }
    }

    private static func legs(_ body: BodyInfo, analysis: PhotoAnalysis, amount: Double) -> LegStretch? {
        guard amount > 0, let t = torso(body) else { return nil }
        let knees = [body.joints[.leftKnee], body.joints[.rightKnee]].compactMap { $0 }
        guard !knees.isEmpty else { return nil }
        let ankles = [body.joints[.leftAnkle], body.joints[.rightAnkle]].compactMap { $0 }
        let lowest = (ankles + knees).map(\.y).min() ?? t.hip.y
        // Feet are a little below the ankles; if no ankles, the legs run out of the photo.
        let footY = ankles.isEmpty ? 0 : max(0, lowest - t.length * 0.12)
        let headTop: CGFloat = {
            if let face = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }) {
                return face.bounds.maxY + face.bounds.height * 0.35
            }
            return t.shoulder.y + t.length * 0.6
        }()
        guard t.hip.y > footY + 4, headTop > t.hip.y else { return nil }
        return LegStretch(footY: footY, hipY: t.hip.y, headTopY: min(headTop, analysis.size.height),
                          amount: CGFloat(amount))
    }
}

extension PhotoAnalysis {
    /// The edits that can change this photo. Only edits whose subject is missing from the
    /// photo (no face, no other people, no visible legs …) are left out.
    func availableFeatures() -> Set<EditFeature> {
        var result = Set<EditFeature>()
        for feature in EditFeature.allCases {
            switch feature {
            case .exposure, .warmth, .contrast, .saturation:
                result.insert(feature)
            case .smoothSkin, .brightenEyes, .lipColour:
                if !faces.isEmpty { result.insert(feature) }
            case .whitenTeeth:
                // Only when the mouth is open enough to show teeth.
                if faces.contains(where: { face in
                    face.innerLips.count > 2 && face.innerLips.boundingBox.height > face.bounds.height * 0.03
                }) { result.insert(feature) }
            case .straighten:
                if let angle = horizonAngle, abs(angle) > PhotoEditor.minimumTilt, abs(angle) < PhotoEditor.maximumTilt {
                    result.insert(feature)
                }
            case .removePeople:
                if otherPeopleMask != nil { result.insert(feature) }
            case .blurBackground:
                if personMask != nil { result.insert(feature) }
            default:
                // Shape edits: available when the face or body parts they need were found.
                var recipe = EditRecipe.starter
                for other in EditFeature.allCases where other.isSliderOnly { recipe[other] = FeatureSetting(enabled: true, amount: 0) }
                recipe[feature] = FeatureSetting(enabled: true, amount: feature.range.upperBound)
                if !Reshaper.plan(for: self, recipe: recipe).isEmpty { result.insert(feature) }
            }
        }
        return result
    }

    /// Why an edit is missing for this photo, in a few words.
    static func missingReason(for feature: EditFeature) -> String {
        switch feature.group {
        case .face: return feature == .whitenTeeth ? "no teeth showing" : "no face found"
        case .body: return feature == .lengthenLegs ? "legs not visible" : "body not found"
        case .background:
            switch feature {
            case .removePeople: return "no other people"
            case .straighten: return "horizon already straight"
            default: return "no person found"
            }
        }
    }
}
