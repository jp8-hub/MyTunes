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
enum EditFeature: String, CaseIterable, Codable, Identifiable {
    // Face
    case smoothSkin, brightenEyes, enlargeEyes, whitenTeeth, slimFace, slimNose, slimNeck, fullerLips, lipColour
    // Body
    case slimShoulders, slimArms, slimWaist, biggerButt, lengthenLegs
    // Background / whole picture
    case exposure, warmth, contrast, saturation, straighten, removePeople, blurBackground

    var id: String { rawValue }

    var group: EditGroup {
        switch self {
        case .smoothSkin, .brightenEyes, .enlargeEyes, .whitenTeeth, .slimFace, .slimNose,
             .slimNeck, .fullerLips, .lipColour: return .face
        case .slimShoulders, .slimArms, .slimWaist, .biggerButt, .lengthenLegs: return .body
        default: return .background
        }
    }

    var title: String {
        switch self {
        case .smoothSkin: return "Smooth skin"
        case .brightenEyes: return "Brighten eyes"
        case .enlargeEyes: return "Bigger eyes"
        case .whitenTeeth: return "Whiten teeth"
        case .slimFace: return "Slim face"
        case .slimNose: return "Slim nose"
        case .slimNeck: return "Slim neck"
        case .fullerLips: return "Fuller lips"
        case .lipColour: return "Lip colour"
        case .slimShoulders: return "Slim shoulders"
        case .slimArms: return "Slim arms"
        case .biggerButt: return "Bigger butt"
        case .slimWaist: return "Slim waist"
        case .lengthenLegs: return "Longer legs"
        case .exposure: return "Brightness"
        case .warmth: return "Warmth"
        case .contrast: return "Contrast"
        case .saturation: return "Colour"
        case .straighten: return "Straighten angle"
        case .removePeople: return "Erase other people"
        case .blurBackground: return "Blur background"
        }
    }

    /// Slider range. Lighting values can go both ways, shape edits only go up.
    var range: ClosedRange<Double> {
        switch self {
        case .exposure, .warmth, .contrast, .saturation: return -1...1
        default: return 0...1
        }
    }

    /// Edits that make something smaller are shown as negative numbers (for example "Slim nose -20").
    var displaySign: Double {
        switch self {
        case .slimFace, .slimNose, .slimNeck, .slimShoulders, .slimArms, .slimWaist: return -1
        default: return 1
        }
    }

    /// The strength as a whole number from -100 to 100, the way it is shown to the user.
    func displayValue(_ amount: Double) -> Int { Int((amount * 100 * displaySign).rounded()) }

    /// Features that are only a slider (no switch): 0 means unchanged.
    var isSliderOnly: Bool {
        switch self {
        case .exposure, .warmth, .contrast, .saturation, .blurBackground: return true
        default: return false
        }
    }

    /// Features that are just on/off, with no strength slider.
    var isSwitchOnly: Bool { self == .straighten || self == .removePeople }

    var defaultSetting: FeatureSetting {
        switch self {
        case .smoothSkin: return .init(enabled: true, amount: 0.4)
        case .brightenEyes: return .init(enabled: true, amount: 0.3)
        case .whitenTeeth: return .init(enabled: true, amount: 0.3)
        case .exposure, .warmth, .contrast, .saturation, .blurBackground: return .init(enabled: true, amount: 0)
        case .straighten: return .init(enabled: false, amount: 1)
        case .removePeople: return .init(enabled: false, amount: 1)
        case .lipColour: return .init(enabled: false, amount: 0.4, option: LipShade.rose.rawValue)
        default: return .init(enabled: false, amount: 0.3)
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

    /// Learns a profile from the edits the user made on their test photos.
    /// An edit is kept when it was used on most of the photos, at the average strength used.
    static func learned(from examples: [EditRecipe]) -> EditRecipe {
        guard !examples.isEmpty else { return .starter }
        var result = EditRecipe.starter
        for feature in EditFeature.allCases {
            if feature.isSliderOnly {
                // Sliders: 0 means "not used". Keep the average of the photos where it was used,
                // when it was used on most of them.
                let values = examples.map { $0[feature].amount }.filter { abs($0) >= 0.005 }
                let amount = values.count * 2 > examples.count ? values.reduce(0, +) / Double(values.count) : 0
                result[feature] = FeatureSetting(enabled: true, amount: amount)
                continue
            }
            let used = examples.filter { $0[feature].enabled }
            let enabled = used.count * 2 > examples.count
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
