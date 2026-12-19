#if canImport(UIKit)
import UIKit

/// Clear but quiet taps (no sounds) at the moments that matter, never on every slider step.
/// They follow the phone's own setting (Settings → Sounds & Haptics → System Haptics).
@MainActor
enum Haptics {
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private static let notification = UINotificationFeedbackGenerator()

    /// Wakes the Taptic Engine, so the first tap isn't late or lost.
    static func prepare() { rigid.prepare(); medium.prepare(); heavy.prepare(); notification.prepare() }

    /// A slider snapped to 0, a tool or area picked.
    static func tick() { rigid.impactOccurred(intensity: 1); rigid.prepare() }
    /// A switch turned on or off, a person chosen, undo or redo.
    static func toggle() { heavy.impactOccurred(intensity: 0.9); heavy.prepare() }
    /// Something that took a moment is done (erasing, smoothing, a batch): the clear double tap.
    static func done() { notification.notificationOccurred(.success); notification.prepare() }
    /// MyTune recognized the user in a photo.
    static func recognized() { heavy.impactOccurred(intensity: 1); heavy.prepare() }
    /// The photo was saved, or the choice was remembered.
    static func success() { notification.notificationOccurred(.success); notification.prepare() }
    /// The learned tune is shown for the first time.
    static func reveal() { notification.notificationOccurred(.success); notification.prepare() }
}
#else
@MainActor
enum Haptics {
    static func prepare() {}
    static func tick() {}
    static func toggle() {}
    static func done() {}
    static func recognized() {}
    static func success() {}
    static func reveal() {}
}
#endif
