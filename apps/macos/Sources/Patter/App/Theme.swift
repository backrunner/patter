import AppKit
import SwiftUI

/// Patter's one highlight color, the jade of its icon, for buttons, switches and selected items.
/// Chrome's popup and `AccentColor` in the asset catalog, which colors what AppKit draws,
/// repeat these values. `ThemeTests` keeps them equal.
enum PatterTheme {
    static let accentLight = 0x066E57
    /// White text and dark surfaces both keep enough contrast with this one.
    static let accentDark = 0x138568

    static let accent = color("PatterAccent", light: accentLight, dark: accentDark)
    /// Small text on dark surfaces needs a brighter shade.
    static let text = color("PatterAccentText", light: accentLight, dark: 0x3DBD99)

    private static func color(_ name: String, light: Int, dark: Int) -> NSColor {
        NSColor(name: name) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
    }
}

extension Color {
    static let patter = Color(nsColor: PatterTheme.accent)
}
extension ShapeStyle where Self == Color {
    static var patter: Color { Color.patter }
    static var patterText: Color { Color(nsColor: PatterTheme.text) }
}

/// A text button in Patter's color. The system's link style is always blue.
struct PatterLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(.patterText)
            .opacity(enabled ? configuration.isPressed ? 0.6 : 1 : 0.4).contentShape(Rectangle())
    }
}
