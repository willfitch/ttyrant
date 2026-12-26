import Foundation
import Testing
@testable import TTYrantKit

private func json(_ text: String) -> Data { Data(text.utf8) }
private let sixteen = "[" + Array(repeating: ##""#abcdef""##, count: 16).joined(separator: ",") + "]"

@Suite struct ThemeTests {
    @Test func everyBuiltInThemeIsWholeInBothHalves() {
        #expect(Set(Theme.builtIns.map(\.id)).count == Theme.builtIns.count)
        #expect(Set(Theme.builtIns.map(\.name)).count == Theme.builtIns.count)
        for theme in Theme.builtIns {
            for half in [theme.dark, theme.light] {
                let colors = [half.foreground, half.background, half.panelBackground, half.appBorder] + half.palette
                    + [half.cursor, half.selection].compactMap(\.self)
                #expect(half.palette.count == 16, "\(theme.id)")
                // Written as a file would write them, so equal colors compare equal.
                #expect(colors.allSatisfy { RGB(hex: $0)?.hex == $0 }, "\(theme.id)")
            }
            #expect(RGB(hex: theme.dark.background)?.isLight == false, "\(theme.id)")
            #expect(RGB(hex: theme.light.background)?.isLight == true, "\(theme.id)")
            #expect(theme.encoded() == nil, "\(theme.id)")
        }
    }

    /// The panels take the terminal's background and the frame the shade it had.
    @Test func aThemeWithoutWindowColorsLooksAsItDid() {
        #expect(Theme.standard.dark.panelBackground == "#17191d")
        #expect(Theme.standard.dark.appBorder == "#35373a")
    }

    @Test func aBuiltInThemesFileHoldsOnlyWhatWasChanged() throws {
        var nord = try #require(Theme.builtIn("nord"))
        nord.dark.background = "#000000"
        let data = try #require(nord.encoded())
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["dark"])
        #expect(object["dark"] as? [String: String] == ["background": "#000000"])

        let library = ThemeLibrary(files: ["nord": data])
        #expect(library.problems.isEmpty)
        #expect(library.theme("nord") == nord)
        #expect(library.theme("nord")?.isEdited == true)
        #expect(library.themes.filter { $0.id != "nord" } == Theme.builtIns.filter { $0.id != "nord" })
    }

    @Test func theBorderThePanelsAndTheTerminalChangeApart() throws {
        let paths: [WritableKeyPath<Theme.Colors, String>] = [\.appBorder, \.panelBackground, \.background]
        for id in ["nord", "mine"] {
            let start = try #require(Theme.builtIn("nord")).copy(id: id, name: "Nord")
            for path in paths {
                var theme = start
                theme.dark[keyPath: path] = "#123456"
                let data = try #require(theme.encoded())
                let read = try #require(ThemeLibrary(files: [id: data]).theme(id))
                #expect(read.dark[keyPath: path] == "#123456")
                for other in paths where other != path {
                    #expect(read.dark[keyPath: other] == start.dark[keyPath: other])
                }
                #expect(read.light == start.light)
            }
        }
    }

    @Test func everythingAThemeSetsIsKeptInItsFile() throws {
        for id in ["dracula", "mine"] {
            var theme = Theme.builtIn("dracula")!.copy(id: id, name: id == "mine" ? "Mine" : "Dracula")
            theme.light.cursor = "#ff9f0a"
            theme.dark.palette.reverse()
            theme.light.usage.middle = RGB(red: 1, green: 2, blue: 3)
            theme.backgroundOpacity = 0.65
            theme.backgroundBlur = true
            theme.font = Theme.Font(family: "Menlo", size: 15, bold: true)
            theme.cursorShape = .bar
            theme.cursorBlinks = false
            #expect(ThemeLibrary(files: [id: try #require(theme.encoded())]).theme(id) == theme)
        }
    }

    @Test func aDuplicateHasTheChangesAndIsOnItsOwn() throws {
        var library = ThemeLibrary()
        var nord = try #require(library.theme("nord"))
        nord.dark.foreground = "#ffffff"
        library.set(nord)
        var copy = library.duplicate(of: nord)
        #expect(copy.name == "Nord Copy" && copy.id == "nord-copy")
        #expect(copy.dark == nord.dark)
        library.set(copy)
        #expect(library.duplicate(of: nord).id == "nord-copy-2")

        copy.dark.foreground = "#eeeeee"
        library.set(copy)
        #expect(library.theme("nord") == nord)
        library.remove("nord")
        #expect(library.theme("nord") == Theme.builtIn("nord"))
        #expect(library.theme("nord-copy") == copy)
        library.remove("nord-copy")
        #expect(library == ThemeLibrary())
    }

    @Test func anExportedThemeIsWholeAndImportsBesideTheOneItCameFrom() throws {
        var nord = try #require(Theme.builtIn("nord"))
        nord.dark.appBorder = "#5e3a3a"
        nord.font = Theme.Font(family: "Menlo", size: 14)
        for theme in [nord, .standard] {
            let library = ThemeLibrary()
            let read = try library.theme(importing: theme.exported(), from: "file")
            #expect(read.name == "\(theme.name) 2" && !read.isBuiltIn)
            #expect(read == theme.copy(id: read.id, name: read.name))
        }
    }

    @Test func aFileThatIsNoThemeIsNotImported() {
        let library = ThemeLibrary()
        for bad in ["", "[]", "{}", ##"{"dark": {"background": "#000000"}}"##, #"{"version": 99}"#, #"{"version": "x"}"#] {
            #expect(throws: ThemeImportProblem.self, "\(bad)") { try library.theme(importing: json(bad), from: "file") }
        }
        let half = ##"{"foreground": "#ffffff", "background": "#101010", "ansi": \##(sixteen)}"##
        let unnamed = json(#"{"dark": \#(half), "light": \#(half)}"#)
        #expect((try? library.theme(importing: unnamed, from: "sea"))?.name == "sea")
    }

    @Test func aThemeOfTheUsersOwnNeedsWholeHalves() {
        let half = ##"{"foreground": "#FFFFFF", "background": "#101010", "ansi": \##(sixteen)}"##
        let whole = ThemeLibrary(files: ["sea": json(#"{"name": "Sea", "dark": \#(half), "light": \#(half)}"#)])
        #expect(whole.problems.isEmpty)
        #expect(whole.themes.last?.name == "Sea")
        #expect(whole.theme("sea")?.dark.foreground == "#ffffff")
        #expect(whole.theme("sea")?.dark.panelBackground == "#101010")

        for bad in [
            #"{"name": "Sea"}"#, #"{"dark": \#(half), "light": {}}"#, #"{"dark": \#(half), "light": 1}"#, "[]", "{",
            ##"{"dark": {"usageColors": ["#000000"], \##(half.dropFirst()), "light": \##(half)}"##,
            ##"{"dark": \##(half), "light": {"foreground": "teal", "background": "#ffffff", "ansi": \##(sixteen)}}"##,
            ##"{"dark": \##(half), "light": {"foreground": "#000000", "background": "#ffffff", "ansi": ["#000000"]}}"##,
        ] {
            let library = ThemeLibrary(files: ["sea": json(bad)])
            #expect(library.theme("sea") == nil, "\(bad)")
            #expect(library.problems["sea"]?.hasPrefix("sea.json") == true, "\(bad)")
            #expect(!library.canChange("sea"))
            // A slip in a file that was good leaves the theme as it was.
            #expect(ThemeLibrary(files: ["sea": json(bad)], previous: whole).theme("sea") == whole.theme("sea"))
        }
        #expect(ThemeLibrary(files: [:], previous: whole).theme("sea") == nil)
    }

    @Test(arguments: ["dark", "light"])
    func aThemeWithOneHalfLooksTheSameInBothModes(name: String) throws {
        let file = json(##"{"name": "Sea", "\##(name)": {"foreground": "#ffffff", "background": "#101010", "ansi": \##(sixteen)}}"##)
        var theme = try #require(ThemeLibrary(files: ["sea": file]).theme("sea"))
        #expect(theme.onlyHalf?.rawValue == name)
        // A change made in either mode is a change to its only colors.
        theme.dark.foreground = "#eeeeee"
        theme.light.background = "#202020"
        #expect(theme.dark == theme.light && theme.dark.foreground == "#eeeeee" && theme.dark.background == "#202020")

        let data = try #require(theme.encoded())
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["name", name])
        #expect(ThemeLibrary(files: ["sea": data]).theme("sea") == theme)

        let only = theme.dark
        theme.addMissingHalf()
        #expect(theme.onlyHalf == nil)
        #expect(theme.dark == (name == "dark" ? only : Theme.standard.dark))
        #expect(theme.light == (name == "light" ? only : Theme.standard.light))
        #expect(ThemeLibrary(files: ["sea": try #require(theme.encoded())]).theme("sea") == theme)
    }

    @Test func theSystemPicksTheHalf() {
        var appearance = Appearance()
        #expect(appearance.colors == Theme.standard.dark)
        appearance.systemIsDark = false
        #expect(appearance.colors == Theme.standard.light)
    }

    @Test func aNewThemeStartsAsTheStandardOneAsShipped() {
        var library = ThemeLibrary()
        var soft = Theme.standard
        soft.dark.foreground = "#ffffff"
        library.set(soft)
        let first = library.newTheme()
        #expect(first.name == "New Theme" && first.dark == Theme.standard.dark && !first.isBuiltIn)
        library.set(first)
        #expect(library.newTheme().name == "New Theme 2")
    }

    @Test func aThemeThatIsGoneShowsTheStandardOneAndKeepsItsName() {
        let appearance = Appearance(json: json(#"{"colors": {"theme": "sea"}}"#))
        #expect(appearance.theme == .standard)
        #expect(Appearance(json: appearance.encoded()).themeID == "sea")
    }

    @Test func theConfigFilesFontIsForThemesThatNameNone() throws {
        var appearance = Appearance(json: json(#"{"font": {"family": "Menlo", "size": 14}}"#))
        #expect(appearance.terminalFont == Theme.Font(family: "Menlo", size: 14))
        appearance.use(try #require(Theme.builtIn("nord")))
        #expect(appearance.terminalFont.family == "Menlo")
        var theme = appearance.theme
        theme.font = Theme.Font(family: "Monaco", size: 11)
        appearance.use(theme)
        #expect(appearance.terminalFont.family == "Monaco")
        appearance.use(.standard)
        #expect(appearance.terminalFont.family == "Menlo")
    }

    @Test func aSelectionWithoutAColorIsAShadeOfTheBackground() {
        var appearance = Appearance()
        #expect(appearance.selectionHex == "#515356")
        appearance.systemIsDark = false
        #expect(appearance.selectionHex == "#cbcbc9")
    }
}

/// Version 1 files, frozen: they must go on reading as they looked.
@Suite struct ConfigVersion1Tests {
    private func upgraded(_ text: String) -> (appearance: Appearance, theme: Theme) {
        let read = FileFormat.config.read(json(text))
        #expect(read.status == .upgraded(from: 1))
        var appearance = Appearance(json: read.body)
        #expect(appearance.problems.isEmpty)
        // It is not lost if the app quits before it is in the theme's file.
        #expect(Appearance(json: appearance.encoded()) == appearance)
        let theme = appearance.carryingOver(to: appearance.theme)
        appearance.use(theme)
        return (appearance, theme)
    }

    @Test func theUsersOwnColorsBecomeChangesToTheTheme() {
        let (appearance, theme) = upgraded(##"""
            {"colors": {"theme": "gruvbox-dark", "foreground": "#ffffff", "background": "#212734", "cursor": "#ff9f0a",
             "selection": "#334455", "backgroundOpacity": 0.8, "backgroundBlur": true, "ansi": \##(sixteen)},
             "cursor": {"shape": "bar", "blink": false}, "font": {"family": "Menlo", "size": 14, "bold": true},
             "scrollback": {"lines": 9000}}
            """##)
        #expect(theme.id == "gruvbox" && theme.isEdited)
        #expect(appearance.textHex == "#ffffff")
        #expect(appearance.backgroundHex == "#212734")
        #expect(appearance.cursorHex == "#ff9f0a")
        #expect(appearance.selectionHex == "#334455")
        #expect(appearance.ansiHexes == Array(repeating: "#abcdef", count: 16))
        #expect(appearance.colors.panelBackground == "#282828")
        #expect(theme.backgroundOpacity == 0.8 && theme.backgroundBlur)
        #expect(theme.cursorShape == .bar && !theme.cursorBlinks)
        #expect(theme.light == Theme.builtIn("gruvbox")?.light)
        #expect(appearance.terminalFont == Theme.Font(family: "Menlo", size: 14, bold: true))
        #expect(appearance.scrollbackLines == 9000)
    }

    @Test func theAgentsUsageColorsMoveToBothHalves() {
        var (appearance, theme) = upgraded(
            ##"{"agents": {"usageColors": ["#000000", "#FFFFFF", "#ff0000"], "usageBar": false}}"##)
        let colors = UsageColors(
            start: RGB(red: 0, green: 0, blue: 0), middle: RGB(red: 255, green: 255, blue: 255), full: RGB(red: 255, green: 0, blue: 0))
        #expect(theme.dark.usage == colors && theme.light.usage == colors)
        #expect(appearance.agentUsageColors == colors)
        #expect(!appearance.agentUsageBar)
        appearance.use(Theme.builtIn("nord")!)
        #expect(appearance.agentUsageColors == Appearance.defaultAgentUsageColors)
    }

    @Test func eachOldThemeIsAHalfOfANewOne() {
        for (old, id, background) in [
            ("soft", "soft", "#17191d"), ("classic", "classic", "#15191f"), ("catppuccin-mocha", "catppuccin", "#1e1e2e"),
            ("dracula", "dracula", "#282a36"), ("gruvbox-dark", "gruvbox", "#282828"), ("nord", "nord", "#2e3440"),
            ("solarized-dark", "solarized", "#002b36"), ("tokyo-night", "tokyo-night", "#1a1b26"),
            ("soft-light", "soft", "#f7f7f5"), ("classic-light", "classic", "#ffffff"), ("solarized-light", "solarized", "#fdf6e3"),
        ] {
            var (appearance, theme) = upgraded(#"{"colors": {"theme": "\#(old)"}}"#)
            appearance.systemIsDark = !old.hasSuffix("light")
            #expect(theme.id == id && !theme.isEdited, "\(old)")
            #expect(appearance.backgroundHex == background, "\(old)")
        }
    }

    @Test func aLightThemePickedApartBecomesTheLightHalf() {
        var (appearance, theme) = upgraded(
            #"{"colors": {"theme": "nord", "lightTheme": "solarized-light", "matchSystem": true}}"#)
        #expect(appearance.backgroundHex == "#2e3440")
        appearance.systemIsDark = false
        #expect(appearance.colors == Theme.builtIn("solarized")?.light)
        #expect(theme.id == "nord")

        // The one of the same pair, and one that was not in use, change nothing.
        (_, theme) = upgraded(#"{"colors": {"theme": "solarized-dark", "lightTheme": "solarized-light", "matchSystem": true}}"#)
        #expect(!theme.isEdited)
        (_, theme) = upgraded(#"{"colors": {"theme": "nord", "lightTheme": "solarized-light"}}"#)
        #expect(!theme.isEdited)
    }

    @Test func aFileWithNoLookOfItsOwnStaysBare() {
        let read = FileFormat.config.read(json(#"{"font": {"size": 14}}"#))
        let object = read.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        #expect(object.map { Set($0.keys) } == ["font"])
    }
}
