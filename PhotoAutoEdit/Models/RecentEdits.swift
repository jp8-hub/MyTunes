import Foundation
import UIKit

/// The last photos the user saved, with every edit, so a photo can be opened again and changed
/// (the "Recently edited" row on the home page). Kept only in the app's own storage on the iPhone.
enum RecentEdits {
    struct Entry: Codable, Identifiable, Equatable {
        var id: UUID
        var savedAt: Date
        var state: Autosave.State

        static func == (a: Entry, b: Entry) -> Bool { a.id == b.id && a.savedAt == b.savedAt }
    }

    static let keep = 8
    private static let queue = DispatchQueue(label: "MyTune.recent", qos: .utility)

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Recent", isDirectory: true)
    }
    private static var listURL: URL { folder.appendingPathComponent("list.json") }
    static func originalURL(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString)-original.jpg") }
    static func thumbURL(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString)-thumb.jpg") }

    /// Newest first.
    static func list() -> [Entry] {
        queue.sync { readList() }
    }

    private static func readList() -> [Entry] {
        guard let data = try? Data(contentsOf: listURL) else { return [] }
        return ((try? JSONDecoder().decode([Entry].self, from: data)) ?? [])
            .filter { FileManager.default.fileExists(atPath: originalURL($0.id).path) }
    }

    /// Remembers a saved photo. The same photo saved again replaces its entry (same id).
    static func add(id: UUID, original: UIImage, edited: UIImage, state: Autosave.State, done: (() -> Void)? = nil) {
        queue.async {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let originalPath = originalURL(id)
            if !FileManager.default.fileExists(atPath: originalPath.path) {
                try? original.resized(maxSide: 3000).jpegData(compressionQuality: 0.92)?.write(to: originalPath, options: .atomic)
            }
            try? edited.resized(maxSide: 360).jpegData(compressionQuality: 0.85)?.write(to: thumbURL(id), options: .atomic)
            var entries = readList().filter { $0.id != id }
            entries.insert(Entry(id: id, savedAt: Date(), state: state), at: 0)
            for old in entries.dropFirst(keep) { remove(old.id) }
            entries = Array(entries.prefix(keep))
            try? JSONEncoder().encode(entries).write(to: listURL, options: .atomic)
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    private static func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: originalURL(id))
        try? FileManager.default.removeItem(at: thumbURL(id))
    }

    static func thumbnail(_ id: UUID) -> UIImage? { UIImage(contentsOfFile: thumbURL(id).path) }
    static func original(_ id: UUID) -> UIImage? { UIImage(contentsOfFile: originalURL(id).path) }

    /// Waits until everything queued is on disk (tests).
    static func flush() { queue.sync {} }
}
