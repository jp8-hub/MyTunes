import Foundation

/// What the user did to the background of one finished photo, compared with what
/// MyTune had set: kept to spot habits like "always erases people" or "always warmer".
struct HabitRecord: Codable, Equatable {
    /// Background slider changes the user made by hand (feature name → change).
    var changes: [String: Double]
    /// Whether people or things were erased.
    var erased: Bool
}

/// A habit seen in at least 3 photos, and in most of them.
struct Habit: Equatable {
    enum Kind: Equatable {
        case erasePeople
        case slider(EditFeature, up: Bool)
    }
    var kind: Kind
    /// For sliders: the usual change.
    var typicalChange: Double
    var photos: Int

    var phrase: String {
        switch kind {
        case .erasePeople: return "erase people in the background"
        case .slider(let feature, let up):
            switch feature {
            case .warmth: return up ? "make photos warmer" : "make photos cooler"
            case .exposure: return up ? "make photos brighter" : "make photos darker"
            case .contrast: return up ? "add contrast" : "soften the contrast"
            case .saturation: return up ? "make colours stronger" : "make colours softer"
            case .blurBackground: return "blur the background"
            default: return (up ? "raise " : "lower ") + feature.title.lowercased()
            }
        }
    }

    static let minimumPhotos = 3

    /// Habits in the recorded photos: done in at least 3 photos and in at least 60% of them.
    static func found(in records: [HabitRecord]) -> [Habit] {
        guard records.count >= minimumPhotos else { return [] }
        func isHabit(_ count: Int) -> Bool {
            count >= minimumPhotos && Double(count) >= 0.6 * Double(records.count)
        }
        var habits: [Habit] = []
        let erased = records.filter(\.erased).count
        if isHabit(erased) { habits.append(Habit(kind: .erasePeople, typicalChange: 0, photos: erased)) }
        for feature in EditGroup.background.features where feature.isSliderOnly {
            for up in [true, false] {
                let values = records.compactMap { $0.changes[feature.rawValue] }.filter { up ? $0 > 0 : $0 < 0 }
                guard isHabit(values.count) else { continue }
                let typical = values.reduce(0, +) / Double(values.count)
                habits.append(Habit(kind: .slider(feature, up: up), typicalChange: typical, photos: values.count))
            }
        }
        return habits
    }

    /// A suggestion for this photo from the habits, leaving out what the photo already has.
    static func suggestion(from habits: [Habit], current: EditRecipe, auto: EditRecipe,
                           hasOtherPeople: Bool, available: Set<EditFeature>) -> BackgroundSuggestion? {
        var changes: [EditFeature: FeatureSetting] = [:]
        var phrases: [String] = []
        for habit in habits {
            switch habit.kind {
            case .erasePeople:
                guard hasOtherPeople, available.contains(.removePeople), !current.isActive(.removePeople) else { continue }
                changes[.removePeople] = FeatureSetting(enabled: true, amount: 1)
            case .slider(let feature, let up):
                guard available.contains(feature) else { continue }
                let now = current.amount(feature), before = auto.amount(feature)
                // Already moved that way by hand on this photo: nothing to suggest.
                if up ? now - before >= 0.05 : before - now >= 0.05 { continue }
                let target = min(max(now + habit.typicalChange, feature.range.lowerBound), feature.range.upperBound)
                guard abs(target - now) >= 0.02 else { continue }
                changes[feature] = FeatureSetting(enabled: true, amount: (target * 100).rounded() / 100)
            }
            phrases.append(habit.phrase)
        }
        guard !changes.isEmpty else { return nil }
        let list = phrases.count > 1
            ? phrases.dropLast().joined(separator: ", ") + " and " + phrases.last!
            : phrases[0]
        return BackgroundSuggestion(text: "You usually \(list). Do the same here?", changes: changes)
    }
}
