import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct CodeColorsTests {
    private func appearance(_ theme: Theme, isDark: Bool) -> Appearance {
        var appearance = Appearance()
        appearance.systemIsDark = isDark
        var library = ThemeLibrary()
        library.set(theme)
        appearance.use(theme)
        appearance.takeTheme(from: library)
        return appearance
    }

    /// The Diff panel takes its code colors from the terminal's, which are
    /// made for another background when only one of the two is light.
    @Test(arguments: [true, false]) func codeReadsOnPanelsUnlikeTheTerminal(isDark: Bool) throws {
        _ = NSApplication.shared
        for shipped in Theme.builtIns {
            var theme = shipped
            let half: WritableKeyPath<Theme, Theme.Colors> = isDark ? \.dark : \.light
            theme[keyPath: half].panelBackground = isDark ? shipped.light.background : shipped.dark.background
            let appearance = appearance(theme, isDark: isDark)
            let panel = appearance.colors.background(of: .panel)
            #expect(panel.isLight == isDark)
            let colors = CodeColors(appearance, on: .panel)
            for color in [colors.keyword, colors.typeName, colors.string, colors.number, colors.comment] {
                let rgb = try #require(NSColor(color).hex.flatMap(RGB.init(hex:)))
                #expect(rgb.contrast(with: panel) >= 3, "\(theme.name) \(rgb.hex)")
            }
        }
    }

    /// A theme's own colors stay as they are where they belong.
    @Test(arguments: [true, false]) func codeKeepsTheThemesColorsOnPanelsLikeTheTerminal(isDark: Bool) {
        for theme in Theme.builtIns {
            let appearance = appearance(theme, isDark: isDark)
            #expect(CodeColors(appearance, on: .panel) == CodeColors(appearance))
            #expect(NSColor(CodeColors(appearance, on: .panel).comment).hex == appearance.ansiHexes[8])
        }
    }
}
