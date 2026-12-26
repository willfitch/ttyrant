import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ThemePartTests {
    private let soft = Theme.standard

    @Test func everyPartIsInAGroupUnderAKeyOfItsOwn() {
        for part in ThemePart.allCases {
            #expect(ThemePart.groups.contains(part.group), "\(part)")
            #expect(!part.key.isEmpty, "\(part)")
            // A color set for the panels only says so in its name.
            if part.group == "window" { #expect(!part.isOfItsBackground || part == .tabBar, "\(part)") }
            if part.group == "panels" { #expect(part.isOfItsBackground, "\(part)") }
        }
    }

    @Test func aThemeThatSetsNoPartsLooksAsItDid() throws {
        let dark = soft.dark
        let shades = ChromeShades(background: try #require(RGB(hex: dark.panelBackground)))
        #expect(dark.color(of: .tabBar) == PartColor(rgb: shades.bar))
        #expect(dark.color(of: .rowHover) == PartColor(rgb: shades.tab))
        #expect(dark.color(of: .selectedRow) == PartColor(rgb: nil, opacity: 0.35))
        #expect(dark.color(of: .activeAgent) == PartColor(rgb: nil, opacity: 0.35))
        #expect(dark.color(of: .keyboardOutline) == PartColor(rgb: nil))
        #expect(dark.color(of: .blocked).rgb?.hex == "#ed5c57")
        #expect(dark.color(of: .done).rgb?.hex == "#6bc77a")
        #expect(dark.color(of: .unread).rgb?.hex == "#f2ad42")
        // Hues made for a dark background are darker on a light one.
        #expect(soft.light.color(of: .unread).rgb?.hex == "#966b29")
    }

    /// Each part set alone changes itself and the parts that follow it, and
    /// nothing else in either half.
    @Test func aPartChangesOnlyItselfAndWhatFollowsIt() {
        let followers: [ThemePart: Set<ThemePart>] = [
            .accent: [.selectedRow, .activeAgent, .keyboardOutline], .selectedRow: [.activeAgent],
            .success: [.done], .failure: [.blocked], .warning: [.unread],
            .card: [.turn, .turnHover, .runningTurn], .turn: [.turnHover, .runningTurn],
        ]
        for part in ThemePart.allCases {
            var theme = soft
            theme.dark.parts[part] = "#123456"
            #expect(theme.dark.color(of: part) == PartColor(rgb: RGB(hex: "#123456")))
            let changed = Set(ThemePart.allCases.filter { theme.dark.color(of: $0) != soft.dark.color(of: $0) })
            #expect(changed == (followers[part] ?? []).union([part]), "\(part)")
            #expect(theme.light == soft.light)
        }
    }

    @Test func partsAreKeptInTheFileAndTheRestAreLeftOut() throws {
        for id in ["soft", "mine"] {
            var theme = soft.copy(id: id, name: id == "mine" ? "Mine" : "Soft")
            theme.dark.parts = [.blocked: "#ff5555", .turnHover: "#202020"]
            theme.light.parts = [.accent: "#123456", .text: "#101010"]
            let data = try #require(theme.encoded())
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let dark = try #require(object["dark"] as? [String: Any])
            #expect(dark["agents"] as? [String: String] == ["blocked": "#ff5555"])
            #expect(dark["turns"] as? [String: String] == ["cardHover": "#202020"])
            #expect(dark["window"] == nil)
            let light = try #require(object["light"] as? [String: Any])
            #expect(light["window"] as? [String: String] == ["accent": "#123456"])
            #expect(light["panels"] as? [String: String] == ["text": "#101010"])
            #expect(ThemeLibrary(files: [id: data]).theme(id) == theme)
        }
    }

    /// Taking a color back leaves its key out of the file, and the file out of
    /// the folder when it was the only change to a built-in theme.
    @Test func aPartTakenBackFollowsItsDefaultAgain() throws {
        for part in ThemePart.allCases {
            var theme = soft
            theme.dark.parts[part] = "#123456"
            #expect(theme.isSet(part, in: \.dark))
            #expect(!theme.isSet(part, in: \.light))
            theme.reset(part, in: \.dark)
            #expect(!theme.isSet(part, in: \.dark))
            #expect(theme == soft)
            #expect(theme.encoded() == nil)
        }
        var own = soft.copy(id: "mine", name: "Mine")
        own.light.parts = [.blocked: "#ff5555", .done: "#55ff55"]
        own.reset(.blocked, in: \.light)
        let data = try #require(own.encoded())
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((object["light"] as? [String: Any])?["agents"] as? [String: String] == ["done": "#55ff55"])
    }

    /// Settings says what a part follows; it must be what really moves it.
    @Test func aPartsSourceIsWhatItFollows() {
        for part in ThemePart.allCases {
            var theme = soft
            switch part.source {
            case .same(let other):
                theme.dark.parts[other] = "#123456"
                #expect(theme.dark.color(of: part) == theme.dark.color(of: other), "\(part)")
            case .shade(let other):
                theme.dark.parts[other] = "#123456"
                #expect(theme.dark.color(of: part) != soft.dark.color(of: part), "\(part)")
                #expect(theme.dark.color(of: part) != theme.dark.color(of: other), "\(part)")
            case .systemAccent: #expect(theme.dark.color(of: part) == PartColor(rgb: nil))
            case nil: #expect(theme.dark.color(of: part).rgb != nil, "\(part)")
            }
        }
    }

    @Test func aSeeThroughColorIsShownAsItLooks() {
        let (black, white) = (RGB(red: 0, green: 0, blue: 0), RGB(red: 255, green: 255, blue: 255))
        #expect(PartColor(rgb: white, opacity: 0.2).solid(on: black, accent: white).hex == "#333333")
        #expect(PartColor(rgb: nil, opacity: 0.2).solid(on: white, accent: black).hex == "#cccccc")
        #expect(PartColor(rgb: nil).solid(on: black, accent: white) == white)
    }

    @Test func aPartWithAMistakeIsNamed() {
        let bad = Data(##"{"dark": {"agents": {"blocked": "red"}, "turns": 3}}"##.utf8)
        let problem = ThemeLibrary(files: ["soft": bad]).problems["soft"]
        #expect(problem?.contains("dark.agents.blocked must be a color") == true)
        #expect(problem?.contains("dark.turns must be an object") == true)
    }

    /// A light terminal on a dark theme gets dark grays there, and the panels keep theirs.
    @Test func eachBackgroundPicksItsOwnGrays() throws {
        for theme in Theme.builtIns {
            for (half, other) in [(theme.dark, theme.light), (theme.light, theme.dark)] {
                var mixed = half
                mixed.background = other.background
                // Set for the panels, so not for the terminals' background.
                mixed.parts[.text] = half.background
                #expect(mixed.color(of: .text).rgb?.hex == half.background)
                for surface in [ThemeSurface.center, .border] {
                    let background = mixed.background(of: surface)
                    for part in [ThemePart.text, .secondaryText] {
                        let rgb = try #require(mixed.color(of: part, on: surface).rgb)
                        #expect(rgb.contrast(with: background) >= 3, "\(theme.id) \(part) \(surface)")
                    }
                    for part in ThemePart.allCases where part.isMark {
                        guard let rgb = mixed.color(of: part, on: surface).rgb else { continue }
                        #expect(rgb.contrast(with: background) >= 3, "\(theme.id) \(part) \(surface)")
                    }
                }
            }
        }
    }

    @Test func aColorThatReadsOnTheTerminalIsLeftAsSet() {
        var colors = soft.dark
        colors.parts[.added] = "#00ff00"
        #expect(colors.color(of: .added, on: .center).rgb?.hex == "#00ff00")
        colors.background = "#ffffff"
        #expect(colors.color(of: .added, on: .center).rgb?.hex != "#00ff00")
        #expect(colors.color(of: .added).rgb?.hex == "#00ff00")
    }
}
