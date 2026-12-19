import CoreImage
import Foundation
import Vision

/// Tells faces apart on the phone: each face gets a "print" (Vision's image feature print of
/// the face, cut out the same way every time), and faces whose prints are close are taken to be
/// the same person. Nothing leaves the device and no names are stored.
enum FacePrints {
    /// Prints closer than this are the same person. Tuned on the self-test photos.
    nonisolated(unsafe) static var sameThreshold: Float = 0.42

    /// The print of one face in a photo (bottom-left pixels), or nil when Vision can't make one.
    static func print(of face: FaceInfo, in image: CGImage) -> VNFeaturePrintObservation? {
        let side = max(face.bounds.width, face.bounds.height) * 1.15
        let box = CGRect(x: face.bounds.midX - side / 2, y: face.bounds.midY - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
        guard box.width > 8, box.height > 8 else { return nil }
        let scale = 224 / box.width
        let crop = CIImage(cgImage: image).cropped(to: box)
            .transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
            // Light and colour should not decide who someone is.
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        let rect = CGRect(x: 0, y: 0, width: 224, height: (box.height * scale).rounded())
        guard let cg = PhotoEditor.context.createCGImage(crop, from: rect) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        do {
            try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        } catch {
            Diag.error("face print", error)
            return nil
        }
        return request.results?.first
    }

    static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float {
        var d: Float = .greatestFiniteMagnitude
        do { try a.computeDistance(&d, to: b) } catch { Diag.error("face print distance", error) }
        return d
    }

    static func archive(_ print: VNFeaturePrintObservation) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: print, requiringSecureCoding: true)
    }

    static func unarchive(_ data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }
}

extension PhotoAnalysis {
    /// Face and body edits only for the people at `centres` (0...1, bottom-left); for the main
    /// person when nil; for nobody when empty.
    func focused(onCentres centres: [CGPoint]?) -> PhotoAnalysis {
        guard let centres else {
            if people.count > 1, let main = mainIndex { return focused(on: main) }
            return self
        }
        if centres.isEmpty { return focused(onPeople: []) }
        if people.count > 1 {
            return focused(onPeople: Array(Set(centres.compactMap { personIndex(nearest: $0) })).sorted())
        }
        return self
    }

    /// Which person (index into `people`) a face belongs to, when there are several people.
    func personIndex(of face: FaceInfo) -> Int? {
        people.firstIndex { $0.mask.contains(face.bounds.center) } ?? personIndex(nearest: CGPoint(
            x: face.bounds.midX / size.width, y: face.bounds.midY / size.height))
    }

    /// The same analysis with face and body edits for several chosen people at once
    /// (and for nobody when `indices` is empty).
    func focused(onPeople indices: [Int]) -> PhotoAnalysis {
        let chosen = indices.filter { people.indices.contains($0) }
        if chosen.count == 1 { return focused(on: chosen[0]) }
        var result = self
        guard !chosen.isEmpty else {
            result.faces = []
            result.bodies = []
            return result
        }
        if chosen.count == people.count { result.editsAllBodies = true; return result }
        let masks = chosen.map { people[$0].mask }
        func inside(_ p: CGPoint) -> Bool { masks.contains { $0.contains(p) } }
        result.faces = faces.filter { inside($0.bounds.center) }
        result.bodies = bodies.filter { body in
            let points = Array(body.joints.values)
            return !points.isEmpty && points.filter(inside).count * 2 >= points.count
        }
        result.editsAllBodies = true
        var merged = masks[0]
        for other in masks.dropFirst() where other.pixels.count == merged.pixels.count {
            for i in merged.pixels.indices { merged.pixels[i] = max(merged.pixels[i], other.pixels[i]) }
        }
        result.personBitmap = merged
        result.mainPersonMask = merged.ciImage
        let others = people.indices.filter { !chosen.contains($0) }.map { people[$0].mask }
        if var rest = others.first {
            for other in others.dropFirst() where other.pixels.count == rest.pixels.count {
                for i in rest.pixels.indices { rest.pixels[i] = max(rest.pixels[i], other.pixels[i]) }
            }
            result.otherPeopleMask = rest.ciImage
        } else {
            result.otherPeopleMask = nil
        }
        return result
    }
}
