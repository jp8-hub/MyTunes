import SwiftUI
import UIKit

/// MyTune's "Black & Blush" colours, in a clean Apple style.
enum Theme {
    /// Near-black, used for text accents and controls (the app's accent colour).
    /// In dark mode the same role in near-white, so titles never disappear on black.
    static let ink = dynamic(light: (0x1C, 0x1B, 0x1D), dark: (0xF4, 0xF1, 0xF2))
    /// Muted grey for quiet text like the tagline (#645E62).
    static let muted = dynamic(light: (0x64, 0x5E, 0x62), dark: (0xA9, 0xA2, 0xA6))
    /// The app's line: you can still change the edits on every photo afterwards.
    static let tagline = "Every photo, in your tune."
    /// Blush pink for the main actions and highlights.
    static let blush = Color(red: 0xB8 / 255, green: 0x54 / 255, blue: 0x6E / 255)
    /// Soft pink for gentle backgrounds.
    /// Card borders and the lines between rows.
    static let hairline = dynamic(light: (0xEC, 0xE7, 0xE8), dark: (0x3A, 0x35, 0x37))
    static let soft = dynamic(light: (0xF6, 0xE1, 0xE4), dark: (0x3B, 0x24, 0x2A))
    /// Warm white page background (#FAF7F6). Dark mode keeps the normal dark background.
    static let paper = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? .systemBackground
            : UIColor(red: 0xFA / 255, green: 0xF7 / 255, blue: 0xF6 / 255, alpha: 1)
    })
    private static func dynamic(light: (Int, Int, Int), dark: (Int, Int, Int)) -> Color {
        Color(UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1)
        })
    }
    // Text uses Apple's system font (SF Pro), which SwiftUI uses by default.
}
