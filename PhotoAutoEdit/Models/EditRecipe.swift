import Foundation

/// The three big areas of a photo the user can switch on or off.
enum EditGroup: String, CaseIterable, Codable, Identifiable {
    case face, makeup, body, background

    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: return "Face"
        case .makeup: return "Make-up"
        case .body: return "Body"
        case .background: return "Background"
        }
    }

    var systemImage: String {
        switch self {
        case .face: return "face.smiling"
        case .makeup: return "paintbrush.pointed"
        case .body: return "figure.stand"
        case .background: return "photo"
        }
    }

    var features: [EditFeature] { EditFeature.allCases.filter { $0.group == self } }
}

/// Every single edit the app knows. Each one can be picked or skipped.
/// Amounts are stored the way they are shown, divided by 100: +0.2 is shown as "+20".
/// For shape edits, plus means bigger, wider or longer and minus means smaller,
/// thinner or shorter.
enum EditFeature: String, CaseIterable, Codable, Identifiable {
    // Face: retouch
    case smoothSkin, brightenEyes, whitenTeeth, eyeColour, darkCircles, blemishes
    // Make-up ("lipColour" keeps its old name so saved tunes still find it; it is shown as Lipstick)
    case blush, mascara, lipColour, brows
    // Face: shape
    case faceSize, faceWidth, faceHeight, jawline, chin, doubleChin, forehead, eyeSize, noseWidth, noseLength, lips, neckWidth
    // Body
    case shoulders, arms, upperArms, waist, hips, legWidth, lengthenLegs, evenArmpits
    // Background / whole picture
    case exposure, warmth, contrast, saturation, highlights, shadows, sharpness, vignette, blurBackground, straighten, removePeople

    var id: String { rawValue }

    var group: EditGroup {
        switch self {
        case .blush, .mascara, .lipColour, .brows: return .makeup
        case .smoothSkin, .brightenEyes, .whitenTeeth, .eyeColour, .darkCircles, .blemishes, .faceSize, .faceWidth, .faceHeight, .jawline, .chin,
             .doubleChin, .forehead, .eyeSize, .noseWidth, .noseLength, .lips, .neckWidth: return .face
        case .shoulders, .arms, .upperArms, .waist, .hips, .legWidth, .lengthenLegs, .evenArmpits: return .body
        default: return .background
        }
    }

    /// A symbol that says what the tool does, so it is easy to find again.
    var symbol: String {
        switch self {
        case .smoothSkin: return "sparkles"
        case .brightenEyes: return "light.max"
        case .whitenTeeth: return "sparkle"
        case .eyeColour: return "eye"
        case .darkCircles: return "moon"
        case .blemishes: return "bandage"
        case .blush: return "face.smiling.inverse"
        case .mascara: return "wand.and.stars"
        case .lipColour: return "mouth.fill"
        case .brows: return "eyebrow"
        case .faceSize: return "arrow.up.left.and.arrow.down.right"
        case .faceWidth: return "arrow.left.and.right"
        case .faceHeight: return "arrow.up.and.down"
        case .jawline: return "triangle"
        case .chin: return "chevron.down"
        case .doubleChin: return "person.crop.circle.badge.minus"
        case .forehead: return "rectangle.topthird.inset.filled"
        case .eyeSize: return "eye.circle"
        case .noseWidth: return "nose"
        case .noseLength: return "nose.fill"
        case .lips: return "mouth"
        case .neckWidth: return "person.bust"
        case .shoulders: return "arrow.left.and.right.square"
        case .arms: return "figure.strengthtraining.traditional"
        case .upperArms: return "dumbbell"
        case .waist: return "hourglass"
        case .hips: return "figure.dress.line.vertical.figure"
        case .legWidth: return "figure.walk"
        case .lengthenLegs: return "ruler"
        case .evenArmpits: return "hand.raised"
        case .exposure: return "sun.max"
        case .warmth: return "thermometer.sun"
        case .contrast: return "circle.lefthalf.filled"
        case .saturation: return "drop"
        case .highlights: return "sun.max.trianglebadge.exclamationmark"
        case .shadows: return "moon.haze"
        case .sharpness: return "triangle.lefthalf.filled"
        case .vignette: return "circle.dashed.inset.filled"
        case .blurBackground: return "camera.aperture"
        case .straighten: return "level"
        case .removePeople: return "person.crop.circle.badge.xmark"
        }
    }

    var title: String {
        switch self {
        case .smoothSkin: return "Smooth skin"
        case .brightenEyes: return "Brighten eyes"
        case .whitenTeeth: return "Whiten teeth"
        case .eyeColour: return "Eye colour"
        case .darkCircles: return "Dark circles"
        case .blemishes: return "Blemishes"
        case .blush: return "Blush"
        case .mascara: return "Mascara"
        case .lipColour: return "Lipstick"
        case .brows: return "Brows"
        case .faceSize: return "Face size"
        case .faceWidth: return "Face width"
        case .faceHeight: return "Face height"
        case .jawline: return "Jawline"
        case .chin: return "Chin"
        case .doubleChin: return "Double chin"
        case .forehead: return "Forehead"
        case .eyeSize: return "Eye size"
        case .noseWidth: return "Nose width"
        case .noseLength: return "Nose length"
        case .lips: return "Lips"
        case .neckWidth: return "Neck"
        case .shoulders: return "Shoulders"
        case .arms: return "Arms"
        case .upperArms: return "Upper arms"
        case .waist: return "Waist"
        case .hips: return "Hips & butt"
        case .legWidth: return "Slim legs"
        case .lengthenLegs: return "Longer legs"
        case .evenArmpits: return "Even armpits"
        case .exposure: return "Brightness"
        case .warmth: return "Warmth"
        case .contrast: return "Contrast"
        case .saturation: return "Colour"
        case .highlights: return "Highlights"
        case .shadows: return "Shadows"
        case .sharpness: return "Sharpness"
        case .vignette: return "Vignette"
        case .blurBackground: return "Blur background"
        case .straighten: return "Straighten horizon"
        case .removePeople: return "Erase other people"
        }
    }

    /// What the two ends of a two-way slider do, shown under it.
    var endLabels: (minus: String, plus: String)? {
        switch self {
        case .faceSize: return ("smaller", "bigger")
        case .faceWidth, .noseWidth, .neckWidth, .shoulders, .waist: return ("thinner", "wider")
        case .jawline: return ("slimmer", "softer")
        case .chin, .forehead, .noseLength, .faceHeight: return ("shorter", "longer")
        case .eyeSize: return ("smaller", "bigger")
        case .lips: return ("thinner", "fuller")
        case .arms, .upperArms, .legWidth, .doubleChin: return ("slimmer", "fuller")
        case .hips: return ("smaller", "bigger")
        case .exposure: return ("darker", "brighter")
        case .warmth: return ("cooler", "warmer")
        case .contrast: return ("softer", "punchier")
        case .saturation: return ("muted", "vivid")
        case .highlights: return ("calmer", "brighter")
        case .shadows: return ("deeper", "lifted")
        case .vignette: return ("lighter edges", "darker edges")
        default: return nil
        }
    }

    /// Slider range: two-way edits go from -100 to +100, the rest from 0 to 100.
    var range: ClosedRange<Double> { endLabels == nil ? 0...1 : -1...1 }

    /// The strength as a whole number from -100 to 100, the way it is shown to the user.
    func displayValue(_ amount: Double) -> Int { Int((amount * 100).rounded()) }

    /// Features that are just on/off, with no strength slider.
    var isSwitchOnly: Bool { self == .straighten || self == .removePeople }

    /// Everything else is just a slider: 0 means unchanged.
    var isSliderOnly: Bool { !isSwitchOnly }

    /// Edits that move pixels (liquify) rather than change colours.
    var isShape: Bool {
        switch self {
        case .faceSize, .faceWidth, .faceHeight, .jawline, .chin, .doubleChin, .forehead, .eyeSize, .noseWidth, .noseLength, .lips,
             .neckWidth, .shoulders, .arms, .upperArms, .waist, .hips, .legWidth, .lengthenLegs: return true
        default: return false
        }
    }

    var defaultSetting: FeatureSetting {
        switch self {
        case .smoothSkin: return .init(enabled: true, amount: 0.4)
        case .brightenEyes: return .init(enabled: true, amount: 0.3)
        case .whitenTeeth: return .init(enabled: true, amount: 0.3)
        case .lipColour, .blush, .mascara, .brows, .eyeColour:
            return .init(enabled: true, amount: 0, option: shades.isEmpty ? nil : defaultShade)
        case .straighten, .removePeople: return .init(enabled: false, amount: 1)
        default: return .init(enabled: true, amount: 0)
        }
    }
}

struct FeatureSetting: Codable, Equatable {
    var enabled: Bool
    var amount: Double
    /// Extra choice for some edits, such as which lip colour.
    var option: Int? = nil
}

/// A colour to pick for make-up and eye colour.
struct Shade: Identifiable {
    let id: Int
    let name: String
    /// Red, green, blue from 0 to 1.
    let rgb: (red: Double, green: Double, blue: Double)
}

extension EditFeature {
    /// The colours this edit offers (empty for edits without a colour).
    var shades: [Shade] {
        func list(_ items: [(String, Double, Double, Double)]) -> [Shade] {
            items.enumerated().map { Shade(id: $0.offset, name: $0.element.0, rgb: ($0.element.1, $0.element.2, $0.element.3)) }
        }
        switch self {
        case .lipColour:
            // Same order as before, so saved choices keep their colour.
            return list([("Nude", 0.80, 0.55, 0.48), ("Rose", 0.82, 0.45, 0.50), ("Pink", 0.93, 0.42, 0.62),
                         ("Coral", 0.95, 0.45, 0.38), ("Red", 0.78, 0.10, 0.16), ("Berry", 0.55, 0.12, 0.30)])
        case .blush:
            return list([("Peach", 0.98, 0.62, 0.50), ("Pink", 0.96, 0.52, 0.62), ("Rose", 0.86, 0.46, 0.50),
                         ("Coral", 0.98, 0.50, 0.40), ("Berry", 0.72, 0.30, 0.40)])
        case .mascara:
            return list([("Black", 0.04, 0.035, 0.035), ("Brown", 0.22, 0.13, 0.08)])
        case .brows:
            return list([("Blonde", 0.62, 0.48, 0.32), ("Light brown", 0.45, 0.31, 0.21), ("Brown", 0.30, 0.20, 0.14),
                         ("Dark brown", 0.19, 0.13, 0.10), ("Black", 0.08, 0.075, 0.075)])
        case .eyeColour:
            // Natural iris tones (not neon): the photo's own light and texture stay, only the tint changes.
            return list([("Blue", 0.36, 0.53, 0.70), ("Green", 0.42, 0.56, 0.40), ("Hazel", 0.56, 0.46, 0.28),
                         ("Brown", 0.42, 0.28, 0.17), ("Grey", 0.53, 0.57, 0.61)])
        default: return []
        }
    }

    var defaultShade: Int {
        switch self {
        case .lipColour: return 1
        case .brows: return 2
        default: return 0
        }
    }

    /// The picked colour, or the default one.
    func shade(_ option: Int?) -> Shade {
        let all = shades
        return all.first { $0.id == option } ?? all[defaultShade]
    }
}

/// A full set of edit choices. Used both as the learned preference profile
/// and as the edits for one photo.
struct EditRecipe: Codable, Equatable {
    var features: [String: FeatureSetting] = [:]
    var groupEnabled: [String: Bool] = [:]
    /// The light-and-colour look learned from the test photos. New photos get the
    /// slider values that reach this look, instead of the same numbers every time.
    var lookTarget: LookTarget?

    static var starter: EditRecipe {
        var recipe = EditRecipe()
        for feature in EditFeature.allCases { recipe[feature] = feature.defaultSetting }
        for group in EditGroup.allCases { recipe.setGroup(group, enabled: true) }
        return recipe
    }

    /// Everything at 0 (switches off): the clean start for redoing the 3-photo setup.
    static var neutral: EditRecipe {
        var recipe = starter
        for feature in EditFeature.allCases {
            var setting = feature.defaultSetting
            if feature.isSwitchOnly { setting.enabled = false } else { setting.amount = 0 }
            recipe[feature] = setting
        }
        return recipe
    }

    subscript(feature: EditFeature) -> FeatureSetting {
        get {
            if feature == .jawline, features[Self.jawKey] == nil, var old = features[feature.rawValue] {
                // Saved before the jawline slider was turned round (minus is slimmer now): the same look.
                old.amount = -old.amount
                return old
            }
            return features[feature == .jawline ? Self.jawKey : feature.rawValue] ?? feature.defaultSetting
        }
        set {
            if feature == .jawline { features[feature.rawValue] = nil }
            features[feature == .jawline ? Self.jawKey : feature.rawValue] = newValue
        }
    }
    /// The jawline is stored under its own key since minus became "slimmer" (old values are turned round).
    private static let jawKey = "jawline.v2"

    func isGroupEnabled(_ group: EditGroup) -> Bool { groupEnabled[group.rawValue] ?? true }

    /// MyTune values of a group the user switched off for this photo, kept so switching it back on
    /// restores them. While a group's tune is off its sliders start at 0 and still work on their own.
    var heldTune: [String: [String: FeatureSetting]]?

    func isTuneOn(_ group: EditGroup) -> Bool { isGroupEnabled(group) && heldTune?[group.rawValue] == nil }

    /// Takes the tune out of a group (all its edits back to "none") or puts it back. Sliders the
    /// user moved by hand in the meantime keep their hand-made value.
    mutating func setTune(_ group: EditGroup, on: Bool) {
        if !isGroupEnabled(group) {
            // Old style "group off": its stored values are the tune.
            setGroup(group, enabled: true)
            if on { return }
        }
        if on {
            guard let held = heldTune?[group.rawValue] else { return }
            for feature in group.features {
                let current = self[feature]
                let untouched = feature.isSliderOnly ? abs(current.amount) < 0.005 : !current.enabled
                if untouched, let value = held[feature.rawValue] { self[feature] = value }
            }
            heldTune?[group.rawValue] = nil
            if heldTune?.isEmpty == true { heldTune = nil }
        } else {
            guard heldTune?[group.rawValue] == nil else { return }
            var held: [String: FeatureSetting] = [:]
            for feature in group.features {
                held[feature.rawValue] = self[feature]
                var cleared = self[feature]
                if feature.isSliderOnly { cleared.amount = 0 } else { cleared.enabled = false }
                self[feature] = cleared
            }
            if heldTune == nil { heldTune = [:] }
            heldTune?[group.rawValue] = held
        }
    }

    mutating func setGroup(_ group: EditGroup, enabled: Bool) { groupEnabled[group.rawValue] = enabled }

    /// True when this edit should actually be applied to the photo.
    func isActive(_ feature: EditFeature) -> Bool {
        guard isGroupEnabled(feature.group) else { return false }
        let setting = self[feature]
        if feature.isSliderOnly { return abs(setting.amount) >= 0.005 }
        return setting.enabled && (feature.isSwitchOnly || setting.amount != 0)
    }

    /// Strength of an edit, or 0 when it is switched off.
    func amount(_ feature: EditFeature) -> Double { isActive(feature) ? self[feature].amount : 0 }

    /// How many photos each learned value comes from (0 = set by hand on the MyTune screen).
    var learnedFrom: [String: Int]?

    func learnedCount(_ feature: EditFeature) -> Int? { learnedFrom?[feature.rawValue] }

    mutating func setLearnedCount(_ feature: EditFeature, _ count: Int) {
        if learnedFrom == nil { learnedFrom = [:] }
        learnedFrom?[feature.rawValue] = count
    }

    /// The value to learn from what the user did on several photos. When the photos agree, their
    /// average. When they disagree a lot (or go both ways), the smaller one: the median, clipped
    /// toward 0, so a single strong edit never becomes the rule.
    static func agreedValue(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        let spread = (values.max() ?? 0) - (values.min() ?? 0)
        let sameWay = values.allSatisfy { $0 > 0 } || values.allSatisfy { $0 < 0 }
        if sameWay && spread <= 0.4 { return mean }
        let sorted = values.sorted()
        let n = sorted.count
        let median = n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
        guard sameWay else { return abs(median) < 0.05 ? 0 : median }
        // Same direction but far apart: the smaller of the middle values.
        let magnitudes = values.map(abs).sorted()
        let lowerMiddle = magnitudes[(n - 1) / 2]
        return (median < 0 ? -1 : 1) * min(abs(median), lowerMiddle)
    }

    /// Learns a profile from the edits the user made on their test photos.
    /// A slider becomes part of the tune only when it was changed on at least 2 photos (and on most of them).
    static func learned(from examples: [EditRecipe]) -> EditRecipe {
        guard !examples.isEmpty else { return .starter }
        var result = EditRecipe.starter
        for feature in EditFeature.allCases {
            if feature.isSliderOnly {
                // Sliders: 0 means "not used".
                let used = examples.filter { abs($0[feature].amount) >= 0.005 }
                let values = used.map { $0[feature].amount }
                let counts = values.count >= min(2, examples.count) && values.count * 2 > examples.count
                let amount = counts ? agreedValue(values) : 0
                if counts { result.setLearnedCount(feature, values.count) }
                // For choices like lip colour, keep the one picked most often.
                let options = used.compactMap { $0[feature].option }
                let option = options.isEmpty
                    ? feature.defaultSetting.option
                    : Dictionary(grouping: options, by: { $0 }).max { $0.value.count < $1.value.count }?.key
                result[feature] = FeatureSetting(enabled: true, amount: amount, option: option)
                continue
            }
            let used = examples.filter { $0[feature].enabled }
            let enabled = used.count >= min(2, examples.count) && used.count * 2 > examples.count
            if enabled { result.setLearnedCount(feature, used.count) }
            let amount = used.isEmpty
                ? feature.defaultSetting.amount
                : used.map { $0[feature].amount }.reduce(0, +) / Double(used.count)
            // For choices like lip colour, keep the one picked most often.
            let options = used.compactMap { $0[feature].option }
            let option = options.isEmpty
                ? feature.defaultSetting.option
                : Dictionary(grouping: options, by: { $0 }).max { $0.value.count < $1.value.count }?.key
            result[feature] = FeatureSetting(enabled: enabled, amount: amount, option: option)
        }
        return result
    }
}
