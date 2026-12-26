import AppKit
import Testing
import TTYrantKit
@testable import TTYrantUI

extension SharedThemeTests {
@MainActor
@Suite(.serialized) struct SurfaceColorsTests {
    /// The darkest and the lightest pixel the view draws, from 0, black, to 1.
    private func extremes(of view: NSView) throws -> (dark: Double, light: Double) {
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        var found = (dark: 1.0, light: 0.0)
        for x in 0..<image.pixelsWide {
            for y in 0..<image.pixelsHigh {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.99 else { continue }
                let level = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
                found = (min(found.dark, level), max(found.light, level))
            }
        }
        return found
    }

    /// The known limit from issue 488's first pull request: light gray text on
    /// a light terminal background, because the panels beside it are dark.
    @Test func aCenterPaneReadsOnItsOwnBackground() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        for (panels, center, isLight) in [("dark", "#f7f7f5", true), ("light", "#17191d", false)] {
            var appearance = Appearance()
            appearance.systemIsDark = panels == "dark"
            var theme = Theme.standard
            theme.dark.background = center
            theme.light.background = center
            appearance.use(theme)
            ChromeColors.shared.follow(appearance)
            #expect(ChromeColors.shared.isLight != isLight)

            let model = SubagentModel(
                saved: .init(
                    agentPane: "p", agentTitle: "repo",
                    subagent: Agent.Subagent(id: "a", type: "Explore", started: Date(timeIntervalSince1970: 10)),
                    sessionTranscript: nil), store: nil)
            defer { model.stop() }
            let pane = SubagentPane(model: model, appearance: appearance)
            #expect(pane.view.appearance?.name == (isLight ? .aqua : .darkAqua))

            // Never ordered in, so nothing shows on the screen.
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: isLight ? .darkAqua : .aqua)
            window.contentView = pane.view
            pane.view.layoutSubtreeIfNeeded()
            let drawn = try extremes(of: pane.view)
            if isLight {
                #expect(drawn.dark < 0.35, "\(drawn)")
            } else {
                #expect(drawn.light > 0.65, "\(drawn)")
            }
        }
    }

    @Test func textOnAFillReadsOnIt() {
        defer { ChromeColors.shared.follow(Appearance()) }
        #expect(NSColor.over(.accent) == .white)
        var theme = Theme.standard
        theme.dark.parts[.accent] = "#ffee88"
        theme.light.parts[.accent] = "#ffee88"
        var appearance = Appearance()
        appearance.use(theme)
        ChromeColors.shared.follow(appearance)
        #expect(NSColor.over(.accent) == .black)
        #expect(NSColor.part(.selectedRow).alphaComponent == 0.35)
    }
}
}
