import CoreImage
import UIKit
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

/// Everything the on-device AI found in a photo. Worked out once per photo,
/// then reused every time a slider moves.
struct PhotoAnalysis {
    var size: CGSize
    var faces: [FaceInfo] = []
    var bodies: [BodyInfo] = []
    /// White where there are people, black elsewhere. Same size as the image.
    var personMask: CIImage?
    /// People boxes in normalized coordinates (bottom-left origin).
    var people: [CGRect] = []
    /// How far the horizon is tilted, in radians.
    var horizonAngle: Double?
    /// Separate objects and people the photo contains, used for erasing.
    var instances: VNInstanceMaskObservation?

    static func analyze(_ cgImage: CGImage) -> PhotoAnalysis {
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        var result = PhotoAnalysis(size: size)

        let faceRequest = VNDetectFaceLandmarksRequest()
        let poseRequest = VNDetectHumanBodyPoseRequest()
        let humanRequest = VNDetectHumanRectanglesRequest()
        humanRequest.upperBodyOnly = false
        let horizonRequest = VNDetectHorizonRequest()
        let segmentationRequest = VNGeneratePersonSegmentationRequest()
        segmentationRequest.qualityLevel = .accurate
        segmentationRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let instanceRequest = VNGenerateForegroundInstanceMaskRequest()

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        // Each request runs on its own so one failure doesn't stop the others.
        for request in [faceRequest, poseRequest, humanRequest, horizonRequest, segmentationRequest, instanceRequest] as [VNRequest] {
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

        result.people = (humanRequest.results ?? []).map(\.boundingBox)
        result.horizonAngle = horizonRequest.results?.first.map { Double($0.angle) }

        if let buffer = segmentationRequest.results?.first?.pixelBuffer {
            result.personMask = CIImage(cvPixelBuffer: buffer).scaled(to: size)
        }
        result.instances = instanceRequest.results?.first
        return result
    }

    /// Which object or person (if any) sits at a normalized point (bottom-left origin).
    func instance(at point: CGPoint) -> Int? {
        guard let observation = instances else { return nil }
        let buffer = observation.instanceMask
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let x = min(max(Int(point.x * CGFloat(width)), 0), width - 1)
        let y = min(max(Int((1 - point.y) * CGFloat(height)), 0), height - 1)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let label = Int(base.load(fromByteOffset: y * rowBytes + x, as: UInt8.self))
        return label == 0 ? nil : label
    }

    /// The people who are not the main subject (the main subject is the biggest person).
    func extraPeopleInstances() -> IndexSet {
        guard people.count > 1 else { return [] }
        let sorted = people.sorted { $0.width * $0.height > $1.width * $1.height }
        let mainLabel = instance(at: CGPoint(x: sorted[0].midX, y: sorted[0].midY))
        var labels = IndexSet()
        for box in sorted.dropFirst() {
            // Check a few points down the middle of the person, in case the centre misses.
            for fraction in [0.5, 0.7, 0.3] {
                let point = CGPoint(x: box.midX, y: box.minY + box.height * fraction)
                if let label = instance(at: point), label != mainLabel {
                    labels.insert(label)
                    break
                }
            }
        }
        return labels
    }

    /// A white-on-black mask covering the given objects, at image size.
    func mask(for labels: IndexSet) -> CIImage? {
        guard let observation = instances, !labels.isEmpty,
              let buffer = try? observation.generateMask(forInstances: labels) else { return nil }
        return CIImage(cvPixelBuffer: buffer).scaled(to: size)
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
