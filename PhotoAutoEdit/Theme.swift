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

    /// White cards on the warm page (a raised dark grey in dark mode).
    static let card = Color(UIColor { $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .white })

    /// Spacing scale.
    enum Space {
        static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 20, xxl: CGFloat = 28
    }

    /// Corner radii.
    enum Radius {
        static let s: CGFloat = 12, m: CGFloat = 16, l: CGFloat = 20, xl: CGFloat = 28
    }

    /// Type scale (system font, grows with Dynamic Type).
    enum Font {
        static let largeTitle = SwiftUI.Font.largeTitle.weight(.bold)
        static let title = SwiftUI.Font.title2.weight(.bold)
        static let sectionTitle = SwiftUI.Font.title3.weight(.bold)
        static let rowTitle = SwiftUI.Font.body.weight(.semibold)
        static let body = SwiftUI.Font.body
        static let caption = SwiftUI.Font.footnote
        static let overline = SwiftUI.Font.caption.weight(.semibold)
    }

    /// The app's spring for things that move or appear.
    static let spring = Animation.spring(response: 0.38, dampingFraction: 0.86)
}

/// A white card with a 1 pt hairline border and a soft shadow.
struct CardBackground: ViewModifier {
    var radius: CGFloat = Theme.Radius.l
    var padding: CGFloat? = Theme.Space.l
    func body(content: Content) -> some View {
        content
            .padding(padding ?? 0)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.045), radius: 14, y: 6)
    }
}

extension View {
    /// MyTune's card look.
    func card(radius: CGFloat = Theme.Radius.l, padding: CGFloat? = Theme.Space.l) -> some View {
        modifier(CardBackground(radius: radius, padding: padding))
    }
}

/// The main action: an ink capsule with white text (white on ink in dark mode turns around).
struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = Theme.ink
    func makeBody(configuration: Configuration) -> some View {
        PrimaryBody(configuration: configuration, tint: tint)
    }
    private struct PrimaryBody: View {
        let configuration: Configuration
        let tint: Color
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorScheme) private var scheme
        var body: some View {
            configuration.label
                .font(.body.weight(.semibold))
                .foregroundStyle(tint == Theme.ink ? Color(UIColor.systemBackground) : .white)
                .frame(maxWidth: .infinity, minHeight: 54)
                .padding(.horizontal, Theme.Space.l)
                .background(Capsule().fill(tint))
                .opacity(enabled ? (configuration.isPressed ? 0.86 : 1) : 0.4)
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(Theme.spring, value: configuration.isPressed)
        }
    }
}

/// The second action: white with a hairline border.
struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .frame(maxWidth: .infinity, minHeight: 50)
            .padding(.horizontal, Theme.Space.l)
            .background(Capsule().fill(Theme.card))
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.04), radius: 8, y: 3)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(Theme.spring, value: configuration.isPressed)
    }
}

/// A round "glass" button for top bars (back, share and the like).
struct GlassIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .frame(width: 40, height: 40)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Theme.hairline.opacity(0.8), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(Theme.spring, value: configuration.isPressed)
    }
}

/// A small soft square with a blush symbol, in front of a row.
struct IconTile: View {
    let symbol: String
    var size: CGFloat = 32
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(Theme.blush)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).fill(Theme.soft))
            .accessibilityHidden(true)
    }
}

/// A value like "+45" in a little pill (grey when it's 0).
struct ValuePill: View {
    let text: String
    var active = true
    var body: some View {
        Text(text)
            .font(.footnote.weight(.semibold)).monospacedDigit()
            .foregroundStyle(active ? Theme.blush : Theme.muted)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(active ? Theme.soft : Theme.hairline.opacity(0.6)))
    }
}

/// A short message at the bottom that goes away by itself (with a haptic), instead of an alert.
struct Toast: View {
    let text: String
    var symbol = "checkmark.circle.fill"
    var body: some View {
        Label(text, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(UIColor.systemBackground))
            .labelStyle(ToastLabel())
            .padding(.horizontal, 18).padding(.vertical, 13)
            .background(Capsule().fill(Theme.ink))
            .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
            .padding(.horizontal, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityAddTraits(.isStaticText)
    }
    private struct ToastLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 8) { configuration.icon.foregroundStyle(Theme.blush); configuration.title }
        }
    }
}
