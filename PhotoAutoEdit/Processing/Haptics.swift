#if canImport(UIKit)
import UIKit

/// Small, quiet taps (no sounds): they follow the phone's own setting for system haptics.
@MainActor
enum Haptics {
    private static let selection = UISelectionFeedbackGenerator()
    private static let soft = UIImpactFeedbackGenerator(style: .soft)
    private static let notification = UINotificationFeedbackGenerator()

    /// A slider snapped to its middle (0).
    static func tick() { selection.selectionChanged() }
    /// MyTune recognized the user in a photo.
    static func recognized() { soft.impactOccurred(intensity: 0.7) }
    /// The photo was saved.
    static func success() { notification.notificationOccurred(.success) }
    /// The learned tune is shown for the first time.
    static func reveal() { soft.impactOccurred(intensity: 1) }
}
#else
@MainActor
enum Haptics {
    static func tick() {}
    static func recognized() {}
    static func success() {}
    static func reveal() {}
}
#endif
