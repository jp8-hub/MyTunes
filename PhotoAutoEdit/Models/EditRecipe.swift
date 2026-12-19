import Foundation

/// The three big areas of a photo the user can switch on or off.
enum EditGroup: String, CaseIterable, Codable, Identifiable {
    case face, body, background

    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: return "Face"
        case .body: return "Body"
        case .background: return "Background"
        }
    }

    var systemImage: String {
        switch self {
        case .face: return "face.smiling"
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
    case smoothSkin, brightenEyes, whitenTeeth, lipColour
    // Face: shape
    case faceSize, faceWidth, faceHeight, jawline, chin, doubleChin, forehead, eyeSize, noseWidth, noseLength, lips, neckWidth
    // Body
    case shoulders, arms, waist, hips, lengthenLegs
    // Background / whole picture
    case exposure, warmth, contrast, saturation, blurBackground, straighten, removePeople

    var id: String { rawValue }

    var group: EditGroup {
        switch self {
        case .smoothSkin, .brightenEyes, .whitenTeeth, .lipColour, .faceSize, .faceWidth, .faceHeight, .jawline, .chin,
             .doubleChin, .forehead, .eyeSize, .noseWidth, .noseLength, .lips, .neckWidth: return .face
        case .shoulders, .arms, .waist, .hips, .lengthenLegs: return .body
        default: return .background
        }
    }

    var title: String {
        switch self {
        case .smoothSkin: return "Smooth skin"
        case .brightenEyes: return "Brighten eyes"
        case .whitenTeeth: return "Whiten teeth"
        case .lipColour: return "Lip colour"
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
        case .waist: return "Waist"
        case .hips: return "Hips & butt"
        case .lengthenLegs: return "Longer legs"
        case .exposure: return "Brightness"
        case .warmth: return "Warmth"
        case .contrast: return "Contrast"
        case .saturation: return "Colour"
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
        case .jawline: return ("softer", "sharper")
        case .chin, .forehead, .noseLength, .faceHeight: return ("shorter", "longer")
        case .eyeSize: return ("smaller", "bigger")
        case .lips: return ("thinner", "fuller")
        case .arms, .doubleChin: return ("slimmer", "fuller")
        case .hips: return ("smaller", "bigger")
        case .exposure: return ("darker", "brighter")
        case .warmth: return ("cooler", "warmer")
        case .contrast: return ("softer", "punchier")
        case .saturation: return ("muted", "vivid")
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
             .neckWidth, .shoulders, .arms, .waist, .hips, .lengthenLegs: return true
        default: return false
        }
    }

    var defaultSetting: FeatureSetting {
        switch self {
        case .smoothSkin: return .init(enabled: true, amount: 0.4)
        case .brightenEyes: return .init(enabled: true, amount: 0.3)
        case .whitenTeeth: return .init(enabled: true, amount: 0.3)
        case .lipColour: return .init(enabled: true, amount: 0, option: LipShade.rose.rawValue)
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

/// Lip colours to pick from.
enum LipShade: Int, CaseIterable, Identifiable {
    case nude, rose, pink, coral, red, berry

    var id: Int { rawValue }

    var name: String {
        switch self {
        case .nude: return "Nude"
        case .rose: return "Rose"
        case .pink: return "Pink"
        case .coral: return "Coral"
        case .red: return "Red"
        case .berry: return "Berry"
        }
    }

    /// Red, green, blue from 0 to 1.
    var rgb: (red: Double, green: Double, blue: Double) {
        switch self {
        case .nude: return (0.80, 0.55, 0.48)
        case .rose: return (0.82, 0.45, 0.50)
        case .pink: return (0.93, 0.42, 0.62)
        case .coral: return (0.95, 0.45, 0.38)
        case .red: return (0.78, 0.10, 0.16)
        case .berry: return (0.55, 0.12, 0.30)
        }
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

    subscript(feature: EditFeature) -> FeatureSetting {
        get { features[feature.rawValue] ?? feature.defaultSetting }
        set { features[feature.rawValue] = newValue }
    }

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
