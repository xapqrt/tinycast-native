import SwiftUI
import AppKit
import TinycastKit

extension Color {
    init(hex: String) {
        let trimmed = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard trimmed.count >= 6, let value = UInt32(trimmed.prefix(6), radix: 16) else {
            self = .clear
            return
        }
        let alpha = trimmed.count == 8 ? Double(UInt32(trimmed.suffix(2), radix: 16) ?? 255) / 255 : 1
        self = Color(.sRGB,
                     red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255,
                     opacity: alpha)
    }
}

/// Semantic colours for the launcher. Every value comes from ThemeSpec, so the
/// checks can compute contrast from the same numbers the UI renders.
struct Theme {
    let spec: ThemeSpec
    let dark: Bool
    let reduceTransparency: Bool
    let reduceMotion: Bool

    var base: Color { Color(hex: spec.base) }
    var surface: Color { Color(hex: spec.surface) }
    var raised: Color { Color(hex: spec.surfaceRaised) }
    var hairline: Color { Color(hex: spec.hairline) }
    var hairlineStrong: Color { Color(hex: spec.hairlineStrong) }
    var text: Color { Color(hex: spec.textPrimary) }
    var secondary: Color { Color(hex: spec.textSecondary) }
    var tertiary: Color { Color(hex: spec.textTertiary) }
    var accent: Color { Color(hex: spec.accent) }
    var accentSoft: Color { Color(hex: spec.accentSoft) }
    var accentText: Color { Color(hex: spec.accentText) }
    var success: Color { Color(hex: spec.success) }
    var danger: Color { Color(hex: spec.danger) }
    var warning: Color { Color(hex: spec.warning) }

    init(colorScheme: ColorScheme, appearance: Appearance) {
        dark = colorScheme == .dark
        reduceTransparency = appearance.reduceTransparency || appearance.forceOpaque
        reduceMotion = appearance.reduceMotion
        spec = dark ? ThemeSpec.dark(increaseContrast: appearance.increaseContrast)
                    : ThemeSpec.light(increaseContrast: appearance.increaseContrast)
    }

    /// Material is only used when transparency is allowed.
    var panelBackground: AnyView {
        if reduceTransparency {
            return AnyView(surface)
        }
        return AnyView(ZStack {
            VisualEffect(material: dark ? .hudWindow : .popover)
            base.opacity(dark ? 0.55 : 0.35)
        })
    }

    var selectionFill: Color { Color(hex: spec.accentSoft) }
    var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.09) }
}

/// Accessibility flags, refreshed when the system settings change.
final class Appearance: ObservableObject {
    static let shared = Appearance()

    @Published var increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    @Published var reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    @Published var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    /// Off-screen snapshots cannot draw a behind-window material, so they use the
    /// flat surface instead.
    var forceOpaque = false

    private init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            self.reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            self.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }
}
