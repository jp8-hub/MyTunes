import SwiftUI
import UIKit

/// MyTune's "Black & Blush" colours, in a clean Apple style.
enum Theme {
    /// Near-black, used for text accents and controls (the app's accent colour).
    static let ink = Color(red: 0x1C / 255, green: 0x1B / 255, blue: 0x1D / 255)
    /// Blush pink for the main actions and highlights.
    static let blush = Color(red: 0xB8 / 255, green: 0x54 / 255, blue: 0x6E / 255)
    /// Soft pink for gentle backgrounds.
    static let soft = Color(red: 0xF6 / 255, green: 0xE1 / 255, blue: 0xE4 / 255)
    /// Warm white page background (#FAF7F6). Dark mode keeps the normal dark background.
    static let paper = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? .systemBackground
            : UIColor(red: 0xFA / 255, green: 0xF7 / 255, blue: 0xF6 / 255, alpha: 1)
    })
    // Text uses Apple's system font (SF Pro), which SwiftUI uses by default.
}
