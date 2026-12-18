import CoreImage
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// An idea for the background, shown only when the user taps "Suggest".
struct BackgroundSuggestion {
    var text: String
    var changes: [EditFeature: FeatureSetting]
}

/// Looks at the photo's light and colour, proposes background edits, and
/// (on iPhones with Apple Intelligence) uses Apple's on-device AI to phrase the idea.
/// Free to run: nothing is sent to a server.
enum BackgroundAdvisor {
    struct Stats: Codable, Equatable {
        var brightness: Double   // 0 dark ... 1 bright
        var contrast: Double     // spread of brightness
        var warmth: Double       // red minus blue
        var colourfulness: Double
    }

    static func suggest(for image: CIImage, analysis: PhotoAnalysis, current: EditRecipe) async -> BackgroundSuggestion {
        let stats = measure(image)
        var changes: [EditFeature: FeatureSetting] = [:]
        var reasons: [String] = []

        if stats.brightness < 0.38 {
            changes[.exposure] = .init(enabled: true, amount: min(1, (0.48 - stats.brightness) * 3))
            reasons.append("the photo is on the dark side, so lift the overall brightness")
        } else if stats.brightness > 0.72 {
            changes[.exposure] = .init(enabled: true, amount: max(-1, (0.62 - stats.brightness) * 3))
            reasons.append("the highlights are very bright, so bring the brightness down a little")
        }
        if stats.warmth < -0.03 {
            changes[.warmth] = .init(enabled: true, amount: 0.4)
            reasons.append("the light looks cool and blue, so warm it up for a golden-hour feel")
        } else if stats.warmth > 0.14 {
            changes[.warmth] = .init(enabled: true, amount: -0.3)
            reasons.append("there is a strong orange cast, so cool the light slightly")
        }
        if stats.contrast < 0.16 {
            changes[.contrast] = .init(enabled: true, amount: 0.35)
            reasons.append("the light is flat, so add some contrast for depth")
        }
        if stats.colourfulness < 0.12 {
            changes[.saturation] = .init(enabled: true, amount: 0.3)
            reasons.append("colours look washed out, so boost them a bit")
        }
        if let angle = analysis.horizonAngle, abs(angle) > PhotoEditor.minimumTilt, abs(angle) < PhotoEditor.maximumTilt, !current.isActive(.straighten) {
            changes[.straighten] = .init(enabled: true, amount: 1)
            reasons.append(String(format: "the horizon is tilted by about %.0f°, so straighten it", abs(angle) * 180 / .pi))
        }
        if analysis.otherPeopleMask != nil, !current.isActive(.removePeople) {
            changes[.removePeople] = .init(enabled: true, amount: 1)
            reasons.append("there are other people in the shot, so erase them")
        }
        if analysis.personMask != nil, analysis.otherPeopleMask == nil, !current.isActive(.blurBackground) {
            changes[.blurBackground] = .init(enabled: true, amount: 0.4)
            reasons.append("a soft background blur would make you stand out more")
        }

        let plain = reasons.isEmpty
            ? "The background already looks well balanced. I'd leave the lighting as it is."
            : "I'd " + reasons.joined(separator: "; ") + "."
        let text = await phraseWithOnDeviceAI(reasons: reasons, stats: stats) ?? plain
        return BackgroundSuggestion(text: text, changes: changes)
    }

    private static func phraseWithOnDeviceAI(reasons: [String], stats: Stats) async -> String? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability, !reasons.isEmpty else { return nil }
            let session = LanguageModelSession(instructions: """
                You are a friendly photo editing coach inside an iPhone app. \
                Give one short suggestion (at most 3 sentences) for how to change the background \
                and lighting of the user's photo. Start with "I'd". Do not mention numbers.
                """)
            let prompt = """
                Photo measurements: brightness \(String(format: "%.2f", stats.brightness)) (0 dark, 1 bright), \
                contrast \(String(format: "%.2f", stats.contrast)), warmth \(String(format: "%.2f", stats.warmth)) \
                (negative is blue, positive is orange), colourfulness \(String(format: "%.2f", stats.colourfulness)).
                Planned changes: \(reasons.joined(separator: "; ")).
                Describe these changes to the user in a natural, encouraging way.
                """
            return try? await session.respond(to: prompt).content
        }
        #endif
        return nil
    }

    /// Shrinks the photo to 32x32 and measures its light and colour.
    static func measure(_ image: CIImage) -> Stats {
        let side = 32
        let small = image.transformed(by: CGAffineTransform(scaleX: CGFloat(side) / image.extent.width,
                                                            y: CGFloat(side) / image.extent.height))
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        PhotoEditor.context.render(small, toBitmap: &pixels, rowBytes: side * 4,
                                   bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(side), height: CGFloat(side)),
                                   format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        var lums: [Double] = []
        var warmth = 0.0, colour = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
            lums.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
            warmth += r - b
            colour += max(r, g, b) - min(r, g, b)
        }
        let n = Double(lums.count)
        let mean = lums.reduce(0, +) / n
        let spread = sqrt(lums.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / n)
        return Stats(brightness: mean, contrast: spread, warmth: warmth / n, colourfulness: colour / n)
    }
}
