import CoreImage

/// Shared by the on-device self-test and the Mac gate: does a face colour tool visibly change the
/// face, and nothing outside it?
enum ToolCheck {
    /// The colour and make-up tools that must visibly change the face.
    static let faceColourTools: [EditFeature] = [.blush, .mascara, .lipColour, .brows, .eyeColour, .darkCircles, .blemishes, .smoothSkin]

    /// The photo with a few small reddish-dark spots on the cheeks and forehead, so "Blemishes" has
    /// something to remove even on flawless skin.
    static func withSpots(_ source: CIImage, analysis: PhotoAnalysis) -> CIImage {
        guard let face = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }) else { return source }
        let b = face.bounds
        let r = max(2.5, b.width * 0.012)
        let spots = [(0.25, 0.38), (0.3, 0.3), (0.72, 0.36), (0.7, 0.28), (0.45, 0.82), (0.58, 0.85)].map { x, y in
            CGRect(x: b.minX + b.width * x - r, y: b.minY + b.height * y - r, width: r * 2, height: r * 2)
        }
        let mask = MaskPainter(size: analysis.size).mask(spots.map { .ellipse($0) }, feather: r * 0.4)
        let darker = source.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.85, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.62, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0.62, w: 0)])
        return darker.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: source, kCIInputMaskImageKey: mask])
            .cropped(to: source.extent)
    }

    struct Result { var visible: Int; var outside: Int; var needed: Int; var passed: Bool { visible >= needed && outside == 0 } }

    /// Pixels visibly changed (more than 8 of 255) around the faces, and pixels changed at all (more than 3) elsewhere.
    static func measure(_ feature: EditFeature, base: CIImage, edited: CIImage, analysis: PhotoAnalysis) -> Result? {
        guard let face = analysis.faces.max(by: { $0.bounds.width < $1.bounds.width }),
              let a = RGBABitmap(image: base, extent: base.extent), let b = RGBABitmap(image: edited, extent: base.extent) else { return nil }
        let box = analysis.faces.reduce(CGRect.null) { $0.union($1.bounds.insetBy(dx: -$1.bounds.width * 0.15, dy: -$1.bounds.height * 0.15)) }
        var visible = 0, outside = 0
        let w = a.width
        for i in stride(from: 0, to: min(a.pixels.count, b.pixels.count), by: 4) {
            let d = max(abs(Int(a.pixels[i]) - Int(b.pixels[i])), abs(Int(a.pixels[i + 1]) - Int(b.pixels[i + 1])),
                        abs(Int(a.pixels[i + 2]) - Int(b.pixels[i + 2])))
            guard d > 3 else { continue }
            let p = CGPoint(x: (i / 4) % w, y: a.height - 1 - (i / 4) / w)
            if box.contains(p) { if d > 8 { visible += 1 } } else { outside += 1 }
        }
        let area = face.bounds.width * face.bounds.height
        let needed: Int
        switch feature {
        case .eyeColour: needed = max(5, Int(area * 0.0006))
        case .mascara: needed = max(15, Int(area * 0.001))
        // Natural under-eye work is gentle on purpose (a bright patch looks fake): a small visible area counts.
        case .darkCircles: needed = max(6, Int(area * 0.00035))
        default: needed = max(20, Int(area * 0.0015))
        }
        return Result(visible: visible, outside: outside, needed: needed)
    }
}
