import CoreGraphics
import Vision

/// The person cut-out from the phone often loses a forearm or a hand lying on something light
/// (a white sofa, a table) or against a busy background. Everything that isn't in the cut-out
/// stays put when the body is reshaped, so such an arm was only slimmed in part, or not at all.
/// Here the arms are completed from the pose: along each arm (shoulder, elbow, wrist and the hand
/// beyond), pixels close to the arm's line that have the arm's colour (skin or sleeve) rather
/// than the colour of the background beside it are added to the cut-out.
extension MaskBitmap {
    private typealias Joint = VNHumanBodyPoseObservation.JointName

    func completingArms(of bodies: [BodyInfo], colours: ColourMap?) -> MaskBitmap {
        guard let colours else { return self }
        var out = self
        let sx = CGFloat(width) / imageSize.width, sy = CGFloat(height) / imageSize.height
        for body in bodies {
            let j = body.joints
            for (s, e, w) in [(Joint.leftShoulder, Joint.leftElbow, Joint.leftWrist), (.rightShoulder, .rightElbow, .rightWrist)] {
                guard let el = j[e] else { continue }
                var chain: [(CGPoint, CGPoint, CGFloat)] = []   // from, to, half width
                // Forearm and hand only: those are what the cut-out loses (an upper arm lies against
                // the body, and adding to it there only moved the background behind it).
                if let wr0 = j[w] {
                    let wr = j[s].map { Reshaper.fullWrist(shoulder: $0, elbow: el, wrist: wr0, mask: self) } ?? wr0
                    let l = hypot(wr.x - el.x, wr.y - el.y)
                    chain.append((el, wr, l * 0.17))
                    // The hand beyond the wrist.
                    let hand = CGPoint(x: wr.x + (wr.x - el.x) * 0.45, y: wr.y + (wr.y - el.y) * 0.45)
                    chain.append((wr, hand, l * 0.2))
                }
                for (p, q, half) in chain {
                    let length = hypot(q.x - p.x, q.y - p.y)
                    guard length > 4, half > 2 else { continue }
                    let along = CGVector(dx: (q.x - p.x) / length, dy: (q.y - p.y) / length)
                    let across = CGVector(dx: along.dy, dy: -along.dx)
                    // The arm's own colours, along its middle, and the background's beside it (only
                    // what the cut-out says is not person).
                    var armColours: [SIMD3<Float>] = [], backColours: [SIMD3<Float>] = []
                    for t in stride(from: CGFloat(0.1), through: 0.9, by: 0.2) {
                        let c = CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
                        if let a = colours.average(at: c, radius: half * 0.3) { armColours.append(a) }
                        for sign in [-1, 1] as [CGFloat] {
                            let b = CGPoint(x: c.x + across.dx * sign * half * 2.4, y: c.y + across.dy * sign * half * 2.4)
                            if !contains(b), let bc = colours.colour(at: b) { backColours.append(bc) }
                        }
                    }
                    guard !armColours.isEmpty else { continue }
                    // Only where the cut-out really lost part of this arm (its middle line leaves
                    // the cut-out): an arm that is all there is left exactly as it is.
                    var onAxis = 0, inMask = 0
                    for t in stride(from: CGFloat(0.05), through: 0.95, by: 0.05) {
                        onAxis += 1
                        if contains(CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)) { inMask += 1 }
                    }
                    guard CGFloat(inMask) < CGFloat(onAxis) * 0.85 else { continue }
                    // Where the arm can't be told from the background by colour, nothing is added.
                    let reach = half * 1.15
                    let minX = Int((min(p.x, q.x) - reach) * sx), maxX = Int((max(p.x, q.x) + reach) * sx)
                    let minY = Int((imageSize.height - max(p.y, q.y) - reach) * sy), maxY = Int((imageSize.height - min(p.y, q.y) + reach) * sy)
                    for y in max(0, minY)...min(height - 1, max(0, maxY)) {
                        for x in max(0, minX)...min(width - 1, max(0, maxX)) {
                            let i = y * width + x
                            guard out.pixels[i] < 200 else { continue }
                            let pt = CGPoint(x: (CGFloat(x) + 0.5) / sx, y: imageSize.height - (CGFloat(y) + 0.5) / sy)
                            let rx = pt.x - p.x, ry = pt.y - p.y
                            let t = rx * along.dx + ry * along.dy
                            guard t >= 0, t <= length else { continue }
                            let d = abs(rx * across.dx + ry * across.dy)
                            guard d <= reach, let c = colours.colour(at: pt) else { continue }
                            let toArm = armColours.map { ColourMap.difference($0, c) }.min() ?? 1
                            let toBack = backColours.map { ColourMap.difference($0, c) }.min() ?? 1
                            // Clearly the arm's colour, and clearly not the background's.
                            guard toArm < 0.1, toArm < toBack * 0.5 else { continue }
                            // Softly towards the edge of where an arm can be.
                            let edge = max(0, min(1, (reach - d) / (half * 0.3)))
                            let v = UInt8(255 * edge)
                            if v > out.pixels[i] { out.pixels[i] = v }
                        }
                    }
                }
            }
        }
        return out
    }
}

extension BodyInfo {
    /// The body pose often puts a wrist well short of the real one; a hand found on its own knows
    /// better. A hand's wrist replaces the pose's when it lies along that forearm, a little further
    /// out (or where the pose found no wrist at all, close to that elbow).
    mutating func adoptHandWrists(_ wrists: [CGPoint]) {
        typealias J = VNHumanBodyPoseObservation.JointName
        for (s, e, w) in [(J.leftShoulder, J.leftElbow, J.leftWrist), (.rightShoulder, .rightElbow, .rightWrist)] {
            guard let sh = joints[s], let el = joints[e] else { continue }
            let lu = hypot(el.x - sh.x, el.y - sh.y)
            guard lu > 4 else { continue }
            let other = (e == J.leftElbow ? joints[J.rightElbow] : joints[J.leftElbow])
            // A pose wrist much nearer the other elbow is the other arm's hand (the pose mixed them
            // up): it is not trusted, a hand found here decides, else this forearm is left alone.
            var poseWrist = joints[w]
            if let wr = poseWrist, let o = other, hypot(wr.x - o.x, wr.y - o.y) < hypot(wr.x - el.x, wr.y - el.y) * 0.8 {
                poseWrist = nil
                joints[w] = nil
            }
            var best: (CGPoint, CGFloat)?
            for hw in wrists {
                let lf = hypot(hw.x - el.x, hw.y - el.y)
                // A forearm is roughly 0.6 to 1.1 upper arms long.
                guard lf > lu * 0.45, lf < lu * 1.25 else { continue }
                if let wr = poseWrist {
                    // Along the pose's forearm (within ~35°) and not shorter than it.
                    let a = CGVector(dx: wr.x - el.x, dy: wr.y - el.y), b = CGVector(dx: hw.x - el.x, dy: hw.y - el.y)
                    let la = hypot(a.dx, a.dy)
                    guard la > 1 else { continue }
                    let cos = (a.dx * b.dx + a.dy * b.dy) / (la * lf)
                    guard cos > 0.82, lf >= la * 0.95 else { continue }
                    let off = hypot(hw.x - wr.x, hw.y - wr.y)
                    if best == nil || off < best!.1 { best = (hw, off) }
                } else {
                    if best == nil || lf < best!.1 { best = (hw, lf) }
                }
            }
            // The other arm's hand must not be taken: it has to be nearer this elbow than the other.
            if let b = best?.0 {
                if let o = other, hypot(b.x - o.x, b.y - o.y) < hypot(b.x - el.x, b.y - el.y) { continue }
                joints[w] = b
            }
        }
    }
}
