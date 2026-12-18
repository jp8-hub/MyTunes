import CoreImage
import Foundation

/// The look the user aimed for on their test photos: how bright, contrasty, warm and
/// colourful the finished photo was. Only the parts the user really adjusted are set.
struct LookTarget: Codable, Equatable {
    var brightness: Double?
    var contrast: Double?
    var warmth: Double?
    var colourfulness: Double?

    /// The light-and-colour slider that controls each part of the look.
    static let features: [EditFeature] = [.exposure, .contrast, .warmth, .saturation]

    func value(for feature: EditFeature) -> Double? {
        switch feature {
        case .exposure: return brightness
        case .contrast: return contrast
        case .warmth: return warmth
        case .saturation: return colourfulness
        default: return nil
        }
    }

    static func measured(_ stats: BackgroundAdvisor.Stats, for feature: EditFeature) -> Double {
        switch feature {
        case .exposure: return stats.brightness
        case .contrast: return stats.contrast
        case .warmth: return stats.warmth
        default: return stats.colourfulness
        }
    }

    var isEmpty: Bool { brightness == nil && contrast == nil && warmth == nil && colourfulness == nil }
}

/// Finds the light-and-colour slider values that bring a new photo to the learned look.
/// A dark photo gets more brightness than a bright one, instead of the same fixed number.
enum LookMatcher {
    /// How the user's lighting edits made a photo look: measures the photo with only
    /// the light-and-colour edits applied.
    static func look(of image: CIImage, recipe: EditRecipe) -> BackgroundAdvisor.Stats {
        BackgroundAdvisor.measure(PhotoEditor.applyLighting(to: small(image), recipe: recipe))
    }

    /// Learns the target look from the test photos. A part of the look is learned only
    /// when its slider was used on most of the photos, like every other learned edit.
    static func target(from examples: [(recipe: EditRecipe, look: BackgroundAdvisor.Stats)]) -> LookTarget? {
        guard !examples.isEmpty else { return nil }
        var target = LookTarget()
        for feature in LookTarget.features {
            let used = examples.filter { abs($0.recipe[feature].amount) >= 0.005 }
            guard used.count * 2 > examples.count else { continue }
            let mean = used.map { LookTarget.measured($0.look, for: feature) }.reduce(0, +) / Double(used.count)
            switch feature {
            case .exposure: target.brightness = mean
            case .contrast: target.contrast = mean
            case .warmth: target.warmth = mean
            default: target.colourfulness = mean
            }
        }
        return target.isEmpty ? nil : target
    }

    /// Sets the light-and-colour sliders (each -1...1) for this photo: a dark photo gets more
    /// brightness than the user's usual value, a bright one less. Sliders without a learned
    /// target are left as they are.
    ///
    /// Matching the target exactly would fight the scene: a beach is meant to be bright and
    /// a sunset warm, and the user may have brightened exactly such a photo. So each slider
    /// goes halfway from the user's usual value toward the exact match, and never more
    /// than 60 away from the usual value.
    static func match(_ image: CIImage, recipe: EditRecipe, target: LookTarget) -> EditRecipe {
        let base = small(image)
        var result = recipe
        // A slider the user set back to 0 stays off.
        let features = LookTarget.features.filter { target.value(for: $0) != nil && abs(recipe[$0].amount) >= 0.005 }
        guard !features.isEmpty else { return result }
        let usual = Dictionary(uniqueKeysWithValues: features.map { ($0, recipe[$0].amount) })
        for feature in features { result[feature] = FeatureSetting(enabled: true, amount: usual[feature] ?? 0, option: result[feature].option) }
        // The sliders affect each other a little (more contrast also changes brightness),
        // so go round a few times.
        for _ in 0..<3 {
            for feature in features {
                guard let goal = target.value(for: feature), let centre = usual[feature] else { continue }
                func measure(_ amount: Double) -> Double {
                    var trial = result
                    trial[feature] = FeatureSetting(enabled: true, amount: amount, option: result[feature].option)
                    return LookTarget.measured(BackgroundAdvisor.measure(PhotoEditor.applyLighting(to: base, recipe: trial)), for: feature)
                }
                // Each slider moves its measurement in one direction: search by halving.
                var low = max(-1, centre - 0.6), high = min(1, centre + 0.6)
                if measure(high) <= goal { low = high } else if measure(low) >= goal { high = low } else {
                    for _ in 0..<14 {
                        let mid = (low + high) / 2
                        if measure(mid) < goal { low = mid } else { high = mid }
                    }
                }
                result[feature] = FeatureSetting(enabled: true, amount: (low + high) / 2, option: result[feature].option)
            }
        }
        for feature in features {
            let centre = usual[feature] ?? 0
            let amount = centre + 0.5 * (result[feature].amount - centre)
            // Whole slider steps, as shown on screen.
            result[feature] = FeatureSetting(enabled: true, amount: (amount * 100).rounded() / 100, option: result[feature].option)
        }
        return result
    }

    /// A small copy, so measuring takes a fraction of a millisecond.
    private static func small(_ image: CIImage) -> CIImage {
        let scale = min(1, 160 / max(image.extent.width, image.extent.height))
        var shrunk = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        shrunk = shrunk.transformed(by: CGAffineTransform(translationX: -shrunk.extent.minX, y: -shrunk.extent.minY))
        guard let cg = PhotoEditor.context.createCGImage(shrunk, from: shrunk.extent.integral, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return shrunk }
        return CIImage(cgImage: cg)
    }
}
