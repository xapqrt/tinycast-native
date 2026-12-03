import Foundation

/// Colour values live here as hex so contrast can be computed and asserted, not
/// eyeballed. The app maps these to SwiftUI colours; the checks run the maths.
public struct ThemeSpec {
    public let base: String
    public let surface: String
    public let surfaceRaised: String
    public let hairline: String
    public let hairlineStrong: String
    public let textPrimary: String
    public let textSecondary: String
    public let textTertiary: String
    public let accent: String
    public let accentSoft: String
    public let accentText: String
    public let success: String
    public let danger: String
    public let warning: String

    public static func dark(increaseContrast: Bool = false) -> ThemeSpec {
        let hairline = increaseContrast ? "#FFFFFF2E" : "#FFFFFF14"
        let hairlineStrong = increaseContrast ? "#FFFFFF47" : "#FFFFFF24"
        return ThemeSpec(
            base: "#16171B", surface: "#1E2026", surfaceRaised: "#262932",
            hairline: hairline, hairlineStrong: hairlineStrong,
            textPrimary: "#F5F6F8",
            textSecondary: increaseContrast ? "#C6CBD6" : "#A0A6B4",
            textTertiary: increaseContrast ? "#A0A6B4" : "#6E7482",
            accent: "#FFB020",
            accentSoft: blend("#FFB020", over: "#1E2026", ratio: 0.16),
            accentText: "#1A1205",
            success: "#3DD68C", danger: "#FF5C5C", warning: "#FFB020")
    }

    public static func light(increaseContrast: Bool = false) -> ThemeSpec {
        let hairline = increaseContrast ? "#00000033" : "#0000001A"
        let hairlineStrong = increaseContrast ? "#0000004D" : "#00000029"
        return ThemeSpec(
            base: "#F7F7F9", surface: "#FFFFFF", surfaceRaised: "#FFFFFF",
            hairline: hairline, hairlineStrong: hairlineStrong,
            textPrimary: "#14151A",
            textSecondary: increaseContrast ? "#3F4654" : "#5B6270",
            textTertiary: increaseContrast ? "#5B6270" : "#8A909C",
            // #B26A00 from the brief is 4.24:1 with white text; darkened just enough
            // to clear 4.5:1 while staying amber.
            accent: "#A86000",
            accentSoft: blend("#A86000", over: "#FFFFFF", ratio: 0.12),
            accentText: "#FFFFFF",
            success: "#1B8A57", danger: "#C62828", warning: "#9A6100")
    }

    // MARK: - Maths

    public static func components(_ hex: String) -> (r: Double, g: Double, b: Double) {
        var value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if value.count == 8 { value = String(value.prefix(6)) }
        guard value.count == 6, let number = UInt32(value, radix: 16) else { return (0, 0, 0) }
        return (Double((number >> 16) & 0xFF) / 255,
                Double((number >> 8) & 0xFF) / 255,
                Double(number & 0xFF) / 255)
    }

    public static func alpha(_ hex: String) -> Double {
        let value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard value.count == 8, let number = UInt32(value, radix: 16) else { return 1 }
        return Double(number & 0xFF) / 255
    }

    /// WCAG relative luminance.
    public static func luminance(_ hex: String) -> Double {
        let c = components(hex)
        func channel(_ v: Double) -> Double {
            v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
    }

    public static func contrast(_ a: String, _ b: String) -> Double {
        let la = luminance(a), lb = luminance(b)
        let lighter = max(la, lb), darker = min(la, lb)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Opaque composite of `foreground` at `ratio` over `background`.
    public static func blend(_ foreground: String, over background: String, ratio: Double) -> String {
        let f = components(foreground), b = components(background)
        let r = Int(((f.r * ratio) + (b.r * (1 - ratio))) * 255)
        let g = Int(((f.g * ratio) + (b.g * (1 - ratio))) * 255)
        let bl = Int(((f.b * ratio) + (b.b * (1 - ratio))) * 255)
        return String(format: "#%02X%02X%02X", r, g, bl)
    }
}
