import Foundation
import SwiftUI

/// Keeps the learned preference profile on the phone. Nothing leaves the device.
@MainActor
final class ProfileStore: ObservableObject {
    private static let profileKey = "preferenceProfile.v1"
    private static let groupsKey = "autoApplyGroups.v1"
    private static let habitsKey = "habitRecords.v1"

    /// The learned preferences, or nil until the 3-photo setup is done.
    @Published var profile: EditRecipe? { didSet { save() } }

    /// Which groups (Face, Body, Background) are applied automatically to new photos.
    @Published var autoApply: [String: Bool] { didSet { save() } }

    /// What the user did to the background of their last finished photos (newest last).
    @Published private(set) var habitRecords: [HabitRecord] { didSet { save() } }

    /// Habits seen in 3 or more photos; empty until then.
    var habits: [Habit] { Habit.found(in: habitRecords) }

    func removeLastRecord() { habitRecords = Array(habitRecords.dropLast()) }

    func record(_ record: HabitRecord) {
        habitRecords = Array((habitRecords + [record]).suffix(30))
    }

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.profileKey),
           let decoded = try? JSONDecoder().decode(EditRecipe.self, from: data) {
            profile = decoded
        } else {
            profile = nil
        }
        autoApply = (defaults.dictionary(forKey: Self.groupsKey) as? [String: Bool]) ?? [:]
        if let data = defaults.data(forKey: Self.habitsKey),
           let decoded = try? JSONDecoder().decode([HabitRecord].self, from: data) {
            habitRecords = decoded
        } else {
            habitRecords = []
        }
    }

    func isAutoApplied(_ group: EditGroup) -> Bool { autoApply[group.rawValue] ?? true }

    func binding(for group: EditGroup) -> Binding<Bool> {
        Binding(get: { self.isAutoApplied(group) },
                set: { self.autoApply[group.rawValue] = $0 })
    }

    /// The recipe to start a new photo with: the profile, minus any switched-off groups.
    func recipeForNewPhoto() -> EditRecipe {
        var recipe = profile ?? .starter
        for group in EditGroup.allCases { recipe.setGroup(group, enabled: isAutoApplied(group)) }
        return recipe
    }

    func reset() { profile = nil; habitRecords = [] }

    private func save() {
        let defaults = UserDefaults.standard
        if let profile, let data = try? JSONEncoder().encode(profile) {
            defaults.set(data, forKey: Self.profileKey)
        } else {
            defaults.removeObject(forKey: Self.profileKey)
        }
        defaults.set(autoApply, forKey: Self.groupsKey)
        if let data = try? JSONEncoder().encode(habitRecords) { defaults.set(data, forKey: Self.habitsKey) }
    }
}
