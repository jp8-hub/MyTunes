import Foundation

/// Puts what MyTune learned, and what it did to a photo, into plain words.
enum MyTuneSummary {
    /// One line per learned edit, such as "Waist a little thinner", grouped by area.
    static func lines(for profile: EditRecipe) -> [(group: EditGroup, text: String)] {
        var result: [(EditGroup, String)] = []
        for feature in EditFeature.allCases {
            let setting = profile[feature]
            if feature.isSwitchOnly {
                if setting.enabled { result.append((feature.group, "\(feature.title): on")) }
                continue
            }
            let value = setting.amount
            guard abs(value) >= 0.05 else { continue }
            if LookTarget.features.contains(feature), profile.lookTarget?.value(for: feature) != nil {
                // Shown once below, as one adaptive light line.
                continue
            }
            if let ends = feature.endLabels {
                result.append((feature.group, "\(feature.title) \(strength(value)) \(value < 0 ? ends.minus : ends.plus)"))
            } else {
                result.append((feature.group, "\(feature.title): \(Int((value * 100).rounded()))"))
            }
        }
        if let target = profile.lookTarget {
            let parts = LookTarget.features.compactMap { feature -> String? in
                guard target.value(for: feature) != nil, let ends = feature.endLabels else { return nil }
                let value = profile[feature].amount
                guard abs(value) >= 0.05 else { return nil }
                return value < 0 ? ends.minus : ends.plus
            }
            if !parts.isEmpty {
                result.append((.background, "Light " + list(parts) + ", adjusted to each photo"))
            }
        }
        return result
    }

    /// The headline for the learned style, such as "You like a slimmer waist and warm, bright light."
    static func headline(for profile: EditRecipe) -> String {
        let count = lines(for: profile).count
        if count == 0 { return "You like your photos natural, so MyTune changes very little." }
        return "MyTune knows \(count) of your edit\(count == 1 ? "" : "s") and applies them to every new photo."
    }

    /// A short note for a new photo, such as "dark photo, so brightness +65".
    static func appliedNote(learned: EditRecipe, applied: EditRecipe, available: Set<EditFeature>) -> String {
        var reasons: [String] = []
        func shown(_ value: Double) -> String {
            let v = Int((value * 100).rounded())
            return v > 0 ? "+\(v)" : "\(v)"
        }
        let exposure = applied.amount(.exposure) - learned.amount(.exposure)
        if abs(exposure) >= 0.1 {
            reasons.append(exposure > 0 ? "darker photo, so brightness \(shown(applied.amount(.exposure)))"
                                        : "bright photo, so brightness only \(shown(applied.amount(.exposure)))")
        }
        let warmth = applied.amount(.warmth) - learned.amount(.warmth)
        if abs(warmth) >= 0.1 {
            reasons.append(warmth > 0 ? "cool light, so warmth \(shown(applied.amount(.warmth)))"
                                      : "warm light already, so warmth \(shown(applied.amount(.warmth)))")
        }
        if reasons.isEmpty {
            let count = EditFeature.allCases.filter { available.contains($0) && applied.isActive($0) }.count
            return count == 0 ? "MyTune applied: nothing to change here" : "MyTune applied: \(count) of your edits"
        }
        return "MyTune applied: " + reasons.joined(separator: "; ")
    }

    private static func strength(_ value: Double) -> String {
        switch abs(value) {
        case ..<0.25: return "a touch"
        case ..<0.55: return "a little"
        case ..<0.8: return "clearly"
        default: return "much"
        }
    }

    private static func list(_ parts: [String]) -> String {
        guard parts.count > 1 else { return parts.first ?? "" }
        return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
    }
}
