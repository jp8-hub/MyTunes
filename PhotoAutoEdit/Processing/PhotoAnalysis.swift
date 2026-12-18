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
}

/// Body joints in image pixels (bottom-left origin).
struct BodyInfo {
    var joints: [VNHumanBodyPoseObservation.JointName: CGPoint]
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
    /// How far the horizon is tilted, in radians, when a horizon was found.
    var horizonAngle: Double?
    /// The main person (white) and everyone else (white), each at image size.
    var mainPersonMask: CIImage?
    var otherPeopleMask: CIImage?

    static func analyze(_ cgImage: CGImage) -> PhotoAnalysis {
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        var result = PhotoAnalysis(size: size)

        let faceRequest = VNDetectFaceLandmarksRequest()
        let poseRequest = VNDetectHumanBodyPoseRequest()
        let horizonRequest = VNDetectHorizonRequest()
        let segmentationRequest = VNGeneratePersonSegmentationRequest()
        segmentationRequest.qualityLevel = .accurate
        segmentationRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let instanceRequest = VNGeneratePersonInstanceMaskRequest()

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        // Each request runs on its own so one failure doesn't stop the others.
        for request in [faceRequest, poseRequest, horizonRequest, segmentationRequest, instanceRequest] as [VNRequest] {
            try? handler.perform([request])
        }

        result.faces = (faceRequest.results ?? []).compactMap { face in
            guard let marks = face.landmarks else { return nil }
            func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                region?.pointsInImage(imageSize: size) ?? []
            }
            let box = VNImageRectForNormalizedRect(face.boundingBox, cgImage.width, cgImage.height)
            return FaceInfo(bounds: box,
                            leftEye: points(marks.leftEye),
                            rightEye: points(marks.rightEye),
                            nose: points(marks.nose),
                            innerLips: points(marks.innerLips),
                            outerLips: points(marks.outerLips),
                            contour: points(marks.faceContour))
        }

        result.bodies = (poseRequest.results ?? []).map { pose in
            var joints: [VNHumanBodyPoseObservation.JointName: CGPoint] = [:]
            if let all = try? pose.recognizedPoints(.all) {
                for (name, point) in all where point.confidence > 0.3 {
                    joints[name] = VNImagePointForNormalizedPoint(point.location, cgImage.width, cgImage.height)
                }
            }
            return BodyInfo(joints: joints)
        }

        result.horizonAngle = horizonRequest.results?.first.map { Double($0.angle) }

        if let buffer = segmentationRequest.results?.first?.pixelBuffer {
            result.personMask = CIImage(cvPixelBuffer: buffer).scaled(to: size)
            result.personBitmap = MaskBitmap.from(buffer, imageSize: size)
        }

        if let people = instanceRequest.results?.first {
            result.splitPeople(people, handler: handler)
        }
        return result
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
        return bodies.filter { $0.joints.count >= 4 }.max { score($0) < score($1) }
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
    func scaled(by factor: CGFloat) -> PhotoAnalysis {
        let t = CGAffineTransform(scaleX: factor, y: factor)
        func points(_ list: [CGPoint]) -> [CGPoint] { list.map { $0.applying(t) } }
        var result = self
        result.size = CGSize(width: (size.width * factor).rounded(), height: (size.height * factor).rounded())
        result.faces = faces.map { face in
            var f = face
            f.bounds = face.bounds.applying(t)
            f.leftEye = points(face.leftEye)
            f.rightEye = points(face.rightEye)
            f.nose = points(face.nose)
            f.innerLips = points(face.innerLips)
            f.outerLips = points(face.outerLips)
            f.contour = points(face.contour)
            return f
        }
        result.bodies = bodies.map { body in
            var b = body
            b.joints = body.joints.mapValues { $0.applying(t) }
            return b
        }
        result.personMask = personMask?.scaled(to: result.size)
        result.mainPersonMask = mainPersonMask?.scaled(to: result.size)
        result.otherPeopleMask = otherPeopleMask?.scaled(to: result.size)
        result.personBitmap = personBitmap.map { bitmap in
            var b = bitmap
            b.imageSize = result.size
            return b
        }
        return result
    }
}
