import Darwin
import Foundation

/// The storage the app and the "Edit with MyTune" Photos extension share (an App Group on the
/// phone): the learned tune, the group switches and the user's face numbers. Nothing leaves the phone.
enum SharedStore {
    static let groupID = "group.app.photoautoedit.ios"
    static let profileKey = "preferenceProfile.v1"
    static let groupsKey = "autoApplyGroups.v1"
    static let myFacesKey = "myFaceSignatures.v2"
    static let notMyFacesKey = "notMyFaceSignatures.v2"
    static let extensionUsesKey = "extensionUses.v1"

    /// The shared defaults (the plain app defaults when the App Group isn't available, e.g. on a Mac).
    /// A short trace of what the Photos extensions did (in the shared folder, numbers and steps
    /// only, never photo content), so a failure on the phone can be read afterwards.
    /// Memory this process uses right now, in MB (for the extension trace: extensions get little).
    static var memoryMB: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return ok == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    /// Photos shared to MyTune from another app (Photos: Share > MyTune). The share sheet gives an
    /// extension far too little memory to tune a photo well (iOS ended it at about 120 MB), so it
    /// only puts the photo here and opens the app, which tunes it at full quality.
    static var inbox: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    /// The link the share extension opens the app with.
    static let inboxLink = URL(string: "mytune://shared")!

    /// The shared photos waiting, moved into this app's own temporary folder (oldest first); the
    /// inbox is empty afterwards.
    static func takeInbox() -> [URL] {
        guard let inbox, let names = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.creationDateKey]) else { return [] }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("Shared-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let sorted = names.filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var out: [URL] = []
        for url in sorted {
            let to = target.appendingPathComponent(url.lastPathComponent)
            if (try? FileManager.default.moveItem(at: url, to: to)) != nil { out.append(to) } else { try? FileManager.default.removeItem(at: url) }
        }
        return out
    }

    static func trace(_ step: String) {
        guard let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return }
        let url = folder.appendingPathComponent("extension-trace.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(Bundle.main.bundleIdentifier ?? "?") \(step)\n"
        let old = (try? Data(contentsOf: url)) ?? Data()
        try? (old.suffix(40_000) + Data(line.utf8)).write(to: url)
    }

    static let defaults: UserDefaults = {
        guard let shared = UserDefaults(suiteName: groupID) else { return .standard }
        // Once: bring over what the app saved before the App Group existed.
        if !shared.bool(forKey: "migrated.v1") {
            for (key, value) in UserDefaults.standard.dictionaryRepresentation()
            where key.hasSuffix(".v1") || key.hasSuffix(".v2") {
                if shared.object(forKey: key) == nil { shared.set(value, forKey: key) }
            }
            shared.set(true, forKey: "migrated.v1")
        }
        return shared
    }()

    static var profile: EditRecipe? {
        defaults.data(forKey: profileKey).flatMap { try? JSONDecoder().decode(EditRecipe.self, from: $0) }
    }

    static func isAutoApplied(_ group: EditGroup) -> Bool {
        (defaults.dictionary(forKey: groupsKey) as? [String: Bool])?[group.rawValue] ?? true
    }

    static var myFaces: [FaceSignature] { (defaults.array(forKey: myFacesKey) as? [Data] ?? []).compactMap(FaceSignature.init(archive:)) }
    static var notMyFaces: [FaceSignature] { (defaults.array(forKey: notMyFacesKey) as? [Data] ?? []).compactMap(FaceSignature.init(archive:)) }

    /// The tune for a new photo: the profile, minus the switched-off groups.
    static func recipeForNewPhoto() -> EditRecipe? {
        guard var recipe = profile else { return nil }
        for group in EditGroup.allCases {
            recipe.setGroup(group, enabled: true)
            if !isAutoApplied(group) { recipe.setTune(group, on: false) }
        }
        return recipe
    }

    // MARK: Free limit (hook for a later subscription)

    /// How many photos the Photos extension may edit for free each month. Unlimited for now; a
    /// subscription check goes here later.
    static var freeExtensionEditsPerMonth = Int.max
    static var hasSubscription: Bool { true }

    static func mayUseExtension() -> Bool {
        hasSubscription || extensionUsesThisMonth < freeExtensionEditsPerMonth
    }

    static var extensionUsesThisMonth: Int {
        let stored = defaults.dictionary(forKey: extensionUsesKey) as? [String: Int] ?? [:]
        return stored[monthKey] ?? 0
    }

    static func countExtensionUse() {
        var stored = defaults.dictionary(forKey: extensionUsesKey) as? [String: Int] ?? [:]
        stored = [monthKey: (stored[monthKey] ?? 0) + 1]
        defaults.set(stored, forKey: extensionUsesKey)
    }

    private static var monthKey: String {
        let c = Calendar.current.dateComponents([.year, .month], from: Date())
        return "\(c.year ?? 0)-\(c.month ?? 0)"
    }
}
