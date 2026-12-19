import Foundation
import SwiftUI

/// Keeps the learned preference profile on the phone. Nothing leaves the device.
@MainActor
final class ProfileStore: ObservableObject {
    private static let profileKey = "preferenceProfile.v1"
    private static let groupsKey = "autoApplyGroups.v1"
    private static let habitsKey = "habitRecords.v1"
    private static let nameKey = "userName.v1"
    private static let myFacesKey = "myFacePrints.v1"

    /// Prints of the user's own face (from the photos they edited), so several-photo editing can
    /// pick them out. Kept on the phone only; never a photo, only Vision's numbers.
    var myFacePrints: [Data] { UserDefaults.standard.array(forKey: Self.myFacesKey) as? [Data] ?? [] }

    func addMyFace(_ print: Data?) {
        guard let print else { return }
        UserDefaults.standard.set(Array((myFacePrints + [print]).suffix(12)), forKey: Self.myFacesKey)
    }

    /// The user's first name, if they gave one. Kept on the phone only.
    @Published var userName: String { didSet { UserDefaults.standard.set(userName, forKey: Self.nameKey) } }

    /// "Johanna's Tune" when a name is set, otherwise "MyTune": for the user's own saved style.
    var styleTitle: String {
        let name = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "MyTune" }
        return name.hasSuffix("s") || name.hasSuffix("x") || name.hasSuffix("z") ? "\(name)' Tune" : "\(name)'s Tune"
    }

    /// "Hi Johanna" when a name is set.
    var greeting: String? {
        let name = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : "Hi \(name)"
    }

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
        userName = defaults.string(forKey: Self.nameKey) ?? ""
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
        for group in EditGroup.allCases {
            recipe.setGroup(group, enabled: true)
            if !isAutoApplied(group) { recipe.setTune(group, on: false) }
        }
        return recipe
    }

    func reset() { profile = nil; habitRecords = []; UserDefaults.standard.removeObject(forKey: Self.myFacesKey) }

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
