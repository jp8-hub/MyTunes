import CoreImage
import Vision

/// One face found in the photo, with landmark points in image pixels
/// (origin at the bottom left, the same as Core Image).
struct FaceInfo {
    var bounds: CGRect
    var leftEye: [CGPoint]
    var rightEye: [CGPoint]
    var nose: [CGPoint]
    var innerLips: [CGPoint]
    var outerLips: [CGPoint]
    var contour: [CGPoint]
    var leftBrow: [CGPoint] = []
    var rightBrow: [CGPoint] = []
    /// The pupil centres (one point each, when found).
    var leftPupil: [CGPoint] = []
    var rightPupil: [CGPoint] = []
    /// Sunglasses cover the eyes: eye colour, mascara, brighter eyes and dark circles leave this face alone.
    var sunglasses = false
}

/// Body joints in image pixels (bottom-left origin).
struct BodyInfo {
    var joints: [VNHumanBodyPoseObservation.JointName: CGPoint]
    /// Armpits that can be seen (arm lifted, bare skin), for "Even armpits".
    var armpits: [ArmpitSpot] = []
    /// The root (hip middle) was guessed from the shoulders, not found: it says nothing about which
    /// way the body faces.
    var guessedRoot = false

    /// Shoulders or hips were found, so body edits have something to hold on to.
    var hasTorso: Bool {
        [.leftShoulder, .rightShoulder, .leftHip, .rightHip].contains { joints[$0] != nil }
    }
}

/// A small grey mask kept in memory so edges can be looked up quickly.
/// Row 0 is the top of the photo; `value(at:)` takes bottom-left image pixels.
struct MaskBitmap {
    var width: Int
    var height: Int
    var pixels: [UInt8]
    /// Size of the photo the mask belongs to.
    var imageSize: CGSize

    func value(at point: CGPoint) -> UInt8 {
        let x = Int(point.x / imageSize.width * CGFloat(width))
        let y = Int((1 - point.y / imageSize.height) * CGFloat(height))
        guard x >= 0, y >= 0, x < width, y < height else { return 0 }
        return pixels[y * width + x]
    }

    func contains(_ point: CGPoint) -> Bool { value(at: point) > 127 }

    /// True when some of the person lies within `radius` of the point (bottom-left pixels).
    func isNear(_ point: CGPoint, within radius: CGFloat) -> Bool {
        if contains(point) { return true }
        for ring in [0.5, 1.0] as [CGFloat] {
            for k in 0..<12 {
                let a = CGFloat(k) * .pi / 6
                if contains(CGPoint(x: point.x + cos(a) * radius * ring, y: point.y + sin(a) * radius * ring)) { return true }
            }
        }
        return false
    }

    /// Walks from `start` along `direction` and returns the first point that is
    /// outside the mask, or nil when it stays inside for `maxDistance` pixels.
    /// The start must be inside the mask.
    func edge(from start: CGPoint, direction: CGVector, maxDistance: CGFloat) -> CGPoint? {
        let length = hypot(direction.dx, direction.dy)
        guard length > 0, contains(start) else { return nil }
        let step = max(1, imageSize.width / CGFloat(width))
        let ux = direction.dx / length, uy = direction.dy / length
        var distance: CGFloat = 0
        while distance < maxDistance {
            distance += step
            let point = CGPoint(x: start.x + ux * distance, y: start.y + uy * distance)
            if !contains(point) { return CGPoint(x: start.x + ux * (distance - step / 2), y: start.y + uy * (distance - step / 2)) }
        }
        return nil
    }

    static func from(_ buffer: CVPixelBuffer, imageSize: CGSize) -> MaskBitmap? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        var pixels = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes)
            for x in 0..<width {
                if format == kCVPixelFormatType_OneComponent32Float {
                    let v = row.load(fromByteOffset: x * 4, as: Float.self)
                    pixels[y * width + x] = UInt8(max(0, min(255, v * 255)))
                } else {
                    pixels[y * width + x] = row.load(fromByteOffset: x, as: UInt8.self)
                }
            }
        }
        return MaskBitmap(width: width, height: height, pixels: pixels, imageSize: imageSize)
    }

    var ciImage: CIImage {
        let data = Data(pixels)
        let image = CIImage(bitmapData: data, bytesPerRow: width, size: CGSize(width: width, height: height),
                            format: .L8, colorSpace: nil)
        return image.scaled(to: imageSize)
    }
}

/// Everything the on-device AI found in a photo. Worked out once per photo,
/// then reused every time a slider moves.
struct PhotoAnalysis {
    var size: CGSize
    var faces: [FaceInfo] = []
    var bodies: [BodyInfo] = []
    /// White where there are people, black elsewhere. Same size as the image.
    var personMask: CIImage?
    /// The same person mask, in memory, for finding body outlines.
    var personBitmap: MaskBitmap?
    /// A small copy of the colours (where an arm in front of the body ends).
    var colours: ColourMap?
    /// How far the horizon is tilted, in radians, when a horizon was found.
    var horizonAngle: Double?
    /// The main person (white) and everyone else (white), each at image size.
    var mainPersonMask: CIImage?
    var otherPeopleMask: CIImage?
    /// Every person found, in a stable left-to-right order, and which one is being edited.
    var people: [PersonInfo] = []
    var mainIndex: Int?
    /// Body edits go to every body found (several chosen people), not just the main one.
    var editsAllBodies = false

    /// The bodies the body edits reshape.
    var bodiesToEdit: [BodyInfo] {
        editsAllBodies ? bodies.filter { $0.joints.count >= 4 && $0.hasTorso } : [mainBody].compactMap { $0 }
    }

    /// A head the body pose found, turned to the side (a profile), where face detection found no
    /// face: a rough face from the nose, eye and ear, for the head-shape tools only (head size and
    /// height, forehead, chin). Make-up and the eye tools need the real face and leave it alone.
    var poseFaces: [FaceInfo] {
        var result: [FaceInfo] = []
        for body in bodiesToEdit {
            let j = body.joints
            guard let nose = j[.nose], let ear = j[.leftEar] ?? j[.rightEar] else { continue }
            // A profile: one ear (the other one is behind the head).
            guard j[.leftEar] == nil || j[.rightEar] == nil else { continue }
            let eye = j[.leftEye] ?? j[.rightEye] ?? CGPoint(x: nose.x * 0.75 + ear.x * 0.25, y: nose.y + abs(nose.x - ear.x) * 0.15)
            let half = hypot(nose.x - ear.x, nose.y - ear.y)
            guard half > 6 else { continue }
            let centre = CGPoint(x: (nose.x + ear.x) / 2, y: (eye.y + ear.y) / 2)
            if faces.contains(where: { $0.bounds.insetBy(dx: -$0.bounds.width * 0.4, dy: -$0.bounds.height * 0.4).contains(centre) }) { continue }
            let dir: CGFloat = nose.x >= ear.x ? 1 : -1
            let fh = half * 1.9, fw = half * 1.25
            let chin = CGPoint(x: nose.x - dir * half * 0.2, y: eye.y - fh * 0.62)
            let jaw = CGPoint(x: ear.x + dir * half * 0.1, y: eye.y - fh * 0.42)
            let bounds = CGRect(x: min(nose.x, ear.x) - half * 0.1, y: chin.y, width: fw, height: fh)
            let noseTip = CGPoint(x: nose.x, y: eye.y - fh * 0.2)
            var face = FaceInfo(bounds: bounds,
                                leftEye: [CGPoint(x: eye.x - 2, y: eye.y), CGPoint(x: eye.x, y: eye.y + 1), CGPoint(x: eye.x + 2, y: eye.y)],
                                rightEye: [], nose: [CGPoint(x: noseTip.x, y: noseTip.y), CGPoint(x: noseTip.x - dir * half * 0.15, y: eye.y - fh * 0.05)],
                                innerLips: [], outerLips: [],
                                contour: [jaw, CGPoint(x: (jaw.x + chin.x) / 2, y: (jaw.y + chin.y) / 2 - fh * 0.04), chin])
            face.sunglasses = false
            result.append(face)
        }
        return result
    }

    static func analyze(_ cgImage: CGImage) -> PhotoAnalysis {
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        var result = PhotoAnalysis(size: size)

        let faceRequest = VNDetectFaceLandmarksRequest()
        let poseRequest = VNDetectHumanBodyPoseRequest()
        let horizonRequest = VNDetectHorizonRequest()
        let segmentationRequest = VNGeneratePersonSegmentationRequest()
        // The share sheet gives very little memory: the balanced outline there (still good at 1024 px).
        segmentationRequest.qualityLevel = Bundle.main.bundleIdentifier?.hasSuffix(".share") == true ? .balanced : .accurate
        segmentationRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let instanceRequest = VNGeneratePersonInstanceMaskRequest()
        // Hands: where the wrists really are (the body pose often puts them halfway up the forearm).
        let handRequest = VNDetectHumanHandPoseRequest()
        handRequest.maximumHandCount = 6

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        // Each request runs on its own so one failure doesn't stop the others.
        for request in [faceRequest, poseRequest, horizonRequest, segmentationRequest, instanceRequest, handRequest] as [VNRequest] {
            do { try handler.perform([request]) } catch { Diag.error("Vision \(type(of: request))", error) }
        }

        result.faces = (faceRequest.results ?? []).compactMap { face in
            faceInfo(face, cropSize: size) { $0 }
        }
        for i in result.faces.indices { result.faces[i].sunglasses = Self.wearsSunglasses(result.faces[i], in: cgImage) }
        result.bodies = (poseRequest.results ?? []).map { bodyInfo($0, cropSize: size) { $0 } }
        let handWrists: [CGPoint] = (handRequest.results ?? []).compactMap { hand in
            guard let w = try? hand.recognizedPoint(.wrist), w.confidence > 0.3 else { return nil }
            return VNImagePointForNormalizedPoint(w.location, Int(size.width), Int(size.height))
        }

        result.horizonAngle = horizonRequest.results?.first.map { Double($0.angle) }

        if let buffer = segmentationRequest.results?.first?.pixelBuffer {
            result.personMask = CIImage(cvPixelBuffer: buffer).scaled(to: size)
            result.personBitmap = MaskBitmap.from(buffer, imageSize: size)
        }

        if let people = instanceRequest.results?.first {
            result.splitPeople(people, handler: handler)
        }
        result.findMissed(in: cgImage)
        // A hand's wrist only for the body of the same person (in a hug the other person's hand is close).
        for i in result.bodies.indices {
            let shoulders = [result.bodies[i].joints[.leftShoulder], result.bodies[i].joints[.rightShoulder], result.bodies[i].joints[.neck]].compactMap { $0 }
            let owner = result.people.first { p in shoulders.contains { p.mask.contains($0) } }
            let own = owner.map { p in handWrists.filter { p.mask.isNear($0, within: 6) } } ?? (result.people.count > 1 ? [] : handWrists)
            result.bodies[i].adoptHandWrists(own)
        }
        result.colours = ColourMap(cgImage)
        // Forearms and hands the cut-out lost (on a light sofa, against a busy wall) are added back
        // from the pose, so reshaping an arm moves all of it.
        if let bitmap = result.personBitmap, ProcessInfo.processInfo.environment["NOARMMASK"] == nil {
            let completed = bitmap.completingArms(of: result.bodies, colours: result.colours)
            result.personBitmap = completed
            result.personMask = completed.ciImage.scaled(to: size)
        }
        let picture = CIImage(cgImage: cgImage)
        for i in result.bodies.indices {
            result.bodies[i].armpits = Armpits.find(result.bodies[i], faces: result.faces, in: picture)
        }
        return result
    }

    // MARK: Stronger detection

    /// One face in image pixels. `map` turns points of the (cropped, enlarged) picture Vision saw into image pixels.
    private static func faceInfo(_ face: VNFaceObservation, cropSize: CGSize, map: (CGPoint) -> CGPoint) -> FaceInfo? {
        guard let marks = face.landmarks else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            (region?.pointsInImage(imageSize: cropSize) ?? []).map(map)
        }
        let box = VNImageRectForNormalizedRect(face.boundingBox, Int(cropSize.width), Int(cropSize.height))
        let a = map(CGPoint(x: box.minX, y: box.minY)), b = map(CGPoint(x: box.maxX, y: box.maxY))
        return FaceInfo(bounds: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y),
                        leftEye: points(marks.leftEye), rightEye: points(marks.rightEye), nose: points(marks.nose),
                        innerLips: points(marks.innerLips), outerLips: points(marks.outerLips),
                        contour: points(marks.faceContour),
                        leftBrow: points(marks.leftEyebrow), rightBrow: points(marks.rightEyebrow),
                        leftPupil: points(marks.leftPupil), rightPupil: points(marks.rightPupil))
    }

    private static func bodyInfo(_ pose: VNHumanBodyPoseObservation, cropSize: CGSize, map: (CGPoint) -> CGPoint) -> BodyInfo {
        var joints: [VNHumanBodyPoseObservation.JointName: CGPoint] = [:]
        do {
            for (name, point) in try pose.recognizedPoints(.all) where point.confidence > 0.25 {
                joints[name] = map(VNImagePointForNormalizedPoint(point.location, Int(cropSize.width), Int(cropSize.height)))
            }
        } catch { Diag.error("body joints", error) }
        return BodyInfo(joints: joints)
    }

    /// A part of the photo (bottom-left pixels), enlarged so its long side is about `long` pixels,
    /// with a function that maps its points back into the photo.
    private static func crop(_ image: CGImage, _ rect: CGRect, long: CGFloat) -> (CGImage, CGSize, (CGPoint) -> CGPoint)? {
        let r = rect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
        guard r.width >= 12, r.height >= 12 else { return nil }
        let scale = min(4, max(1, long / max(r.width, r.height)))
        let enlarged = CIImage(cgImage: image).cropped(to: r)
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        let out = CGRect(x: 0, y: 0, width: (r.width * scale).rounded(.down), height: (r.height * scale).rounded(.down))
        guard let cg = PhotoEditor.context.createCGImage(enlarged, from: out, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return (cg, out.size, { CGPoint(x: r.minX + $0.x / scale, y: r.minY + $0.y / scale) })
    }

    private static func perform(_ request: VNRequest, on image: CGImage) -> Bool {
        do { try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([request]); return true } catch {
            Diag.error("Vision \(type(of: request)) on a crop", error); return false
        }
    }

    /// Second look at the parts of the photo where people are: small faces and bodies that the
    /// whole-photo pass missed are found again on an enlarged crop, faces too small for good
    /// landmarks are measured again, and a body that still has no joints gets them estimated
    /// from its outline and face.
    private mutating func findMissed(in image: CGImage) {
        let personBoxes: [CGRect] = people.isEmpty ? [personBitmap?.box()].compactMap { $0 } : people.map(\.box)

        // 1. Small faces: measure again on an enlarged crop, for sharper landmarks.
        for (i, face) in faces.enumerated() where face.bounds.width < 160 {
            let box = face.bounds.insetBy(dx: -face.bounds.width * 0.6, dy: -face.bounds.height * 0.6)
            guard let (cg, cropSize, map) = Self.crop(image, box, long: 640) else { continue }
            let request = VNDetectFaceLandmarksRequest()
            guard Self.perform(request, on: cg) else { continue }
            let found = (request.results ?? []).compactMap { Self.faceInfo($0, cropSize: cropSize, map: map) }
            if let better = found.max(by: { $0.bounds.overlap(face.bounds) < $1.bounds.overlap(face.bounds) }),
               better.bounds.overlap(face.bounds) > 0.3 { faces[i] = better }
        }

        // 2. People with no face: look for one in the top part of the person, enlarged.
        for box in personBoxes where !faces.contains(where: { box.contains($0.bounds.center) }) {
            let head = CGRect(x: box.minX - box.width * 0.1, y: box.maxY - min(box.height, max(box.width, box.height * 0.35)),
                              width: box.width * 1.2, height: min(box.height, max(box.width, box.height * 0.35)) + box.height * 0.05)
            guard let (cg, cropSize, map) = Self.crop(image, head, long: 900) else { continue }
            let request = VNDetectFaceLandmarksRequest()
            guard Self.perform(request, on: cg) else { continue }
            for face in (request.results ?? []).compactMap({ Self.faceInfo($0, cropSize: cropSize, map: map) })
            where !faces.contains(where: { $0.bounds.overlap(face.bounds) > 0.3 }) {
                faces.append(face)
                Diag.log("Found a face on a closer look at \(Int(face.bounds.width)) px wide")
            }
        }

        // 2b. A head the body pose sees but no face was found on (turned away a little, small,
        // in shade): a tight, enlarged crop around just that head.
        for body in bodies {
            let j = body.joints
            let headPoints = [j[.nose], j[.leftEye], j[.rightEye], j[.leftEar], j[.rightEar]].compactMap { $0 }
            guard !headPoints.isEmpty else { continue }
            let centre = CGPoint(x: headPoints.map(\.x).reduce(0, +) / CGFloat(headPoints.count),
                                 y: headPoints.map(\.y).reduce(0, +) / CGFloat(headPoints.count))
            var head: CGFloat = 24
            if let n = j[.neck] { head = max(head, hypot(centre.x - n.x, centre.y - n.y) * 1.4) }
            if let l = j[.leftShoulder], let r = j[.rightShoulder] { head = max(head, hypot(l.x - r.x, l.y - r.y) * 0.45) }
            for (e, r) in [(j[.leftEye], j[.leftEar]), (j[.rightEye], j[.rightEar])] { if let e, let r { head = max(head, hypot(e.x - r.x, e.y - r.y) * 2.6) } }
            guard !faces.contains(where: { $0.bounds.insetBy(dx: -$0.bounds.width * 0.3, dy: -$0.bounds.height * 0.3).contains(centre) }) else { continue }
            let box = CGRect(x: centre.x - head * 1.2, y: centre.y - head * 1.2, width: head * 2.4, height: head * 2.4)
            guard let (cg, cropSize, map) = Self.crop(image, box, long: 640) else { continue }
            let request = VNDetectFaceLandmarksRequest()
            guard Self.perform(request, on: cg) else { continue }
            for face in (request.results ?? []).compactMap({ Self.faceInfo($0, cropSize: cropSize, map: map) })
            where hypot(face.bounds.midX - centre.x, face.bounds.midY - centre.y) < head * 0.8
                && !faces.contains(where: { $0.bounds.overlap(face.bounds) > 0.3 }) {
                faces.append(face)
                Diag.log("Found a face around the body's head at \(Int(face.bounds.width)) px wide")
            }
        }

        // 3. People with no body: run body pose on just that person, enlarged.
        for box in personBoxes where !bodies.contains(where: { body in
            body.hasTorso && body.joints.values.filter { box.contains($0) }.count * 2 >= body.joints.count
        }) {
            let padded = box.insetBy(dx: -box.width * 0.15, dy: -box.height * 0.08)
            guard let (cg, cropSize, map) = Self.crop(image, padded, long: 1000) else { continue }
            let request = VNDetectHumanBodyPoseRequest()
            guard Self.perform(request, on: cg) else { continue }
            if let best = (request.results ?? []).map({ Self.bodyInfo($0, cropSize: cropSize, map: map) })
                .max(by: { $0.joints.count < $1.joints.count }), best.hasTorso {
                bodies.append(best)
                Diag.log("Found a body on a closer look: \(best.joints.count) joints")
            }
        }

        // 4. Still no usable body for a person: estimate shoulders and hips from the outline and face.
        for box in personBoxes where !bodies.contains(where: { body in
            body.hasTorso && body.joints.values.filter { box.contains($0) }.count * 2 >= body.joints.count
        }) {
            if let body = estimatedBody(in: box) { bodies.append(body); Diag.log("Estimated a body from the outline") }
        }
    }

    /// Shoulders (and hips when they are in the photo) from the person's outline, measured below their face.
    private func estimatedBody(in box: CGRect) -> BodyInfo? {
        guard let mask = people.first(where: { $0.box == box })?.mask ?? personBitmap,
              let face = faces.filter({ box.contains($0.bounds.center) }).max(by: { $0.bounds.width < $1.bounds.width }) else { return nil }
        let fh = face.bounds.height, cx = face.bounds.midX
        /// Left and right outline of the person on a row, walking out from the middle.
        func row(_ y: CGFloat) -> (CGFloat, CGFloat)? {
            guard y > 0, y < size.height else { return nil }
            let start = CGPoint(x: cx, y: y)
            guard mask.contains(start),
                  let l = mask.edge(from: start, direction: CGVector(dx: -1, dy: 0), maxDistance: fh * 3),
                  let r = mask.edge(from: start, direction: CGVector(dx: 1, dy: 0), maxDistance: fh * 3) else { return nil }
            return (l.x, r.x)
        }
        var joints: [VNHumanBodyPoseObservation.JointName: CGPoint] = [:]
        let neckY = face.bounds.minY - fh * 0.25
        joints[.neck] = CGPoint(x: cx, y: neckY)
        joints[.nose] = CGPoint(x: cx, y: face.bounds.midY)
        let shoulderY = face.bounds.minY - fh * 0.55
        if let (l, r) = row(shoulderY), r - l > fh * 1.1 {
            let inset = (r - l) * 0.1
            joints[.leftShoulder] = CGPoint(x: r - inset, y: shoulderY)   // the person's left is on the right
            joints[.rightShoulder] = CGPoint(x: l + inset, y: shoulderY)
        }
        let hipY = face.bounds.minY - fh * 2.9
        if let (l, r) = row(hipY), r - l > fh * 0.8 {
            let inset = (r - l) * 0.22
            joints[.leftHip] = CGPoint(x: r - inset, y: hipY)
            joints[.rightHip] = CGPoint(x: l + inset, y: hipY)
        }
        return joints.count >= 4 ? BodyInfo(joints: joints) : nil
    }

    /// Picks the main person (big and near the middle) and collects everyone else.
    private mutating func splitPeople(_ observation: VNInstanceMaskObservation, handler: VNImageRequestHandler) {
        let all = observation.allInstances
        guard !all.isEmpty else { return }
        var best: (label: Int, score: Double)?
        var bitmaps: [Int: MaskBitmap] = [:]
        for label in all {
            guard let buffer = try? observation.generateMask(forInstances: IndexSet(integer: label)),
                  let bitmap = MaskBitmap.from(buffer, imageSize: size) else { continue }
            bitmaps[label] = bitmap
            var count = 0, sumX = 0, sumY = 0
            for y in stride(from: 0, to: bitmap.height, by: 2) {
                for x in stride(from: 0, to: bitmap.width, by: 2) where bitmap.pixels[y * bitmap.width + x] > 127 {
                    count += 1; sumX += x; sumY += y
                }
            }
            guard count > 0 else { continue }
            let cx = Double(sumX) / Double(count) / Double(bitmap.width)
            let cy = Double(sumY) / Double(count) / Double(bitmap.height)
            let offCentre = hypot(cx - 0.5, cy - 0.5)
            let score = Double(count) * (1.2 - offCentre)
            if best == nil || score > best!.score { best = (label, score) }
        }
        guard let main = best?.label else { return }
        // Everyone, left to right, so the person picker shows them in the order seen in the photo.
        people = all.compactMap { label -> PersonInfo? in
            guard let bitmap = bitmaps[label], let box = bitmap.box() else { return nil }
            return PersonInfo(mask: bitmap, box: box)
        }.sorted { $0.box.midX < $1.box.midX }
        if let mainBox = bitmaps[main]?.box() { mainIndex = people.firstIndex { $0.box == mainBox } }
        mainPersonMask = bitmaps[main]?.ciImage
        let others = IndexSet(all.filter { $0 != main && bitmaps[$0] != nil })
        if !others.isEmpty, let buffer = try? observation.generateMask(forInstances: others) {
            otherPeopleMask = MaskBitmap.from(buffer, imageSize: size)?.ciImage
        }
    }

    /// The main person's body: the biggest one, with enough joints found to work with.
    var mainBody: BodyInfo? {
        func score(_ body: BodyInfo) -> CGFloat {
            let box = Array(body.joints.values).boundingBox
            return (box.width + box.height) * CGFloat(min(body.joints.count, 12))
        }
        let usable = bodies.filter { $0.joints.count >= 4 }
        // The person being edited (the one tapped, or the main one): their own skeleton, never the
        // biggest one of someone beside them.
        if let i = mainIndex, people.indices.contains(i) {
            let mask = people[i].mask
            func inside(_ body: BodyInfo) -> CGFloat {
                let pts = Array(body.joints.values)
                return pts.isEmpty ? 0 : CGFloat(pts.filter { mask.contains($0) }.count) / CGFloat(pts.count)
            }
            let theirs = usable.filter { inside($0) > 0.6 }
            if let best = (theirs.filter(\.hasTorso).isEmpty ? theirs : theirs.filter(\.hasTorso)).max(by: { score($0) < score($1) }) {
                return best
            }
        }
        // A body with shoulders or hips beats one where only the head was found.
        let withTorso = usable.filter(\.hasTorso)
        return (withTorso.isEmpty ? usable : withTorso).max { score($0) < score($1) }
    }
}

extension CIImage {
    /// Stretches an image so its extent is exactly (0, 0, size).
    func scaled(to size: CGSize) -> CIImage {
        let moved = transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        return moved.transformed(by: CGAffineTransform(scaleX: size.width / extent.width,
                                                       y: size.height / extent.height))
    }
}

extension PhotoAnalysis {
    /// The same analysis for a copy of the photo scaled by `factor`: used for the fast,
    /// smaller preview while a slider is being dragged.
    /// A face with every point moved by `t`.
    /// Sunglasses over the eyes, from Vision's image classifier on the band around the eyes
    /// (sunglasses score 0.8–0.95 there, bare eyes and clear glasses below 0.05).
    static func wearsSunglasses(_ face: FaceInfo, in cgImage: CGImage) -> Bool {
        let b = face.bounds
        guard b.width >= 40 else { return false }
        let H = CGFloat(cgImage.height)
        let band = CGRect(x: b.minX - b.width * 0.1, y: b.minY + b.height * 0.35, width: b.width * 1.2, height: b.height * 0.6)
        let flipped = CGRect(x: band.minX, y: H - band.maxY, width: band.width, height: band.height)
            .intersection(CGRect(x: 0, y: 0, width: CGFloat(cgImage.width), height: H)).integral
        guard flipped.width >= 20, let crop = cgImage.cropping(to: flipped) else { return false }
        let request = VNClassifyImageRequest()
        try? VNImageRequestHandler(cgImage: crop).perform([request])
        return (request.results ?? []).contains { $0.identifier == "sunglasses" && $0.confidence > 0.35 }
    }

    static func moved(_ face: FaceInfo, by t: CGAffineTransform) -> FaceInfo {
        func points(_ list: [CGPoint]) -> [CGPoint] { list.map { $0.applying(t) } }
        var f = face
        f.bounds = face.bounds.applying(t)
        f.leftEye = points(face.leftEye)
        f.rightEye = points(face.rightEye)
        f.nose = points(face.nose)
        f.innerLips = points(face.innerLips)
        f.outerLips = points(face.outerLips)
        f.contour = points(face.contour)
        f.leftBrow = points(face.leftBrow)
        f.rightBrow = points(face.rightBrow)
        f.leftPupil = points(face.leftPupil)
        f.rightPupil = points(face.rightPupil)
        return f
    }

    /// One face found by Vision on a whole picture of `size` pixels.
    static func faceInfo(_ face: VNFaceObservation, size: CGSize) -> FaceInfo? {
        faceInfo(face, cropSize: size) { $0 }
    }

    /// Faces, joints and outlines moved by `t` (a shift for Live Photo frames; masks move along).
    func transformed(by t: CGAffineTransform, size newSize: CGSize) -> PhotoAnalysis {
        var result = self
        result.size = newSize
        let frame = CGRect(origin: .zero, size: newSize)
        result.faces = faces.map { Self.moved($0, by: t) }
        result.bodies = bodies.map { body in
            var b = body
            b.joints = body.joints.mapValues { $0.applying(t) }
            b.armpits = body.armpits.map { ArmpitSpot(centre: $0.centre.applying(t), radius: $0.radius * abs(t.a), skin: $0.skin) }
            return b
        }
        result.colours = nil   // moved frames: the colours no longer line up
        result.personMask = personMask?.transformed(by: t).cropped(to: frame)
        result.mainPersonMask = mainPersonMask?.transformed(by: t).cropped(to: frame)
        result.otherPeopleMask = otherPeopleMask?.transformed(by: t).cropped(to: frame)
        return result
    }

    func scaled(by factor: CGFloat) -> PhotoAnalysis {
        let t = CGAffineTransform(scaleX: factor, y: factor)
        var result = self
        result.size = CGSize(width: (size.width * factor).rounded(), height: (size.height * factor).rounded())
        result.faces = faces.map { Self.moved($0, by: t) }
        result.bodies = bodies.map { body in
            var b = body
            b.joints = body.joints.mapValues { $0.applying(t) }
            b.armpits = body.armpits.map { ArmpitSpot(centre: $0.centre.applying(t), radius: $0.radius * abs(t.a), skin: $0.skin) }
            return b
        }
        result.personMask = personMask?.scaled(to: result.size)
        result.mainPersonMask = mainPersonMask?.scaled(to: result.size)
        result.otherPeopleMask = otherPeopleMask?.scaled(to: result.size)
        result.people = people.map { person in
            var p = person
            p.mask.imageSize = result.size
            p.box = person.box.applying(t)
            return p
        }
        result.personBitmap = personBitmap.map { bitmap in
            var b = bitmap
            b.imageSize = result.size
            return b
        }
        result.colours?.imageSize = result.size
        return result
    }
}

/// One person in the photo: their outline and where they are (bottom-left image pixels).
struct PersonInfo {
    var mask: MaskBitmap
    var box: CGRect
}

extension CGRect {
    /// How much two boxes overlap: the shared area over the smaller box's area (0...1).
    func overlap(_ other: CGRect) -> CGFloat {
        let shared = intersection(other)
        guard !shared.isNull, width > 0, height > 0, other.width > 0, other.height > 0 else { return 0 }
        return shared.width * shared.height / min(width * height, other.width * other.height)
    }
}

extension MaskBitmap {
    /// Box (bottom-left image pixels) around the mask, or nil when it is empty.
    func box() -> CGRect? {
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) where pixels[y * width + x] > 127 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        let sx = imageSize.width / CGFloat(width), sy = imageSize.height / CGFloat(height)
        // Rows are top-left; flip to bottom-left.
        return CGRect(x: CGFloat(minX) * sx, y: imageSize.height - CGFloat(maxY + 2) * sy,
                      width: CGFloat(maxX - minX + 2) * sx, height: CGFloat(maxY - minY + 2) * sy)
    }
}

extension PhotoAnalysis {
    /// The same analysis with only one person to edit: their face and body get the edits,
    /// everyone else counts as "other people" (and stays as they are unless erased).
    func focused(on index: Int) -> PhotoAnalysis {
        guard people.indices.contains(index), people.count > 1 else { return self }
        var result = self
        let person = people[index]
        func inside(_ point: CGPoint) -> Bool { person.mask.contains(point) }
        result.faces = faces.filter { face in
            inside(CGPoint(x: face.bounds.midX, y: face.bounds.midY))
        }
        result.bodies = bodies.filter { body in
            let points = Array(body.joints.values)
            return !points.isEmpty && points.filter(inside).count * 2 >= points.count
        }
        result.mainIndex = index
        result.mainPersonMask = person.mask.ciImage
        // Outlines and the "only people move" protection use the chosen person alone,
        // so people standing next to them are not pulled along.
        result.personBitmap = person.mask
        // Everyone else: all people minus the chosen one.
        let others = people.indices.filter { $0 != index }.map { people[$0].mask }
        if var merged = others.first {
            for other in others.dropFirst() {
                for i in merged.pixels.indices where other.pixels.indices.contains(i) {
                    merged.pixels[i] = max(merged.pixels[i], other.pixels[i])
                }
            }
            result.otherPeopleMask = merged.ciImage
        } else {
            result.otherPeopleMask = nil
        }
        return result
    }

    /// The person whose middle is nearest to a point given as a fraction of the photo (0...1, bottom-left).
    func personIndex(nearest point: CGPoint) -> Int? {
        people.indices.min { a, b in
            func d(_ i: Int) -> CGFloat {
                let box = people[i].box
                return hypot(box.midX / size.width - point.x, box.midY / size.height - point.y)
            }
            return d(a) < d(b)
        }
    }

    /// Middle of a person as a fraction of the photo (0...1, bottom-left).
    func normalizedCentre(of index: Int) -> CGPoint? {
        guard people.indices.contains(index) else { return nil }
        let box = people[index].box
        return CGPoint(x: box.midX / size.width, y: box.midY / size.height)
    }
}
