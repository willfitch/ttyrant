import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// The colors of the parts of the app, from the theme on show: see
/// `ThemePart`. SwiftUI views that read them redraw on a change; the AppKit
/// views are told by their window controller's `apply(_:)`.
@MainActor
@Observable
final class ChromeColors {
    static let shared = ChromeColors()

    /// The frame around the panels, the strip under the tabs, the selected
    /// tab and the status bar.
    private(set) var border = NSColor.black
    /// Whether the panels are light: system parts in them turn light too.
    private(set) var isLight = false
    /// Every part on every background, worked out once for a theme: rows ask often.
    private var parts: [ThemeSurface: [ThemePart: PartColor]] = [:]
    @ObservationIgnored private var colors: Theme.Colors?

    init() { follow(Theme.standard.dark) }

    func follow(_ appearance: Appearance) { follow(appearance.colors) }

    private func follow(_ colors: Theme.Colors) {
        // A view that read them would redraw though nothing changed.
        guard colors != self.colors else { return }
        self.colors = colors
        border = NSColor(hex: colors.appBorder) ?? .black
        isLight = colors.background(of: .panel).isLight
        var parts: [ThemeSurface: [ThemePart: PartColor]] = [:]
        for surface in ThemeSurface.allCases {
            for part in ThemePart.allCases { parts[surface, default: [:]][part] = colors.color(of: part, on: surface) }
        }
        self.parts = parts
    }

    func color(_ part: ThemePart, on surface: ThemeSurface = .panel) -> PartColor {
        parts[surface]?[part] ?? PartColor(rgb: nil)
    }
}

extension NSColor {
    /// The color of a part of the app, on what it is drawn on.
    @MainActor static func part(_ part: ThemePart, on surface: ThemeSurface = .panel) -> NSColor {
        ChromeColors.shared.color(part, on: surface).nsColor
    }

    /// Text on a fill in this color.
    @MainActor var textOver: NSColor { hex.flatMap(RGB.init(hex:))?.readsBetterInBlack == false ? .white : .black }

    /// Text or an icon on a fill in a part's color.
    @MainActor static func over(_ part: ThemePart, on surface: ThemeSurface = .panel) -> NSColor {
        // On its own accent color macOS draws white.
        ChromeColors.shared.color(part, on: surface).rgb?.readsBetterInBlack == true ? .black : .white
    }
}

extension Color {
    /// The color of a part of the app, on what it is drawn on.
    @MainActor static func part(_ part: ThemePart, on surface: ThemeSurface = .panel) -> Color {
        let color = ChromeColors.shared.color(part, on: surface)
        return color.rgb == nil ? .accentColor.opacity(color.opacity) : Color(nsColor: color.nsColor)
    }

    /// Text or an icon on a fill in a part's color.
    @MainActor static func over(_ part: ThemePart, on surface: ThemeSurface = .panel) -> Color {
        Color(nsColor: .over(part, on: surface))
    }
}

extension PartColor {
    var nsColor: NSColor {
        let solid = rgb.flatMap { NSColor(hex: $0.hex) } ?? .controlAccentColor
        return opacity == 1 ? solid : solid.withAlphaComponent(opacity)
    }
}

extension EnvironmentValues {
    /// What a view that is used both in the panels and in the center is drawn on.
    @Entry var surface = ThemeSurface.panel
}
