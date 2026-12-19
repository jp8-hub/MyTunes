import Foundation
import SwiftUI

/// Keeps the learned preference profile on the phone. Nothing leaves the device.
@MainActor
final class ProfileStore: ObservableObject {
    private static let profileKey = "preferenceProfile.v1"
    private static let groupsKey = "autoApplyGroups.v1"
    private static let habitsKey = "habitRecords.v1"
    private static let nameKey = "userName.v1"
    private static let myFacesKey = "myFaceSignatures.v2"
    private static let notMyFacesKey = "notMyFaceSignatures.v2"

    /// The user's own face, as numbers (from the setup photos, the photos they edited and the faces
    /// they confirmed), so several-photo editing can pick them out. Kept on the phone only; never a
    /// photo. Keeps learning: the newest 30 are kept.
    var myFaces: [FaceSignature] { (SharedStore.defaults.array(forKey: Self.myFacesKey) as? [Data] ?? []).compactMap(FaceSignature.init(archive:)) }
    /// Faces the user said are not them.
    var notMyFaces: [FaceSignature] { (SharedStore.defaults.array(forKey: Self.notMyFacesKey) as? [Data] ?? []).compactMap(FaceSignature.init(archive:)) }

    func addMyFace(_ signature: Data?) { append(signature, key: Self.myFacesKey, keep: 30) }
    func addNotMyFace(_ signature: Data?) { append(signature, key: Self.notMyFacesKey, keep: 30) }

    private func append(_ data: Data?, key: String, keep: Int) {
        guard let data else { return }
        let old = SharedStore.defaults.array(forKey: key) as? [Data] ?? []
        SharedStore.defaults.set(Array((old + [data]).suffix(keep)), forKey: key)
    }

    /// Forgets the saved faces (with "Redo setup" once the new tune is done).
    func clearFaces() {
        SharedStore.defaults.removeObject(forKey: Self.myFacesKey)
        SharedStore.defaults.removeObject(forKey: Self.notMyFacesKey)
    }

    /// The user's first name, if they gave one. Kept on the phone only.
    @Published var userName: String { didSet { SharedStore.defaults.set(userName, forKey: Self.nameKey) } }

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
    @Published var profile: EditRecipe? {
        didSet {
            if profile != oldValue, profile != nil {
                // The setup learns from 3 photos; every "Remember" after that adds one.
                tunePhotoCount = oldValue == nil ? 3 : tunePhotoCount + 1
                tuneUpdated = Date()
            }
            save()
        }
    }

    /// How many photos the tune was learned from, and when it last changed (for the start page).
    @Published private(set) var tunePhotoCount: Int { didSet { SharedStore.defaults.set(tunePhotoCount, forKey: Self.countKey) } }
    @Published private(set) var tuneUpdated: Date? { didSet { SharedStore.defaults.set(tuneUpdated, forKey: Self.updatedKey) } }
    private static let countKey = "tunePhotoCount.v1"
    private static let updatedKey = "tuneUpdated.v1"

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
        let defaults = SharedStore.defaults
        userName = defaults.string(forKey: Self.nameKey) ?? ""
        tunePhotoCount = max(3, defaults.integer(forKey: Self.countKey))
        tuneUpdated = defaults.object(forKey: Self.updatedKey) as? Date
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

    func reset() { profile = nil; habitRecords = []; clearFaces() }

    // MARK: Redo setup

    private static let redoKey = "redoSetupBackup.v1"
    /// The user is redoing the 3-photo setup. The old tune stays in use (and comes back on
    /// Cancel) until the 3 new photos are done.
    @Published private(set) var isRedoingSetup = SharedStore.defaults.data(forKey: "redoSetupBackup.v1") != nil

    func startRedo() {
        guard !isRedoingSetup else { return }
        let backup = (try? JSONEncoder().encode(habitRecords)) ?? Data()
        SharedStore.defaults.set(backup, forKey: Self.redoKey)
        isRedoingSetup = true
        habitRecords = []
    }

    /// Back to the old tune and its habits, as if the redo never started.
    func cancelRedo() {
        if let data = SharedStore.defaults.data(forKey: Self.redoKey),
           let old = try? JSONDecoder().decode([HabitRecord].self, from: data) { habitRecords = old }
        SharedStore.defaults.removeObject(forKey: Self.redoKey)
        isRedoingSetup = false
    }

    /// The 3 new photos are done: the new tune replaces the old one.
    func finishRedo(with newProfile: EditRecipe) {
        profile = newProfile
        tunePhotoCount = 3
        SharedStore.defaults.removeObject(forKey: Self.redoKey)
        isRedoingSetup = false
    }

    private func save() {
        let defaults = SharedStore.defaults
        if let profile, let data = try? JSONEncoder().encode(profile) {
            defaults.set(data, forKey: Self.profileKey)
        } else {
            defaults.removeObject(forKey: Self.profileKey)
        }
        defaults.set(autoApply, forKey: Self.groupsKey)
        if let data = try? JSONEncoder().encode(habitRecords) { defaults.set(data, forKey: Self.habitsKey) }
    }
}
