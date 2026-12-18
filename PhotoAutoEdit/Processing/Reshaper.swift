import CoreGraphics
import Vision

/// Turns the reshaping sliders (slim waist, slim face, …) into liquify moves.
/// Each move grabs the real outline of the body or face (found by the on-device AI)
/// and pulls it in or pushes it out. Nothing is zoomed. Bottom-left image pixels.
enum Reshaper {
    static func plan(for analysis: PhotoAnalysis, recipe: EditRecipe) -> WarpPlan {
        var plan = WarpPlan()
        if recipe.isGroupEnabled(.face) {
            for face in analysis.faces {
                plan.ops += faceOps(face, recipe: recipe, mask: analysis.personBitmap)
            }
        }
        if recipe.isGroupEnabled(.body), let body = analysis.mainBody, let mask = analysis.personBitmap {
            plan.ops += waist(body, mask: mask, amount: recipe.amount(.slimWaist))
            plan.ops += shoulders(body, mask: mask, amount: recipe.amount(.slimShoulders))
            plan.ops += arms(body, mask: mask, amount: recipe.amount(.slimArms))
            plan.ops += butt(body, mask: mask, amount: recipe.amount(.biggerButt))
            plan.legs = legs(body, analysis: analysis, amount: recipe.amount(.lengthenLegs))
        }
        return plan
    }

    // MARK: Face

    private static func faceOps(_ face: FaceInfo, recipe: EditRecipe, mask: MaskBitmap?) -> [WarpOp] {
        var ops: [WarpOp] = []
        let fw = face.bounds.width, fh = face.bounds.height
        let centreX = face.contour.isEmpty ? face.bounds.midX : face.contour.center.x

        // Slim face: pull the cheeks and jaw towards the middle of the face.
        let slim = CGFloat(recipe.amount(.slimFace))
        if slim > 0, face.contour.count > 4, let chin = face.contour.min(by: { $0.y < $1.y }) {
            for (level, share) in [(0.2, 1.0), (0.45, 0.8)] as [(CGFloat, CGFloat)] {
                let y = chin.y + fh * level
                for side in [-1, 1] as [CGFloat] {
                    let points = face.contour.filter { ($0.x - centreX) * side > 0 }
                    guard let x = outlineX(points, atY: y) else { continue }
                    ops.append(.pull(CGPoint(x: x, y: y), toward: CGVector(dx: -side, dy: 0),
                                     by: fw * 0.06 * slim * share,
                                     inside: fw * 0.12, outside: fw * 0.16, along: fh * 0.13))
                }
            }
        }

        // Slim nose: pull both nostril wings inwards.
        let nose = CGFloat(recipe.amount(.slimNose))
        if nose > 0, face.nose.count > 2 {
            let box = face.nose.boundingBox
            let y = box.minY + box.height * 0.3
            for side in [-1, 1] as [CGFloat] {
                let x = side < 0 ? box.minX : box.maxX
                ops.append(.pull(CGPoint(x: x, y: y), toward: CGVector(dx: -side, dy: 0),
                                 by: box.width * 0.14 * nose,
                                 inside: box.width * 0.22, outside: box.width * 0.3, along: box.height * 0.35))
            }
        }

        // Fuller lips: push the top of the upper lip up and the bottom of the lower lip down.
        let lips = CGFloat(recipe.amount(.fullerLips))
        if lips > 0, face.outerLips.count > 4 {
            let box = face.outerLips.boundingBox
            let h = max(box.height, fw * 0.08)
            for side in [-1, 1] as [CGFloat] {
                let edge = CGPoint(x: box.midX, y: side > 0 ? box.maxY : box.minY)
                // Pushing outwards = pulling towards the outside.
                ops.append(.pull(edge, toward: CGVector(dx: 0, dy: side),
                                 by: h * 0.16 * lips,
                                 inside: h * 0.3, outside: h * 0.45, along: box.width * 0.32))
            }
        }

        // Bigger eyes: magnify just the eye.
        let eyes = CGFloat(recipe.amount(.enlargeEyes))
        if eyes > 0 {
            for eye in [face.leftEye, face.rightEye] where eye.count > 2 {
                let box = eye.boundingBox
                ops.append(WarpOp(kind: .magnify(strength: 0.3 * eyes), center: box.center,
                                  reachInside: max(box.width * 0.55, 2), reachOutside: 0, reachAlong: 0))
            }
        }

        // Slim neck: find the neck's outline below the chin and pull it in.
        let neck = CGFloat(recipe.amount(.slimNeck))
        if neck > 0, let mask, let chin = face.contour.min(by: { $0.y < $1.y }) {
            let y = chin.y - fh * 0.22
            let start = CGPoint(x: chin.x, y: y)
            for side in [-1, 1] as [CGFloat] {
                guard let edge = mask.edge(from: start, direction: CGVector(dx: side, dy: 0), maxDistance: fw * 0.5)
                else { continue }
                let half = abs(edge.x - start.x)
                ops.append(.pull(edge, toward: CGVector(dx: -side, dy: 0), by: half * 0.18 * neck,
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

    /// Finds the two sides of the body at `point`, looking across the torso.
    private static func sides(at point: CGPoint, across: CGVector, mask: MaskBitmap, maxDistance: CGFloat) -> [(edge: CGPoint, inward: CGVector, half: CGFloat)] {
        var found: [(CGPoint, CGVector, CGFloat)] = []
        for sign in [-1, 1] as [CGFloat] {
            let dir = CGVector(dx: across.dx * sign, dy: across.dy * sign)
            guard let edge = mask.edge(from: point, direction: dir, maxDistance: maxDistance) else { continue }
            let half = hypot(edge.x - point.x, edge.y - point.y)
            found.append((edge, CGVector(dx: -dir.dx, dy: -dir.dy), half))
        }
        return found
    }

    private static func waist(_ body: BodyInfo, mask: MaskBitmap, amount: Double) -> [WarpOp] {
        guard amount > 0, let t = torso(body) else { return [] }
        let a = CGFloat(amount)
        // The natural waist sits about a third of the way from the hips to the shoulders.
        let point = CGPoint(x: t.hip.x + (t.shoulder.x - t.hip.x) * 0.33, y: t.hip.y + (t.shoulder.y - t.hip.y) * 0.33)
        let up = CGVector(from: t.hip, to: t.shoulder).normalized
        let across = CGVector(dx: up.dy, dy: -up.dx)
        return sides(at: point, across: across, mask: mask, maxDistance: t.length * 0.6).map { side in
            .pull(side.edge, toward: side.inward, by: side.half * 0.2 * a,
                  inside: side.half * 0.5, outside: side.half * 0.9, along: t.length * 0.3)
        }
    }

    private static func shoulders(_ body: BodyInfo, mask: MaskBitmap, amount: Double) -> [WarpOp] {
        guard amount > 0, let l = body.joints[.leftShoulder], let r = body.joints[.rightShoulder] else { return [] }
        let a = CGFloat(amount)
        let width = hypot(l.x - r.x, l.y - r.y)
        guard width > 4 else { return [] }
        let centre = mid(l, r)
        var ops: [WarpOp] = []
        for joint in [l, r] {
            let out = CGVector(from: centre, to: joint).normalized
            // Look from the shoulder joint outwards to the edge of the shoulder.
            let start = mask.contains(joint) ? joint : centre
            guard let edge = mask.edge(from: start, direction: out, maxDistance: width * 0.8) else { continue }
            ops.append(.pull(edge, toward: CGVector(dx: -out.dx, dy: -out.dy), by: width * 0.10 * a,
                             inside: width * 0.18, outside: width * 0.25, along: width * 0.18))
        }
        return ops
    }

    private static func arms(_ body: BodyInfo, mask: MaskBitmap, amount: Double) -> [WarpOp] {
        guard amount > 0 else { return [] }
        let a = CGFloat(amount)
        let shoulderWidth: CGFloat = {
            if let l = body.joints[.leftShoulder], let r = body.joints[.rightShoulder] { return hypot(l.x - r.x, l.y - r.y) }
            return torso(body)?.length ?? 100
        }()
        let chains: [[Joint]] = [[.leftShoulder, .leftElbow, .leftWrist], [.rightShoulder, .rightElbow, .rightWrist]]
        var ops: [WarpOp] = []
        for chain in chains {
            for (from, to) in zip(chain, chain.dropFirst()) {
                guard let p = body.joints[from], let q = body.joints[to] else { continue }
                let length = hypot(q.x - p.x, q.y - p.y)
                guard length > 4 else { continue }
                let along = CGVector(from: p, to: q).normalized
                let across = CGVector(dx: along.dy, dy: -along.dx)
                // Upper arms are measured a bit below the shoulder, forearms in the middle.
                let t: CGFloat = from == .leftShoulder || from == .rightShoulder ? 0.55 : 0.45
                let point = CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
                for side in sides(at: point, across: across, mask: mask, maxDistance: shoulderWidth * 0.3) {
                    // Skip a "side" that is really the torso touching the arm.
                    guard side.half < shoulderWidth * 0.25 else { continue }
                    ops.append(.pull(side.edge, toward: side.inward, by: side.half * 0.32 * a,
                                     inside: side.half * 0.6, outside: side.half * 1.0, along: length * 0.32))
                }
            }
        }
        return ops
    }

    private static func butt(_ body: BodyInfo, mask: MaskBitmap, amount: Double) -> [WarpOp] {
        guard amount > 0, let t = torso(body) else { return [] }
        let a = CGFloat(amount)
        let shoulderWidth: CGFloat = {
            if let l = body.joints[.leftShoulder], let r = body.joints[.rightShoulder] { return hypot(l.x - r.x, l.y - r.y) }
            return 0
        }()
        // Just below the hip joints is where the bottom is widest.
        let down = CGVector(from: t.shoulder, to: t.hip).normalized
        let point = CGPoint(x: t.hip.x + down.dx * t.length * 0.1, y: t.hip.y + down.dy * t.length * 0.1)
        let across = CGVector(dx: down.dy, dy: -down.dx)
        let isSideView = shoulderWidth < t.length * 0.4
        var found = sides(at: point, across: across, mask: mask, maxDistance: t.length * 0.8)
        if isSideView, let nose = body.joints[.nose] ?? body.joints[.leftEar] ?? body.joints[.rightEar] {
            // Only the back: the side facing away from where the nose points.
            let facing = CGVector(dx: nose.x - t.shoulder.x, dy: 0)
            found = found.filter { ($0.inward.dx * facing.dx) > 0 }
        }
        return found.map { side in
            let outward = CGVector(dx: -side.inward.dx, dy: -side.inward.dy)
            let reach = max(side.half, t.length * 0.15)
            return .pull(side.edge, toward: outward, by: reach * (isSideView ? 0.22 : 0.12) * a,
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
    /// The edits that can actually change this photo. The editor only offers these,
    /// so there is never a switch that does nothing.
    func availableFeatures() -> Set<EditFeature> {
        var result = Set<EditFeature>()
        let hasFace = !faces.isEmpty
        for feature in EditFeature.allCases {
            switch feature {
            case .exposure, .warmth, .contrast, .saturation:
                result.insert(feature)
            case .smoothSkin:
                if hasFace { result.insert(feature) }
            case .brightenEyes:
                if faces.contains(where: { $0.leftEye.count > 2 || $0.rightEye.count > 2 }) { result.insert(feature) }
            case .whitenTeeth:
                // Only when the mouth is open enough to show teeth.
                if faces.contains(where: { face in
                    let inner = face.innerLips.boundingBox
                    return face.innerLips.count > 2 && inner.height > face.bounds.height * 0.03
                }) { result.insert(feature) }
            case .lipColour:
                if faces.contains(where: { $0.outerLips.count > 2 }) { result.insert(feature) }
            case .straighten:
                if let angle = horizonAngle, abs(angle) > 0.012, abs(angle) < 0.2 { result.insert(feature) }
            case .removePeople:
                if otherPeopleMask != nil { result.insert(feature) }
            case .blurBackground:
                if personMask != nil { result.insert(feature) }
            default:
                // Shape edits: available when the outline they need was found.
                var recipe = EditRecipe.starter
                for other in EditFeature.allCases { recipe[other] = FeatureSetting(enabled: false, amount: 0) }
                recipe[feature] = FeatureSetting(enabled: true, amount: 1)
                let plan = Reshaper.plan(for: self, recipe: recipe)
                if !plan.isEmpty { result.insert(feature) }
            }
        }
        return result
    }
}
