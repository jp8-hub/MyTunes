import Foundation
import UIKit

/// Keeps the photo being edited safe: the original and every change are written to disk as the
/// user works, so after a crash or a force-quit the app can open the photo again, exactly as it was.
enum Autosave {
    struct State: Codable {
        var recipe: EditRecipe
        var autoRecipe: EditRecipe?
        var strokes: [BrushStroke]
        var smoothStrokes: [BrushStroke]
        var pushes: [LiquifyPush]? = nil
        var crop: CropSettings
        var focusCentres: [CGPoint]?
        var selectedPerson: Int?
        var isAutoEdit: Bool
        var savedAt = Date()
    }

    private static let queue = DispatchQueue(label: "MyTune.autosave", qos: .utility)

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Autosave", isDirectory: true)
    }
    private static var photoURL: URL { folder.appendingPathComponent("photo.jpg") }
    private static var stateURL: URL { folder.appendingPathComponent("state.json") }

    /// Starts keeping a new photo: writes the original once.
    static func begin(original: UIImage, state: State) {
        queue.async {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: stateURL)
            guard let data = original.jpegData(compressionQuality: 0.95) else { return }
            do {
                try data.write(to: photoURL, options: .atomic)
                try write(state)
            } catch { Diag.error("Autosave photo", error) }
        }
    }

    /// Writes the current edits (small, fast; called after every change).
    static func save(_ state: State) {
        queue.async {
            guard FileManager.default.fileExists(atPath: photoURL.path) else { return }
            do { try write(state) } catch { Diag.error("Autosave state", error) }
        }
    }

    private static func write(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    /// The photo left open when the app last stopped, if any.
    static func load() -> (image: UIImage, state: State)? {
        queue.sync {
            guard let data = try? Data(contentsOf: stateURL),
                  let state = try? JSONDecoder().decode(State.self, from: data),
                  let image = UIImage(contentsOfFile: photoURL.path) else { return nil }
            return (image, state)
        }
    }

    static var exists: Bool { queue.sync { FileManager.default.fileExists(atPath: stateURL.path) } }

    /// The photo was saved or closed on purpose: nothing to bring back.
    static func clear() {
        queue.async { try? FileManager.default.removeItem(at: folder) }
    }

    /// Waits until everything queued is on disk (tests).
    static func flush() { queue.sync {} }
}
