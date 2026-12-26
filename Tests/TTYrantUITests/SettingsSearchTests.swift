import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct SettingsSearchTests {
    private func results(_ query: String, _ keybindings: Keybindings = KeybindingStore().keybindings) -> [SettingsResult] {
        SettingsIndex.results(for: query, in: SettingsIndex.settings(keybindings: keybindings, plugins: []))
    }

    private func titles(_ query: String, on section: SettingsSection) -> [String] {
        results(query).filter { $0.section == section && $0.target != .page }.map(\.title)
    }

    @Test func findsSettingsOnEveryPage() {
        #expect(titles("scrollback", on: .terminal) == ["Unlimited", "Lines to keep", "Save the history of open terminals"])
        #expect(titles("font", on: .git) == ["Font"])
        #expect(titles("FONT", on: .appearance).count == 5)
        #expect(titles("untracked", on: .git) == ["List untracked files"])
        #expect(titles("limit", on: .databases).count == 2)
        #expect(titles("failure", on: .appearance) == ["Failure"])
        #expect(titles("new tab", on: .keybindings).contains("New Tab"))
        #expect(results("no such thing").isEmpty && results("  ").isEmpty)
    }

    @Test func aPageIsFoundByItsNameWithoutAllThatIsOnIt() {
        #expect(results("general") == [.page(.general)])
        #expect(results("git font").contains(.page(.git)))
        #expect(titles("git font", on: .git) == ["Font"])
        #expect(titles("databases", on: .databases).isEmpty)
    }

    @Test func eachPageComesBeforeItsSettingsInTheOrderOfTheSidebar() {
        let found = results("a")
        let pages = found.filter { $0.target == .page }.map(\.section)
        #expect(pages == SettingsSection.allCases.filter(pages.contains))
        for (index, result) in found.enumerated() where result.target != .page {
            #expect(found[index - 1].section == result.section)
        }
        #expect(Set(found).count == found.count)
    }

    @Test func findsShortcutsByTheirKeysAndCustomOnes() throws {
        var keybindings = KeybindingStore().keybindings
        let keys = try #require(keybindings.chord(for: .newTab)).displayString
        #expect(results(keys, keybindings).contains { $0.target == .shortcuts(ActionID.newTab.title) })
        let chord = try #require(KeyChord("ctrl+opt+g"))
        keybindings.setSendText("git status\n", for: chord)
        let custom = try #require(results("git status", keybindings).last)
        #expect(custom.group == "Custom" && custom.target == .shortcuts(chord.displayString))
    }

    @Test func pickingShowsThePageAndWhatWasPicked() {
        let place = SettingsPlace()
        place.query = "x"
        #expect(place.section == .general)
        let shortcut = SettingsResult(section: .keybindings, title: "New Tab", target: .shortcuts("New Tab"))
        place.pick(shortcut)
        #expect(place.section == .keybindings && place.shortcutSearch == "New Tab" && place.picked == shortcut)
        // The page itself is all of it.
        place.pick(.page(.keybindings))
        #expect(place.shortcutSearch.isEmpty)
        place.pick(SettingsResult(section: .plugins, title: "Jira", target: .plugin("jira")))
        #expect(place.section == .plugins && place.plugin == "jira" && place.shortcutSearch.isEmpty)
        place.section = .git
        #expect(place.picked == nil && place.plugin == nil)
    }

    @Test func theArrowsStepThroughTheResultsAndStopAtEitherEnd() {
        let place = SettingsPlace()
        let found = results("scrollback").filter { $0.section == .terminal }
        place.step(1, in: found)
        #expect(place.picked == .page(.terminal) && place.section == .terminal)
        for _ in 0..<5 { place.step(1, in: found) }
        #expect(place.picked == found.last)
        for _ in 0..<5 { place.step(-1, in: found) }
        #expect(place.picked == found.first)
        place.query = "other"
        #expect(place.picked == nil)
    }

    /// A setting added to a page, or renamed there, has to be in the index too.
    @Test func theIndexHasTheNamesInThePagesCode() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TTYrantUI/Settings")
        let pages: [(String, SettingsSection)] = [
            ("GeneralPane", .general), ("AccountsPane", .accounts), ("ThemesPane", .appearance),
            ("AppearancePane", .terminal), ("GitPane", .git), ("AgentsPane", .agents), ("DatabasesPane", .databases),
        ]
        let control = #/(?:Toggle|Picker|LabeledContent|CountField|SettingRow|\brow)\(\s*(?:title: )?"([^"\\]+)"/#
        for (file, section) in pages {
            let code = try String(contentsOf: folder.appendingPathComponent("\(file).swift"), encoding: .utf8)
            let named = Set(code.matches(of: control).map { String($0.output.1) })
            let indexed = Set(SettingsIndex.fixed.filter { $0.section == section }.map(\.title))
            #expect(!named.isEmpty, "\(file)")
            #expect(named.subtracting(indexed).isEmpty, "\(file) has settings the search does not find")
            // Not drawn by one of those controls.
            let others: Set = ["Themes", "GitHub", "Use the GitHub CLI where TTYrant is not approved"]
            #expect(indexed.subtracting(named).subtracting(others).isEmpty, "The search finds settings \(file) does not have")
        }
    }
}
