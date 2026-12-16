import AppKit
import SwiftUI

/// Text colours that keep the WCAG AAA contrast ratio (7:1) on the app's own backgrounds.
///
/// SwiftUI's `.secondary` and `.tertiary` are the system's own quiet greys, and measured against
/// these backgrounds they land around 4.5:1 in light mode and 3.5:1 in dark mode — enough for AA,
/// short of AAA. The palette below is fixed hex so the ratio can be measured rather than hoped
/// for: `contrast` is the WCAG 2.1 formula, and the tests hold every pair at 7:1 or better.
public enum A11y {
    /// One measured set of colours for one appearance.
    public struct Palette: Sendable {
        /// The window background the text sits on.
        public let background: String
        /// Captions, hints and other quiet text.
        public let secondary: String
        /// Selection and link text.
        public let accent: String
        /// Warnings and missing pieces.
        public let warning: String
        /// The starred take.
        public let star: String
    }

    public static let light = Palette(
        background: "FFFFFF", secondary: "565656", accent: "0F4C9C", warning: "7A4A00",
        star: "6B5000")
    public static let dark = Palette(
        background: "1E1E1E", secondary: "ABABAB", accent: "9CC3FF", warning: "FFC46B",
        star: "FFD60A")

    public static let secondary = adaptive(light.secondary, dark.secondary)
    public static let accent = adaptive(light.accent, dark.accent)
    public static let warning = adaptive(light.warning, dark.warning)
    public static let star = adaptive(light.star, dark.star)

    /// A colour that follows the appearance it is drawn in.
    public static func adaptive(_ light: String, _ dark: String) -> Color {
        Color(nsColor: adaptiveNSColor(light, dark))
    }

    static func adaptiveNSColor(_ light: String, _ dark: String) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return nsColor(isDark ? dark : light)
        }
    }

    public static func nsColor(_ hex: String) -> NSColor {
        let value = UInt32(hex, radix: 16) ?? 0
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// WCAG 2.1 contrast ratio between two `RRGGBB` colours, from 1 to 21.
    public static func contrast(_ a: String, _ b: String) -> Double {
        let first = luminance(a)
        let second = luminance(b)
        let lightest = max(first, second)
        let darkest = min(first, second)
        return (lightest + 0.05) / (darkest + 0.05)
    }

    /// WCAG relative luminance: sRGB channels linearised, then weighted.
    public static func luminance(_ hex: String) -> Double {
        let value = UInt32(hex, radix: 16) ?? 0
        func channel(_ shift: UInt32) -> Double {
            let raw = Double((value >> shift) & 0xFF) / 255
            return raw <= 0.04045 ? raw / 12.92 : pow((raw + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
}
