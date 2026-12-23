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
                // Only the faces of the people being edited: a stranger's face in the background stays
                // as it is (and a slider for it would look broken, the person layer keeps the background).
                if let mask = analysis.personBitmap, !mask.contains(face.bounds.center),
                   !mask.isNear(face.bounds.center, within: max(6, face.bounds.width * 0.5)) { continue }
                plan.ops += faceOps(face, recipe: recipe, mask: analysis.personBitmap, imageHeight: analysis.size.height)
            }
            // A head seen from the side, where no face was found: the head-shape tools still work on it.
            var headOnly = recipe
            for feature in EditFeature.allCases where feature.group == .face && feature.isShape
                && ![EditFeature.faceSize, .faceHeight, .forehead, .chin].contains(feature) {
                headOnly[feature] = FeatureSetting(enabled: true, amount: 0)
            }
            for face in analysis.poseFaces {
                plan.ops += faceOps(face, recipe: headOnly, mask: analysis.personBitmap, imageHeight: analysis.size.height)
            }
        }
        if recipe.isGroupEnabled(.body) {
          // No skeleton found (common in tight, cut-off group shots): shoulders guessed from the face
          // and the person's outline, so arm and shoulder edits still work.
          let bodies = analysis.bodiesToEdit.isEmpty ? [guessedUpperBody(analysis)].compactMap { $0 } : analysis.bodiesToEdit
          for found in bodies {
            let mask = analysis.personBitmap
            // Without the person's outline the room can't be kept still: no body edits then.
            guard mask != nil else { continue }
            // A half-body photo (hips out of the picture) often gets a wrong guess for the hips:
            // then the edits hold on to the shoulders and arms only.
            var body = found
            var scale = plausibleSize(of: body, in: analysis)
            if scale == nil {
                for joint in [Joint.leftHip, .rightHip, .root, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle] { body.joints[joint] = nil }
                scale = plausibleSize(of: body, in: analysis)
            }
            if scale == nil || (body.joints[.leftShoulder] == nil && body.joints[.rightShoulder] == nil),
               let guessed = guessedUpperBody(analysis) {
                // The joints found don't hold together: shoulders from the face and outline instead.
                for (joint, point) in guessed.joints where body.joints[joint] == nil || scale == nil { body.joints[joint] = point }
                scale = plausibleSize(of: body, in: analysis)
            }
            guard let scale else { continue }
            // Sitting (on the floor, curled up, a coat over the lap): the hips are often not found.
            // Then the waist and hips sit about 1.3 shoulder widths below the shoulders, along the
            // body, when the person's outline is clearly still there (so a half-body photo gets none).
            if torso(body) == nil, let mask, let width = shoulderWidth(body),
               let l = body.joints[.leftShoulder] ?? body.joints[.neck], let r = body.joints[.rightShoulder] ?? body.joints[.neck] {
                let centre = mid(l, r)
                var along = CGVector(dx: 0, dy: -1)
                if let head = body.joints[.nose] ?? analysis.faces.first?.bounds.center {
                    let v = CGVector(from: head, to: centre).normalized
                    if v.dy < -0.3 { along = v }
                }
                // Along the body first, then leaning less, then straight down; the nearest fit wins.
                // From the side the shoulders overlap and their width says little: the head's size tells
                // the body's scale then (shoulders to hips is about two and a half face heights).
                let faceHeight = analysis.faces.filter({ $0.bounds.insetBy(dx: -$0.bounds.width * 1.5, dy: -$0.bounds.height * 2.5).contains(centre) })
                    .map(\.bounds.height).max() ?? 0
                // An eye and an ear seen from the side: about half a head length apart.
                let j = body.joints
                let profile = [j[.leftEar], j[.rightEar]].compactMap { $0 }.count == 1 && [j[.leftEye], j[.rightEye]].compactMap { $0 }.count < 2
                let eyeEar: CGFloat = {
                    for (e, r) in [(j[.leftEye], j[.leftEar]), (j[.rightEye], j[.rightEar])] { if let e, let r { return hypot(e.x - r.x, e.y - r.y) } }
                    return 0
                }()
                let scale = profile ? max(width, faceHeight * 2, eyeEar * 3.9) : width
                // Seen from the side the head leans forward of the neck: down is the better guess.
                if profile { along = CGVector(dx: 0, dy: -1) }
                let directions = [along, CGVector(dx: along.dx * 0.5, dy: (along.dy - 1) * 0.5).normalized, CGVector(dx: 0, dy: -1)]
                search: for distance in [1.3, 1.1] as [CGFloat] {
                    for d in directions {
                        let guess = CGPoint(x: centre.x + d.dx * scale * distance, y: centre.y + d.dy * scale * distance)
                        if guess.y > 0, mask.contains(guess) { body.joints[.root] = guess; body.guessedRoot = true; break search }
                    }
                }
            }
            var ops: [WarpOp] = []
            ops += waist(body, mask: mask, colours: analysis.colours, value: recipe.amount(.waist))
            ops += shoulders(body, mask: mask, value: recipe.amount(.shoulders))
            let armOps = arms(body, mask: mask, colours: analysis.colours, value: recipe.amount(.arms))
                + upperArms(body, mask: mask, colours: analysis.colours, value: recipe.amount(.upperArms))
            ops += keepingFaces(armOps, faces: analysis.faces)
            if ProcessInfo.processInfo.environment["ARMDBG"] != nil { print("arm ops", armOps.count, "kept", keepingFaces(armOps, faces: analysis.faces).count, "scale", Int(scale), armOps.map { "\(Int($0.center.x)),\(Int($0.center.y))" }.joined(separator: " ")) }
            ops += hips(body, mask: mask, value: recipe.amount(.hips))
            ops += legWidth(body, mask: mask, value: recipe.amount(.legWidth))
            // Hard limits: no move bigger than a small part of the body, no reach beyond it, and
            // nothing that starts away from the person (a wrong joint must not move the room).
            // From the side the shoulders overlap, so the body's scale (from their width) is far too
            // small there: the torso's length sets the limits instead, or the moves stay invisible.
            var limitScale = scale
            if facing(body, mask: mask) != 0, let t = torso(body) { limitScale = max(scale, min(t.length * 0.7, scale * 2.5)) }
            plan.ops += ops.compactMap { op -> WarpOp? in
                var op = op
                let scale = limitScale
                if let mask, !mask.isNear(op.center, within: scale * 0.15) { return nil }
                op.reachInside = min(op.reachInside, scale * 0.6)
                op.reachOutside = min(op.reachOutside, scale * 0.6)
                op.reachAlong = min(op.reachAlong, scale * 0.8)
                if case .push(let direction, let shift) = op.kind {
                    // Fuller (outward, negative) moves bend the picture more than slimmer ones: half the limit.
                    op.kind = .push(direction: direction, shift: max(-scale * 0.06, min(scale * 0.12, shift)))
                }
                return op
            }
            if plan.legs == nil {
                plan.legs = legs(body, analysis: analysis, amount: recipe.amount(.lengthenLegs))
                // Sitting, kneeling, crossed or bent legs: lengthen each leg along its own direction.
                if plan.legs == nil {
                    plan.ops += bentLegs(body, size: scale, mask: mask, amount: recipe.amount(.lengthenLegs))
                }
            }
          }
        }
        return plan
    }

    // MARK: Face

    private static func faceOps(_ face: FaceInfo, recipe: EditRecipe, mask: MaskBitmap?, imageHeight: CGFloat = .infinity) -> [WarpOp] {
        var ops: [WarpOp] = []
        let fw = face.bounds.width, fh = face.bounds.height
        let centreX = face.contour.isEmpty ? face.bounds.midX : face.contour.center.x
        let chin = face.contour.min(by: { $0.y < $1.y }) ?? CGPoint(x: face.bounds.midX, y: face.bounds.minY)
        // A small face (a full-body photo): the same share of it would move a pixel or less and the
        // slider would look broken, so its moves are made a little stronger, up to what still looks real.
        let small = min(2.2, max(1, 40 / max(1, fw)))
        func value(_ feature: EditFeature) -> CGFloat { CGFloat(recipe.amount(feature)) * (feature == .faceSize ? 1 : small) }

        /// The face outline's x position at a height, on one side (-1 left, +1 right).
        func sideX(atY y: CGFloat, side: CGFloat) -> CGFloat {
            let points = face.contour.filter { ($0.x - centreX) * side > 0 }
            if let x = outlineX(points, atY: y) { return x }
            return side < 0 ? face.bounds.minX + fw * 0.06 : face.bounds.maxX - fw * 0.06
        }

        // Landmarks the head edits measure from.
        let browTop = [face.leftBrow, face.rightBrow].flatMap { $0 }.map(\.y).max()
            ?? (([face.leftEye, face.rightEye].flatMap { $0 }.map(\.y).max() ?? face.bounds.midY) + fh * 0.08)
        let noseBase = face.nose.map(\.y).min() ?? (chin.y + fh * 0.33)
        // Facial thirds: hairline to brows is about as tall as brows to the base of the nose.
        let hairlineY = browTop + max(fh * 0.18, (browTop - noseBase) * 0.85)
        // The top of the head (hair included) and the middle of the whole head.
        let headTop = hairlineY + fh * 0.22
        let headCentre = CGPoint(x: centreX, y: (headTop + chin.y) / 2)

        // Head size: the whole head (face, forehead and hair) scales evenly around its middle, and
        // the neck below eases into it. A wide, gentle magnify: nearly even inside the head, so no
        // part of the face is squeezed against the others.
        let size = value(.faceSize)
        if size != 0 {
            let headRadius = max(headTop - chin.y, fw) * 0.62
            ops.append(WarpOp(kind: .magnify(strength: 0.16 * size), center: headCentre,
                              reachInside: headRadius, reachOutside: 0, reachAlong: 0))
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

        // Head height: the whole head gets taller or shorter evenly. The top of the head (hair and
        // forehead together) moves up while the chin moves down, both easing out towards the
        // middle of the face, so the forehead keeps its own height and the neck follows smoothly.
        let height = value(.faceHeight)
        if height != 0 {
            let middle = (browTop + noseBase) / 2
            let upper = max(headTop - middle, fh * 0.3), lower = max(middle - chin.y, fh * 0.25)
            ops.append(.pull(CGPoint(x: centreX, y: headTop), toward: CGVector(dx: 0, dy: 1), by: height * fh * 0.07,
                             inside: upper * 0.8, outside: upper * 0.8, along: fw * 0.85))
            ops.append(.pull(chin, toward: CGVector(dx: 0, dy: -1), by: height * fh * 0.06,
                             inside: lower * 0.8, outside: lower * 0.8, along: fw * 0.6))
        }

        // Jawline: the jaw contour from the angle below the ear down towards the chin is pulled in
        // and slightly up (minus: slimmer, sharper) or out (plus: softer). Strongest at the jaw angle, fading to
        // nothing at the chin itself, so the chin keeps its shape (it has its own tool).
        let jaw = value(.jawline)
        if jaw != 0 {
            for (level, share) in [(0.08, 0.45), (0.17, 0.85), (0.27, 1.0), (0.36, 0.7)] as [(CGFloat, CGFloat)] {
                let y = chin.y + fh * level
                for side in [-1, 1] as [CGFloat] {
                    let x = sideX(atY: y, side: side)
                    guard abs(x - centreX) > fw * 0.14 else { continue }
                    // A face turned down or sideways brings the nose close to the jaw: never move it.
                    if face.nose.count > 2, face.nose.boundingBox.insetBy(dx: -fw * 0.14, dy: -fw * 0.1).contains(CGPoint(x: x, y: y)) { continue }
                    ops.append(.pull(CGPoint(x: x, y: y), toward: CGVector(dx: -side, dy: 0.35),
                                     by: -jaw * fw * 0.055 * share,
                                     inside: fw * 0.07, outside: fw * 0.09, along: fh * 0.065))
                }
            }
        }

        // Chin: only the chin itself gets longer or shorter. The move fades out before the lower lip
        // and stays narrow, so the lips and the jaw line keep their place.
        let chinValue = value(.chin)
        if chinValue != 0 {
            let lipBottom = face.outerLips.map(\.y).min() ?? (chin.y + fh * 0.2)
            let room = max(lipBottom - chin.y, fh * 0.1)
            ops.append(.pull(chin, toward: CGVector(dx: 0, dy: -1), by: chinValue * fh * 0.06,
                             inside: fh * 0.14, outside: room * 0.42, along: fw * 0.17))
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

        // Forehead: only the forehead (hairline to brows) gets taller or shorter. The hairline moves
        // with the hair above it; the move fades out before the brows, so brows, eyes and the rest
        // of the face stay exactly where they are.
        let forehead = value(.forehead)
        // The top of the photo cuts the forehead (a close-up): the hairline isn't in the picture, so
        // the move holds on to the top of what is there; with hardly any forehead left, none.
        let shownHairline = min(hairlineY, imageHeight - fh * 0.04)
        if forehead != 0, shownHairline - browTop > (hairlineY - browTop) * 0.35 {
            let hairlineY = shownHairline
            let tall = hairlineY - browTop
            // Above the hairline the move ends within the hair (a short reach), so the top of the head
            // and its outline stay put: the forehead itself gets taller or shorter, not the head.
            // A small face (a full-body photo) still shows the change: a few pixels at least.
            ops.append(.pull(CGPoint(x: centreX, y: hairlineY), toward: CGVector(dx: 0, dy: 1), by: forehead * max(fh * 0.08, min(fh * 0.14, 4)),
                             inside: fh * 0.1, outside: tall * 0.45, along: fw * 0.42))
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

    /// The size of the body (torso length, or shoulder width), when the joints make sense
    /// together and with the face. Nil for a skeleton that cannot be right.
    static func plausibleSize(of body: BodyInfo, in analysis: PhotoAnalysis) -> CGFloat? {
        let t = torso(body)
        let size = max(t?.length ?? 0, shoulderWidth(body) ?? 0)
        guard size > 8 else { return nil }
        let photo = max(analysis.size.width, analysis.size.height)
        guard size < photo * 0.9 else { return nil }
        if let neck = body.joints[.neck] ?? body.joints[.nose],
           let face = analysis.faces.min(by: { hypot($0.bounds.midX - neck.x, $0.bounds.midY - neck.y)
                                              < hypot($1.bounds.midX - neck.x, $1.bounds.midY - neck.y) }) {
            let fh = face.bounds.height
            if let t, t.length > fh * 7 || t.length < fh * 0.5 { return nil }
            if let sw = shoulderWidth(body), sw > fh * 5 { return nil }
        }
        if let mask = analysis.personBitmap, let t {
            // The torso has to lie on the person.
            let middle = mid(t.hip, t.shoulder)
            if !mask.isNear(middle, within: size * 0.25) { return nil }
        }
        return size
    }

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
        if let l = body.joints[.leftShoulder], let r = body.joints[.rightShoulder] {
            let width = hypot(l.x - r.x, l.y - r.y)
            return width > 4 ? width : nil
        }
        // One shoulder hidden (hair, a turn, the photo's edge): twice its distance to the neck.
        if let one = body.joints[.leftShoulder] ?? body.joints[.rightShoulder], let neck = body.joints[.neck] {
            let width = hypot(one.x - neck.x, one.y - neck.y) * 2
            return width > 8 ? width : nil
        }
        return nil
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

    /// An arm move never reaches a face (an arm raised to the head, a hand at the chin): it gets
    /// smaller near one, and is left out right next to it.
    private static func keepingFaces(_ ops: [WarpOp], faces: [FaceInfo]) -> [WarpOp] {
        ops.compactMap { op -> WarpOp? in
            var op = op
            for face in faces {
                let box = face.bounds.insetBy(dx: -face.bounds.width * 0.08, dy: -face.bounds.height * 0.08)
                let dx = max(box.minX - op.center.x, 0, op.center.x - box.maxX)
                let dy = max(box.minY - op.center.y, 0, op.center.y - box.maxY)
                let distance = hypot(dx, dy)
                let reach = max(op.reachInside, op.reachOutside, op.reachAlong) * 2.45
                guard distance < reach else { continue }
                let k = distance / reach
                if k < 0.35 { return nil }
                op.reachInside *= k; op.reachOutside *= k; op.reachAlong *= k
                if case .push(let direction, let shift) = op.kind { op.kind = .push(direction: direction, shift: shift * k) }
            }
            return op
        }
    }

    private static func waist(_ body: BodyInfo, mask: MaskBitmap?, colours: ColourMap?, value: Double) -> [WarpOp] {
        guard value != 0, let t = torso(body) else { return [] }
        let v = CGFloat(value)
        // The natural waist sits about a third of the way from the hips to the shoulders.
        let point = CGPoint(x: t.hip.x + (t.shoulder.x - t.hip.x) * 0.33, y: t.hip.y + (t.shoulder.y - t.hip.y) * 0.33)
        let up = CGVector(from: t.hip, to: t.shoulder).normalized
        let across = CGVector(dx: up.dy, dy: -up.dx)
        let typical = (shoulderWidth(body) ?? t.length * 0.7) * 0.4
        let face = facing(body, mask: mask)
        if face != 0 {
            // From the side the whole body gets slimmer, not one dent at the waist: the front (belly,
            // below the bust less) and the back are pulled in from the hips up to the chest, at close
            // levels that overlap, so the outline stays smooth. An arm beside or over the body keeps its
            // shape: a move that would reach it stops short of it.
            var ops: [WarpOp] = []
            let armHalf = t.length * 0.09
            var armSegments: [(CGPoint, CGPoint)] = []
            for (s1, e1, w1) in [(Joint.leftShoulder, Joint.leftElbow, Joint.leftWrist), (.rightShoulder, .rightElbow, .rightWrist)] {
                if let a = body.joints[s1], let b = body.joints[e1] { armSegments.append((a, b)); if let c = body.joints[w1] { armSegments.append((b, c)) } }
                else if let b = body.joints[e1], let c = body.joints[w1] { armSegments.append((b, c)) }
            }
            // How far inside the body (along `inward`) an arm lies over it. An arm outside the outline
            // (hanging in front of the belly, with a gap) isn't reached by the inside of the move.
            func armDistance(_ p: CGPoint, inward: CGVector) -> CGFloat {
                armSegments.map { (a, b) -> CGFloat in
                    let d = CGVector(dx: b.x - a.x, dy: b.y - a.y); let l = max(1, d.dx * d.dx + d.dy * d.dy)
                    let k = max(0, min(1, ((p.x - a.x) * d.dx + (p.y - a.y) * d.dy) / l))
                    let q = CGPoint(x: a.x + d.dx * k, y: a.y + d.dy * k)
                    let depth = (q.x - p.x) * inward.dx + (q.y - p.y) * inward.dy
                    if depth + armHalf < 0 { return .infinity }   // wholly outside the body here
                    return hypot(p.x - q.x, p.y - q.y) - armHalf
                }.min() ?? .infinity
            }
            for (level, frontShare, backShare) in [(0.06, 0.7, 0.35), (0.18, 1.0, 0.45), (0.30, 1.0, 0.5), (0.42, 0.85, 0.5),
                                                   (0.54, 0.6, 0.45), (0.66, 0.35, 0.4), (0.78, 0.2, 0.3)] as [(CGFloat, CGFloat, CGFloat)] {
                let p = CGPoint(x: t.hip.x + (t.shoulder.x - t.hip.x) * level, y: t.hip.y + (t.shoulder.y - t.hip.y) * level)
                guard mask?.contains(p) ?? true else { continue }
                for side in sides(at: p, across: across, mask: mask, maxDistance: t.length * 0.6, typicalHalf: t.length * 0.25) {
                    let front = side.inward.dx * face < 0
                    // The outline must be the body's own: a bag, a hand or an arm in front of the belly
                    // ends before it (its colour changes first), and moving it would drag the bag and
                    // tear the room behind it. Can't be told (no colours): not moved.
                    guard let colours else { continue }
                    let r = max(1, t.length * 0.03)
                    let rim = CGPoint(x: side.edge.x + side.inward.dx * max(r * 1.5, side.half * 0.08), y: side.edge.y + side.inward.dy * max(r * 1.5, side.half * 0.08))
                    let deeper = CGPoint(x: side.edge.x + side.inward.dx * side.half * 0.3, y: side.edge.y + side.inward.dy * side.half * 0.3)
                    let ok: Bool = {
                        guard let a = colours.average(at: rim, radius: r), let b = colours.average(at: deeper, radius: r) else { return false }
                        return ColourMap.difference(a, b) < 0.16 && colours.sharpEdge(from: rim, direction: side.inward, maxDistance: side.half * 0.3 - r) == nil
                    }()
                    guard ok else { continue }
                    let half = min(max(side.half, t.length * 0.2), t.length * 0.45)
                    var inside = half * 0.6
                    var outside = half * 0.8
                    if let gap = gapBeyond(side.edge, CGVector(dx: -side.inward.dx, dy: -side.inward.dy), within: outside * 2.45, mask: mask) {
                        outside = max(half * 0.25, gap / 2.6)   // an arm hanging in front: it stays
                    }
                    // An arm lying over the body near this edge (a forearm across the belly): squeezing it
                    // would show at once. The move then reaches well past the arm, so the arm is carried
                    // along with the body's edge nearly in one piece instead of being bent.
                    var limit: CGFloat = 0.5
                    let toArm = armDistance(side.edge, inward: side.inward)
                    if toArm < inside {
                        inside = max(inside, max(0, toArm) + armHalf * 3 + half * 0.6)
                        limit = 0.2
                    }
                    var shift = -v * half * 0.5 * (front ? frontShare : backShare)
                    shift = max(-inside * limit, min(inside * limit, shift))
                    ops.append(.pull(side.edge, toward: side.inward, by: shift,
                                     inside: inside, outside: outside, along: t.length * 0.14))
                }
            }
            return ops
        }
        // From the front. A hand on the hip or an arm hanging against the side: the outline found
        // there is the arm's, not the waist's. The waist's edge is where the arm begins, and the arm
        // is carried along with it in one piece (it keeps its shape, the strip beside it is filled).
        let armHalf = t.length * 0.075
        var armSegments: [(CGPoint, CGPoint)] = []
        for (s1, e1, w1) in [(Joint.leftShoulder, Joint.leftElbow, Joint.leftWrist), (.rightShoulder, .rightElbow, .rightWrist)] {
            if let a = body.joints[s1], let b = body.joints[e1] { armSegments.append((a, b)); if let c = body.joints[w1] { armSegments.append((b, c)) } }
            else if let b = body.joints[e1], let c = body.joints[w1] { armSegments.append((b, c)) }
        }
        func nearArm(_ p: CGPoint) -> Bool {
            armSegments.contains { (a, b) in
                let d = CGVector(dx: b.x - a.x, dy: b.y - a.y); let l = max(1, d.dx * d.dx + d.dy * d.dy)
                let k = max(0, min(1, ((p.x - a.x) * d.dx + (p.y - a.y) * d.dy) / l))
                return hypot(p.x - (a.x + d.dx * k), p.y - (a.y + d.dy * k)) < armHalf
            }
        }
        return sides(at: point, across: across, mask: mask, maxDistance: t.length * 0.6, typicalHalf: typical).map { side in
            let dir = CGVector(dx: -side.inward.dx, dy: -side.inward.dy)
            var entry: CGFloat?
            var s: CGFloat = typical * 0.55
            while s < side.half {
                if nearArm(CGPoint(x: point.x + dir.dx * s, y: point.y + dir.dy * s)) { entry = s; break }
                s += max(1, side.half / 60)
            }
            if let entry, side.half - entry > armHalf * 0.5 {
                let edge = CGPoint(x: point.x + dir.dx * entry, y: point.y + dir.dy * entry)
                if ProcessInfo.processInfo.environment["ARMDBG"] != nil { print("waist: arm at side", Int(entry), "of", Int(side.half)) }
                return .pull(edge, toward: side.inward, by: -v * entry * 0.2,
                             inside: entry * 0.5, outside: (side.half - entry) * 1.15 + armHalf, along: t.length * 0.3)
            }
            return .pull(side.edge, toward: side.inward, by: -v * side.half * 0.2,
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

    /// One side of an arm: the person's outline when it is the arm's own (the arm is free), else
    /// where the arm's colour ends (an arm in front of the body or against it). `outline` says which:
    /// against the body the move must stay tight, so the top or the body next to it doesn't bend.
    /// How far beyond an arm's outline the next part of the person starts (the body behind a gap
    /// between arm and body), so a move's reach ends before it. Nil: only background out there.
    private static func gapBeyond(_ edge: CGPoint, _ dir: CGVector, within distance: CGFloat, mask: MaskBitmap?) -> CGFloat? {
        guard let mask else { return nil }
        let n = dir.normalized
        let step = max(1, mask.imageSize.width / CGFloat(mask.width))
        var d = step * 1.5
        while d < distance {
            if mask.contains(CGPoint(x: edge.x + n.dx * d, y: edge.y + n.dy * d)) { return d }
            d += step
        }
        return nil
    }

    private static func armEdge(_ point: CGPoint, _ dir: CGVector, typical: CGFloat, mask: MaskBitmap?, colours: ColourMap?, sideView: Bool = false)
        -> (half: CGFloat, outline: Bool)? {
        if let mask, let edge = mask.edge(from: point, direction: dir, maxDistance: typical * (sideView ? 4.8 : 2.4)) {
            let half = hypot(edge.x - point.x, edge.y - point.y)
            // The photo's own border isn't the arm's outline (the arm runs out of the picture there):
            // pulling it in would drag the frame edge and whatever lies along it.
            let margin = max(2, mask.imageSize.width * 0.004)
            if edge.x < margin || edge.y < margin || edge.x > mask.imageSize.width - margin || edge.y > mask.imageSize.height - margin { return nil }
            if half > typical * 0.25 {
                // The outline can be the far side of the body (the arm lies over it): then the arm's
                // colour ends before it.
                if let colours, let c = sideView ? colours.sharpEdge(from: point, direction: dir, minDistance: typical * 0.3, maxDistance: half * 0.9)
                                                  : colours.edge(from: point, direction: dir, maxDistance: half * 0.9, radius: typical * 0.25) {
                    let ch = hypot(c.x - point.x, c.y - point.y)
                    if ch > typical * 0.3 && ch < half * 0.75 { return (ch, false) }
                }
                // Much wider than an arm, and no colour change to show where the arm ends: the outline
                // is the body's (a sleeve the colour of the top, in front of it). Not moved.
                if half <= typical * 1.6 { return (half, true) }
                // From the side the joints sit off the arm's middle and the torso says little about how
                // thick an arm is: an outline still counts when the arm's own colour runs right up to it
                // (the arm meets the background there, it isn't the body's far side behind a sleeve).
                if sideView, half <= typical * 4.5, let colours,
                   let c = colours.sharpEdge(from: point, direction: dir, maxDistance: half * 1.15) {
                    let ch = hypot(c.x - point.x, c.y - point.y)
                    if ch > half * 0.8 { return (half, true) }
                }
                return nil
            }
        }
        if let colours, let c = sideView ? colours.sharpEdge(from: point, direction: dir, minDistance: typical * 0.3, maxDistance: typical * 2.2)
                                          : colours.edge(from: point, direction: dir, maxDistance: typical * 2.2, radius: typical * 0.25) {
            let half = hypot(c.x - point.x, c.y - point.y)
            if half > typical * 0.3 { return (half, false) }
        }
        return nil
    }

    /// The pose often puts the wrist well short of the real one (halfway down the forearm, on
    /// a forearm lying on a light sofa or against the body): then only the elbow end of the forearm
    /// was slimmed. A forearm is about as long as 0.85 upper arms: the wrist moves out along the
    /// forearm to there, as far as the person's outline still runs.
    static func fullWrist(shoulder sh: CGPoint, elbow el: CGPoint, wrist wr: CGPoint, mask: MaskBitmap?) -> CGPoint {
        let lu = hypot(el.x - sh.x, el.y - sh.y), lf = hypot(wr.x - el.x, wr.y - el.y)
        guard lf > 2, lf < lu * 0.75, let mask else { return wr }
        let dir = CGVector(dx: (wr.x - el.x) / lf, dy: (wr.y - el.y) / lf)
        let target = lu * 0.85
        var reach = lf
        var d = lf
        while d <= target {
            if mask.value(at: CGPoint(x: el.x + dir.dx * d, y: el.y + dir.dy * d)) > 100 { reach = d } else { break }
            d += max(1, lu * 0.02)
        }
        return CGPoint(x: el.x + dir.dx * reach, y: el.y + dir.dy * reach)
    }

    private static func arms(_ body: BodyInfo, mask: MaskBitmap?, colours: ColourMap?, value: Double) -> [WarpOp] {
        guard value != 0 else { return [] }
        let v = CGFloat(value)
        let j = body.joints
        let torsoLength = torso(body)?.length
        let sideView = facing(body, mask: mask) != 0
        // From the side the shoulders overlap, so their distance says little about how thick an
        // arm is: the torso length is the steadier measure there.
        let reference = max(shoulderWidth(body) ?? 0, (torsoLength ?? (shoulderWidth(body) ?? 100) / 0.8) * 0.8)
        var segments: [(CGPoint, CGPoint, Bool)] = []   // from, to, upper arm
        // A folded arm (hand up at the face, arm bent back on itself): the moves of the upper arm and
        // the forearm overlap and would push against each other into swirls. Both move gently then.
        var folded: [Bool] = []
        for (s, e, w) in [(Joint.leftShoulder, Joint.leftElbow, Joint.leftWrist), (.rightShoulder, .rightElbow, .rightWrist)] {
            if ProcessInfo.processInfo.environment["ARMDBG"] != nil { print("arm joints", s, [j[s], j[e], j[w]].map { $0.map { "\(Int($0.x)),\(Int($0.y))" } ?? "-" }) }
            switch (j[s], j[e], j[w]) {
            case let (sh?, el?, wr0?):
                let wr = fullWrist(shoulder: sh, elbow: el, wrist: wr0, mask: mask)
                if ProcessInfo.processInfo.environment["ARMDBG"] != nil { print("wrist", Int(wr0.x), Int(wr0.y), "->", Int(wr.x), Int(wr.y)) }
                let u = CGVector(from: el, to: sh).normalized, f = CGVector(from: el, to: wr).normalized
                let bent = u.dx * f.dx + u.dy * f.dy > 0.5
                segments += [(sh, el, true), (el, wr, false)]
                folded += [bent, bent]
            case let (sh?, el?, nil): segments.append((sh, el, true)); folded.append(false)
            case let (nil, el?, wr?): segments.append((el, wr, false)); folded.append(false)
            case let (sh?, nil, wr?): segments.append((sh, wr, true)); folded.append(false)
            case let (sh?, nil, nil):
                // Only the shoulder was found (from the side, or the arm leaves the photo before the
                // elbow): follow the upper arm down the outline as far as it is in the photo.
                if let mask, let end = upperArmEnd(from: sh, body: body, torsoLength: torsoLength, mask: mask) {
                    segments.append((sh, end, true)); folded.append(false)
                }
            default: break
            }
        }
        var ops: [WarpOp] = []
        // Fuller arms push outwards, which bends the picture more than pulling in: gentler.
        let direction: CGFloat = v > 0 ? 0.6 : 1
        for (segmentIndex, (p, q, upper)) in segments.enumerated() {
            let gentle: CGFloat = (folded.indices.contains(segmentIndex) && folded[segmentIndex] ? 0.5 : 1) * direction
            let length = hypot(q.x - p.x, q.y - p.y)
            guard length > 4 else { continue }
            if ProcessInfo.processInfo.environment["ARMFOREONLY"] != nil && upper { continue }
            let along = CGVector(from: p, to: q).normalized
            let across = CGVector(dx: along.dy, dy: -along.dx)
            let typical = reference * (upper ? 0.11 : 0.085)
            // Close samples with overlapping reach, so the arm slims evenly along its length (two far
            // apart samples left a wavy, squeezed look on the skin between them).
            for t in (upper ? [0.2, 0.36, 0.52, 0.68, 0.84] : [0.14, 0.32, 0.5, 0.68, 0.84]) as [CGFloat] {
                let point = CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
                // Each side of the arm where it really is: its outline, or where its colour ends.
                // A side that can't be found isn't moved (it would bend the body or the top beside it).
                let found = ([-1, 1] as [CGFloat]).map { sign in
                    armEdge(point, CGVector(dx: across.dx * sign, dy: across.dy * sign), typical: typical, mask: mask, colours: colours, sideView: sideView)
                }
                if ProcessInfo.processInfo.environment["ARMDBG"] != nil {
                    print(String(format: "arm seg %d %@ t %.2f: %@ | %@", segmentIndex, upper ? "upper" : "fore", t,
                                 found[0].map { String(format: "%.0f%@", $0.half, $0.outline ? "o" : "c") } ?? "-",
                                 found[1].map { String(format: "%.0f%@", $0.half, $0.outline ? "o" : "c") } ?? "-"), "typ", Int(typical), sideView ? "side" : "front")
                }
                // Each side where it really is: the arm's own outline, or a clear colour change at
                // about an arm's width. A side that can't be found (a sleeve the colour of the top,
                // ribbing, shade) takes the width of the other side, or a typical arm's: the whole arm
                // is always slimmed, both sides, from shoulder to wrist. The person is moved as one
                // layer over the clean background, so pulling a side that lies against the body only
                // eases the body beside it a little, it never drags the background.
                func usable(_ f: (half: CGFloat, outline: Bool)?) -> (half: CGFloat, outline: Bool)? {
                    guard let f else { return nil }
                    if f.outline { return f }
                    return f.half >= typical * 0.3 ? f : nil
                }
                var sides = found.map(usable)
                if sides[0] == nil && sides[1] == nil {
                    sides = [(typical, false), (typical, false)]
                } else if sides[0] == nil {
                    sides[0] = (min(sides[1]!.half, typical * 1.4), false)
                } else if sides[1] == nil {
                    sides[1] = (min(sides[0]!.half, typical * 1.4), false)
                }
                for (index, sign) in ([-1, 1] as [CGFloat]).enumerated() {
                    guard let side = sides[index] else { continue }
                    // The edge where it really is; how far it moves stays that of an arm.
                    let half = min(side.half, typical * (sideView ? 2.4 : 1.8))
                    let outward = CGVector(dx: across.dx * sign, dy: across.dy * sign)
                    let at = sideView && side.outline ? side.half : half
                    let edge = CGPoint(x: point.x + outward.dx * at, y: point.y + outward.dy * at)
                    // Against the body: only the arm's edge moves; the body beside it barely stretches.
                    // Free, but the body close behind a gap: the move ends before the body.
                    var outside = half * (side.outline ? 1.1 : 0.45)
                    // A side lying against the body (the person goes on beyond it): the body there
                    // must not be dragged into the arm's place (it bulged into the armpit).
                    var againstBody: CGFloat = 1
                    if !side.outline, let mask, mask.contains(CGPoint(x: edge.x + outward.dx * half * 0.6, y: edge.y + outward.dy * half * 0.6)) {
                        outside = half * 0.12
                        againstBody = 0.6
                    }
                    if side.outline, let gap = gapBeyond(edge, outward, within: outside * 2.45, mask: mask) {
                        // The body just across a narrow gap must not be dragged along (from the side the
                        // arm often hangs right in front of the chest): the move ends inside the gap.
                        outside = sideView ? max(1, gap / 2.6) : max(half * 0.3, gap / 2.6)
                    }
                    let samples: CGFloat = upper ? 5 : 5
                    ops.append(.pull(edge, toward: CGVector(dx: -outward.dx, dy: -outward.dy), by: -v * half * (side.outline ? (sideView ? 0.62 : 0.42) : (sideView ? 0.4 : 0.32)) * gentle * againstBody,
                                     inside: half * 0.85, outside: outside, along: length * 0.6 / samples))
                }
            }
        }
        return ops
    }

    /// Slimmer (or fuller) thighs and calves: each side of each leg segment is pulled in along its
    /// own direction, so it works standing, sitting, crossed and on legs cut off by the photo's edge.
    private static func legWidth(_ body: BodyInfo, mask: MaskBitmap?, value: Double) -> [WarpOp] {
        guard value != 0, let mask, let t = torso(body) else { return [] }
        let v = CGFloat(value)
        let j = body.joints
        var segments: [(CGPoint, CGPoint, Bool)] = []   // from, to, thigh
        for (h, k, a) in [(Joint.leftHip, Joint.leftKnee, Joint.leftAnkle), (.rightHip, .rightKnee, .rightAnkle)] {
            let hip = j[h] ?? (j[k] != nil ? t.hip : nil)
            switch (hip, j[k], j[a]) {
            case let (hp?, kn?, an?): segments += [(hp, kn, true), (kn, an, false)]
            case let (hp?, kn?, nil): segments.append((hp, kn, true))
            case let (nil, kn?, an?): segments.append((kn, an, false))
            case let (hp?, nil, nil) where j[h] != nil:
                // The legs leave the photo before the knee: follow the thigh down the outline.
                var end: CGPoint?
                for f in stride(from: CGFloat(0.2), through: 0.8, by: 0.1) {
                    let p = CGPoint(x: hp.x, y: hp.y - t.length * f)
                    guard p.y > 0, mask.contains(p) else { break }
                    end = p
                }
                if let end, hp.y - end.y > t.length * 0.25 { segments.append((hp, end, true)) }
            default: break
            }
        }
        var ops: [WarpOp] = []
        for (p, q, thigh) in segments {
            let length = hypot(q.x - p.x, q.y - p.y)
            guard length > t.length * 0.15 else { continue }   // seen end-on
            let along = CGVector(from: p, to: q).normalized
            let across = CGVector(dx: along.dy, dy: -along.dx)
            let typical = t.length * (thigh ? 0.16 : 0.1)
            for s in (thigh ? [0.35, 0.62, 0.85] : [0.28, 0.5]) as [CGFloat] {   // feet and shoes stay put
                let point = CGPoint(x: p.x + (q.x - p.x) * s, y: p.y + (q.y - p.y) * s)
                guard mask.contains(point) else { continue }
                let found: [CGFloat?] = [-1, 1].map { (sign: CGFloat) -> CGFloat? in
                    let dir = CGVector(dx: across.dx * sign, dy: across.dy * sign)
                    guard let edge = mask.edge(from: point, direction: dir, maxDistance: typical * 2.2) else { return nil }
                    let half = hypot(edge.x - point.x, edge.y - point.y)
                    return half > typical * 0.3 ? half : nil
                }
                let known = found.compactMap { $0 }
                guard !known.isEmpty else { continue }   // both sides touch something: no clear leg here
                let legHalf = min(known.max()!, typical * 1.6)
                for (index, sign) in ([-1, 1] as [CGFloat]).enumerated() {
                    // The side against the other leg (no outline) moves less.
                    let half = found[index].map { min($0, typical * 1.6) } ?? legHalf
                    let weight: CGFloat = found[index] == nil ? 0.5 : 1
                    let outward = CGVector(dx: across.dx * sign, dy: across.dy * sign)
                    let edge = CGPoint(x: point.x + outward.dx * half, y: point.y + outward.dy * half)
                    ops.append(.pull(edge, toward: CGVector(dx: -outward.dx, dy: -outward.dy), by: -v * half * (v > 0 ? 0.2 : 0.3) * weight,
                                     inside: half * 0.8, outside: half * 1.0, along: length * (thigh ? 0.22 : 0.18)))
                }
            }
        }
        return ops
    }

    /// Neck and shoulders from the main face and the outline below it, for photos where no body was found.
    static func guessedUpperBody(_ analysis: PhotoAnalysis) -> BodyInfo? {
        guard let mask = analysis.personBitmap,
              let face = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }) else { return nil }
        let fh = face.bounds.height
        let neck = CGPoint(x: face.bounds.midX, y: face.bounds.minY - fh * 0.3)
        let y = neck.y - fh * 0.3
        let start = CGPoint(x: neck.x, y: y)
        guard y > 0, mask.contains(start),
              let left = mask.edge(from: start, direction: CGVector(dx: -1, dy: 0), maxDistance: fh * 2.5),
              let right = mask.edge(from: start, direction: CGVector(dx: 1, dy: 0), maxDistance: fh * 2.5) else { return nil }
        // Next to other people the outline can run on into them: then a typical shoulder width.
        let l = max(left.x, neck.x - fh * 1.25), r = min(right.x, neck.x + fh * 1.25)
        guard r - l > fh * 1.3 else { return nil }
        var body = BodyInfo(joints: [:])
        body.joints[.neck] = neck
        body.joints[.nose] = CGPoint(x: face.bounds.midX, y: face.bounds.midY)
        body.joints[.rightShoulder] = CGPoint(x: l + fh * 0.3, y: y)
        body.joints[.leftShoulder] = CGPoint(x: r - fh * 0.3, y: y)
        return body
    }

    /// Where an upper arm without a found elbow ends: straight down from the shoulder (a typical
    /// upper arm length), but only as far as the person's outline reaches in the photo.
    private static func upperArmEnd(from shoulder: CGPoint, body: BodyInfo, torsoLength: CGFloat?, mask: MaskBitmap) -> CGPoint? {
        let length = torsoLength.map { $0 * 0.45 } ?? (shoulderWidth(body) ?? 0) * 0.75
        guard length > 8 else { return nil }
        var end: CGPoint?
        for k in stride(from: CGFloat(0.15), through: 1, by: 0.05) {
            let p = CGPoint(x: shoulder.x, y: shoulder.y - length * k)
            guard p.y > 1, mask.contains(p) else { break }
            end = p
        }
        // A photo cut a little below the shoulders still shows a piece of upper arm worth slimming.
        guard let end, shoulder.y - end.y > length * 0.18 else { return nil }
        return end
    }

    /// Which way the person faces in the picture: +1 right, -1 left, 0 toward or away from the
    /// camera. Votes from the nose against the ears and neck, the knees (sitting: they point
    /// forward) and the outline (the bottom sticks out behind the hips, the belly much less).
    static func facing(_ body: BodyInfo, mask: MaskBitmap?) -> CGFloat {
        let j = body.joints
        var vote: CGFloat = 0
        let shoulders = shoulderWidth(body) ?? 0
        // A guessed hip sits right under the shoulders by construction: it can't show the way the body faces.
        let t = body.guessedRoot ? nil : torso(body)
        if t == nil {
            // No hips to go by: shoulders much wider than the head mean the body faces the camera,
            // however the head is turned.
            let ears = [j[.leftEar], j[.rightEar]].compactMap { $0 }
            let eyes = [j[.leftEye], j[.rightEye]].compactMap { $0 }
            let head = ears.count == 2 ? abs(ears[0].x - ears[1].x) : eyes.count == 2 ? abs(eyes[0].x - eyes[1].x) * 2.3 : 0
            if head > 0, shoulders > head * 1.6 { return 0 }
        }
        // Facing the camera (or showing the back): wide shoulders.
        if let t, shoulders > t.length * 0.55 { return 0 }
        // The body decides; the head only breaks a tie (people often turn the face to the camera
        // while the body stands sideways).
        if let t {
            for knee in [j[.leftKnee], j[.rightKnee]].compactMap({ $0 }) {
                // A knee well in front of the hip (sitting, or a step) shows the front.
                if abs(knee.x - t.hip.x) > t.length * 0.25 { vote += (knee.x > t.hip.x ? 1 : -1) * 1.5 }
            }
            if let mask {
                // The outline at bottom height: the side that reaches further from the hip is the back.
                let down = CGVector(from: t.shoulder, to: t.hip).normalized
                let p = CGPoint(x: t.hip.x + down.dx * t.length * 0.1, y: t.hip.y + down.dy * t.length * 0.1)
                if mask.contains(p),
                   let r = mask.edge(from: p, direction: CGVector(dx: 1, dy: 0), maxDistance: t.length),
                   let l = mask.edge(from: p, direction: CGVector(dx: -1, dy: 0), maxDistance: t.length) {
                    let dr = r.x - p.x, dl = p.x - l.x
                    if max(dr, dl) > min(dr, dl) * 1.35 { vote += (dr > dl ? -1 : 1) * 2 }
                }
            }
        }
        if let nose = j[.nose] {
            var head: CGFloat = 0
            let ears = [j[.leftEar], j[.rightEar]].compactMap { $0 }
            let eyes = [j[.leftEye], j[.rightEye]].compactMap { $0 }
            let eyeGap = eyes.count == 2 ? abs(eyes[0].x - eyes[1].x) : 0
            if ears.count == 1, let ear = ears.first, abs(nose.x - ear.x) > max(eyeGap * 1.5, 4) {
                // A profile: one ear, the nose well to one side of it. The strongest head cue.
                head = (nose.x > ear.x ? 1 : -1) * 2.8
            } else if eyes.count == 2, eyeGap > 2 {
                let middle = (eyes[0].x + eyes[1].x) / 2
                if abs(nose.x - middle) > eyeGap * 0.3 { head = nose.x > middle ? 1 : -1 }
            } else if ears.isEmpty, let neck = j[.neck], abs(nose.x - neck.x) > 2 {
                head = (nose.x > neck.x ? 1 : -1) * 0.6
            }
            vote += head * (t == nil ? 2 : 0.9)
        }
        return vote > 0.5 ? 1 : vote < -0.5 ? -1 : 0
    }

    /// The soft back and underside of the upper arm (between shoulder and elbow): only that
    /// contour moves, so the arm keeps its shape and just loses the bulge.
    private static func upperArms(_ body: BodyInfo, mask: MaskBitmap?, colours: ColourMap?, value: Double) -> [WarpOp] {
        guard value != 0, let mask else { return [] }
        let v = CGFloat(value)
        let j = body.joints
        let t = torso(body)
        let reference = max(shoulderWidth(body) ?? 0, (t?.length ?? (shoulderWidth(body) ?? 100) / 0.8) * 0.8)
        let face = facing(body, mask: mask)
        // The middle of the body: torso, else the neck or head (one shoulder may be hidden).
        let shoulderXs: [CGFloat] = [j[.leftShoulder], j[.rightShoulder]].compactMap { $0?.x }
        let shoulderMid: CGFloat = shoulderXs.isEmpty ? 0 : shoulderXs.reduce(0, +) / CGFloat(shoulderXs.count)
        let headX: CGFloat? = (j[.neck] ?? j[.nose])?.x
        let torsoX: CGFloat? = t.map { ($0.hip.x + $0.shoulder.x) / 2 }
        let centreX: CGFloat = torsoX ?? headX ?? shoulderMid
        var ops: [WarpOp] = []
        for (s, e) in [(Joint.leftShoulder, Joint.leftElbow), (.rightShoulder, .rightElbow)] {
            guard let sh = j[s] else { continue }
            guard let el = j[e] ?? upperArmEnd(from: sh, body: body, torsoLength: t?.length, mask: mask) else { continue }
            let length = hypot(el.x - sh.x, el.y - sh.y)
            guard length > 8 else { continue }
            let along = CGVector(from: sh, to: el).normalized
            let normal = CGVector(dx: along.dy, dy: -along.dx)
            // Which side of the arm is the soft back / underside?
            var side: CGFloat
            if abs(along.dy) < 0.6 {
                // Raised or held out: the underside is the one facing down.
                side = normal.dy < 0 ? 1 : -1
            } else if face != 0 {
                // From the side: the side facing the back of the body.
                side = (normal.dx * -face) > 0 ? 1 : -1
            } else {
                // From the front: the outer side, away from the body.
                let mid = CGPoint(x: (sh.x + el.x) / 2, y: (sh.y + el.y) / 2)
                side = (normal.dx * (mid.x - centreX)) > 0 ? 1 : -1
            }
            let outward = CGVector(dx: normal.dx * side, dy: normal.dy * side)
            let typical = reference * 0.11
            var armOps: [WarpOp] = []
            var onOutline = false
            // One lone spot found only by colour would dent, not slim; on the arm's own outline it's safe.
            defer { if armOps.count >= 2 || onOutline { ops += armOps } }
            for (k, weight) in [(CGFloat(0.35), CGFloat(0.8)), (0.55, 1.0), (0.75, 0.75)] {
                let point = CGPoint(x: sh.x + (el.x - sh.x) * k, y: sh.y + (el.y - sh.y) * k)
                    guard mask.contains(point) else { continue }
                // The arm's own outline, or where its colour ends (in front of the body); not found: no move.
                guard let side = armEdge(point, outward, typical: typical, mask: mask, colours: colours) else { continue }
                if !side.outline {
                    // Found by colour (in front of the body): the arm's other side must be there too.
                    guard let other = armEdge(point, CGVector(dx: -outward.dx, dy: -outward.dy), typical: typical, mask: mask, colours: colours),
                          side.half + other.half > typical * 0.9, side.half + other.half < typical * 3.4 else { continue }
                }
                let half = min(side.half, typical * (face != 0 ? 2.6 : 2.2))
                let at = half
                let edge = CGPoint(x: point.x + outward.dx * at, y: point.y + outward.dy * at)
                var outside = half * (side.outline ? 1.0 : 0.4)
                if side.outline, let gap = gapBeyond(edge, outward, within: outside * 2.45, mask: mask) {
                    outside = max(half * 0.3, gap / 2.6)
                }
                if side.outline { onOutline = true }
                armOps.append(.pull(edge, toward: CGVector(dx: -outward.dx, dy: -outward.dy), by: -v * half * (side.outline ? 0.38 : 0.3) * weight,
                                 inside: half * 0.9, outside: outside, along: length * 0.22))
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
        let face = facing(body, mask: mask)
        let isSideView = face != 0
        var found = sides(at: point, across: across, mask: mask, maxDistance: t.length * 0.8,
                          typicalHalf: isSideView ? t.length * 0.3 : max(sw * 0.45, t.length * 0.3))
        if isSideView {
            // From the side, only the back (the bottom): the side facing away from where the person
            // looks. The belly and the front stay where they are.
            found = found.filter { ($0.inward.dx * face) > 0 }
        }
        return found.map { side in
            let reach = max(side.half, t.length * 0.15)
            return .pull(side.edge, toward: side.inward, by: -v * reach * (isSideView ? 0.22 : 0.12),
                         inside: reach * 0.5, outside: reach * 0.8, along: t.length * 0.25)
        }
    }

    /// Longer legs for legs that don't stand straight: the knee moves away from the hip along the
    /// thigh, and the ankle and foot further along the shin, so each leg gets longer in the direction
    /// it points. Only the person moves; the floor and furniture stay (the warper keeps them).
    private static func bentLegs(_ body: BodyInfo, size: CGFloat, mask: MaskBitmap?, amount: Double) -> [WarpOp] {
        guard amount > 0 else { return [] }
        let j = body.joints
        let a = CGFloat(amount)
        let t = torso(body)
        var ops: [WarpOp] = []
        for (hipName, kneeName, ankleName) in [(Joint.leftHip, Joint.leftKnee, Joint.leftAnkle), (.rightHip, .rightKnee, .rightAnkle)] {
            guard let knee = j[kneeName], let hip = j[hipName] ?? t?.hip else { continue }
            let thigh = hypot(knee.x - hip.x, knee.y - hip.y)
            guard thigh > size * 0.15 else { continue }   // seen end-on: nothing to lengthen in the picture
            let thighDir = CGVector(dx: knee.x - hip.x, dy: knee.y - hip.y).normalized
            let width = size * 0.3
            if let ankle = j[ankleName] {
                let shin = hypot(ankle.x - knee.x, ankle.y - knee.y)
                let gain = (thigh + shin) * 0.1 * a
                ops.append(WarpOp(kind: .push(direction: thighDir, shift: gain * 0.45), center: knee,
                                  reachInside: max(shin, 8) * 0.8, reachOutside: thigh * 0.75, reachAlong: width))
                if shin > size * 0.1 {
                    let shinDir = CGVector(dx: ankle.x - knee.x, dy: ankle.y - knee.y).normalized
                    ops.append(WarpOp(kind: .push(direction: shinDir, shift: gain * 0.55), center: ankle,
                                      reachInside: shin * 0.6, reachOutside: shin * 0.7, reachAlong: width * 0.9))
                }
            } else {
                // The shin runs out of the photo or is hidden: lengthen the thigh only.
                let gain = thigh * 0.12 * a
                ops.append(WarpOp(kind: .push(direction: thighDir, shift: gain), center: knee,
                                  reachInside: thigh * 0.6, reachOutside: thigh * 0.75, reachAlong: width))
            }
        }
        return ops
    }

    private static func legs(_ body: BodyInfo, analysis: PhotoAnalysis, amount: Double) -> LegStretch? {
        guard amount > 0, let t = torso(body) else { return nil }
        let knees = [body.joints[.leftKnee], body.joints[.rightKnee]].compactMap { $0 }
        guard !knees.isEmpty else { return nil }
        let ankles = [body.joints[.leftAnkle], body.joints[.rightAnkle]].compactMap { $0 }
        // Only straight, upright legs can be stretched with a vertical stretch. Sitting, kneeling,
        // crossed or bent legs would drag the chair, table and floor along, so the tool is left out there.
        guard legsAreStraight(body, torso: t) else { return nil }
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

extension Reshaper {
    /// True when the legs stand roughly upright: thighs and shins point down, the knees are not
    /// bent much, and the legs do not cross. Bottom-left pixels, so "down" is -y.
    static func legsAreStraight(_ body: BodyInfo, torso t: (hip: CGPoint, shoulder: CGPoint, length: CGFloat)) -> Bool {
        let j = body.joints
        // The body has to stand upright too (not lying or leaning far).
        let up = CGVector(dx: t.shoulder.x - t.hip.x, dy: t.shoulder.y - t.hip.y).normalized
        guard up.dy > 0.85 else { return false }
        func pointsDown(_ a: CGPoint, _ b: CGPoint, within degrees: CGFloat) -> Bool {
            let v = CGVector(dx: b.x - a.x, dy: b.y - a.y)
            let length = hypot(v.dx, v.dy)
            guard length > 2 else { return false }
            return -v.dy / length > cos(degrees * .pi / 180)
        }
        var legs = 0
        for (hipName, kneeName, ankleName) in [(Joint.leftHip, Joint.leftKnee, Joint.leftAnkle), (.rightHip, .rightKnee, .rightAnkle)] {
            guard let knee = j[kneeName] else { continue }
            let hip = j[hipName] ?? t.hip
            guard pointsDown(hip, knee, within: 25) else { return false }
            // A thigh much shorter than usual is seen end-on: the person sits facing the camera.
            guard hypot(knee.x - hip.x, knee.y - hip.y) > t.length * 0.55 else { return false }
            if let ankle = j[ankleName] {
                guard pointsDown(knee, ankle, within: 30) else { return false }
                let thigh = CGVector(dx: knee.x - hip.x, dy: knee.y - hip.y).normalized
                let shin = CGVector(dx: ankle.x - knee.x, dy: ankle.y - knee.y).normalized
                guard thigh.dx * shin.dx + thigh.dy * shin.dy > cos(35 * .pi / 180) else { return false }
            }
            legs += 1
        }
        guard legs > 0 else { return false }
        // Crossed legs: the knees sit the other way round than the hips.
        if let lh = j[.leftHip], let rh = j[.rightHip], let lk = j[.leftKnee], let rk = j[.rightKnee] {
            let hipOrder = lh.x - rh.x, kneeOrder = lk.x - rk.x
            if hipOrder * kneeOrder < 0, abs(kneeOrder) > t.length * 0.05 { return false }
        }
        return true
    }
}

extension PhotoAnalysis {
    /// The edits that can change this photo. Only edits whose subject is missing from the
    /// photo (no face, no other people, no visible legs …) are left out.
    /// Faces large enough for make-up, eye colour and the other fine face colour tools.
    var makeupFaces: [FaceInfo] { faces.filter { $0.bounds.width >= 70 } }
    /// The visible armpits of the people being edited.
    var armpits: [ArmpitSpot] { bodiesToEdit.flatMap(\.armpits) }

    /// Faces whose eyes can be seen (no sunglasses).
    var openEyeFaces: [FaceInfo] { faces.filter { !$0.sunglasses } }

    func availableFeatures() -> Set<EditFeature> {
        var result = Set<EditFeature>()
        for feature in EditFeature.allCases {
            switch feature {
            case .exposure, .warmth, .contrast, .saturation, .highlights, .shadows, .sharpness, .vignette:
                result.insert(feature)
            case .smoothSkin:
                if !faces.isEmpty { result.insert(feature) }
            case .evenArmpits:
                if !armpits.isEmpty { result.insert(feature) }
            case .brightenEyes:
                if !openEyeFaces.isEmpty { result.insert(feature) }
            case .darkCircles:
                if makeupFaces.contains(where: { !$0.sunglasses }) { result.insert(feature) }
            case .lipColour, .blush, .blemishes:
                // Make-up needs a face big enough to show it (a face of a few dozen pixels only gets smudged).
                if !makeupFaces.isEmpty { result.insert(feature) }
            case .brows:
                if makeupFaces.contains(where: { $0.leftBrow.count >= 3 || $0.rightBrow.count >= 3 }) { result.insert(feature) }
            case .mascara, .eyeColour:
                // Needs an eye open enough to show the lashes and the iris.
                if makeupFaces.contains(where: { face in
                    !face.sunglasses && [face.leftEye, face.rightEye].contains { $0.count >= 6 && $0.boundingBox.height > $0.boundingBox.width * 0.18 }
                }) { result.insert(feature) }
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
                let plan = Reshaper.plan(for: self, recipe: recipe)
                guard !plan.isEmpty else { continue }
                // A body tool that would move next to nothing in this pose (shoulders or neck seen from
                // the side, say) is left out: a slider that changes nothing visible looks broken.
                if feature.group == .body, feature != .lengthenLegs, let body = mainBody,
                   let scale = Reshaper.plausibleSize(of: body, in: self),
                   plan.strongestMove < scale * (feature == .arms || feature == .upperArms ? 0.015 : 0.025) { continue }
                result.insert(feature)
            }
        }
        return result
    }

    /// Why an edit is missing for this photo, in a few words.
    static func missingReason(for feature: EditFeature) -> String {
        switch feature.group {
        case .face, .makeup:
            switch feature {
            case .whitenTeeth: return "no teeth showing"
            case .eyeColour, .mascara, .brightenEyes, .darkCircles: return "eyes closed or covered (sunglasses), or face too small"
            case .brows: return "brows not visible"
            case .lipColour, .blush, .blemishes: return "face too small"
            default: return "no face found"
            }
        case .body:
            switch feature {
            case .evenArmpits: return "arms down or covered, no armpit showing"
            case .arms, .upperArms: return "arm in front of the body and can't be told apart (same colour), so it's left as is"
            case .waist: return "waist covered (an arm, a bag or a hand in front), so it's left as is"
            default: break
            }
            return feature == .lengthenLegs ? "legs not visible" : "not visible enough in this pose"
        case .background:
            switch feature {
            case .removePeople: return "no other people"
            case .straighten: return "horizon already straight"
            default: return "no person found"
            }
        }
    }
}
