import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// The app's colors on the Appearance page.
@MainActor
@Suite struct PartColorSettingsTests {
    private func store(themes: [String: String] = [:], isDark: Bool = true) throws -> (AppearanceStore, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let themesURL = folder.appendingPathComponent("themes")
        try FileManager.default.createDirectory(at: themesURL, withIntermediateDirectories: true)
        for (id, text) in themes { try Data(text.utf8).write(to: themesURL.appendingPathComponent("\(id).json")) }
        let store = AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { isDark })
        store.start()
        return (store, folder)
    }

    /// The group in a window that is never shown.
    private func host(
        _ store: AppearanceStore, _ group: String, _ half: WritableKeyPath<Theme, Theme.Colors> = \.dark, isOpen: Bool = true
    ) -> (NSView, NSWindow) {
        let host = NSHostingView(
            rootView: Form { PartGroup(store: store, group: group, half: half, isOpen: isOpen) }.formStyle(.grouped))
        host.frame = NSRect(x: 0, y: 0, width: 475, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (host, window)
    }

    private func wells(in view: NSView) -> [String: NSColorWell] {
        var found: [String: NSColorWell] = [:]
        if let well = view as? NSColorWell { found[well.toolTip ?? ""] = well }
        for child in view.subviews { found.merge(wells(in: child)) { first, _ in first } }
        return found
    }

    /// What a click in the color panel does.
    private func pick(_ hex: String?, in well: NSColorWell) {
        if let hex { well.color = NSColor(hex: hex)! }
        NSApp.sendAction(well.action!, to: well.target, from: well)
    }

    private func settle(_ view: NSView) async throws {
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
    }

    @Test func everyColorHasANameOfItsOwn() {
        #expect(Set(ThemePart.allCases.map(\.title)).count == ThemePart.allCases.count)
    }

    @Test func aFoldedGroupMakesNoWells() async throws {
        let (store, folder) = try store()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (view, window) = host(store, "agents", isOpen: false)
        defer { window.close() }
        try await settle(view)
        #expect(wells(in: view).isEmpty)
    }

    /// A well reports its color back as its panel opens. That must save
    /// nothing, also for the accent color and those with an opacity.
    @Test(arguments: [true, false]) func openingAPickerChangesNothing(isDark: Bool) async throws {
        let (store, folder) = try store(isDark: isDark)
        defer { try? FileManager.default.removeItem(at: folder) }
        var count = 0
        for group in ThemePart.groups {
            let (view, window) = host(store, group, isDark ? \.dark : \.light)
            defer { window.close() }
            try await settle(view)
            for well in wells(in: view).values {
                pick(nil, in: well)
                count += 1
            }
        }
        // And the three of an agent's usage.
        #expect(count == ThemePart.allCases.count + 3)
        #expect(store.appearance.theme == .standard)
    }

    /// The cursor of a theme that sets none shows a system color.
    @Test func openingAPickerWithNoColorChangesNothing() async throws {
        _ = NSApplication.shared
        var picked: [String] = []
        let view = NSHostingView(rootView: ColorWell(title: "Cursor", hex: nil) { picked.append($0) })
        view.frame = NSRect(x: 0, y: 0, width: 60, height: 40)
        view.layoutSubtreeIfNeeded()
        let well = try #require(wells(in: view)["Cursor"])
        pick(nil, in: well)
        #expect(picked.isEmpty)
        pick("#123456", in: well)
        #expect(picked == ["#123456"])
    }

    @Test func aPickIsSavedAndMovesWhatFollowsIt() async throws {
        let (store, folder) = try store()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = store.themesURL.appendingPathComponent("soft.json")
        let (window, agents) = (host(store, "window"), host(store, "agents"))
        defer {
            window.1.close()
            agents.1.close()
        }
        try await settle(window.0)
        try await settle(agents.0)
        pick("#123456", in: try #require(wells(in: window.0)["Failure"]))
        try await settle(agents.0)
        #expect(wells(in: agents.0)["Blocked"]?.color.hex == "#123456")
        #expect(store.appearance.theme.dark.parts == [.failure: "#123456"])
        #expect(store.appearance.theme.light == Theme.standard.light)
        store.flush()
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect((object?["dark"] as? [String: Any])?["window"] as? [String: String] == ["failure": "#123456"])

        store.duplicateTheme()
        #expect(store.appearance.theme.dark.parts == [.failure: "#123456"])
        store.use(try #require(store.library.theme("soft")))
        store.editTheme { $0.reset(.failure, in: \.dark) }
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(store.library.theme("soft-copy")?.dark.parts == [.failure: "#123456"])

        store.editTheme { $0.light.parts[.card] = "#eeeeee" }
        store.removeTheme("soft")
        #expect(store.appearance.theme == .standard)
    }

    @Test func aUsageColorChangesOnItsOwnAndGoesBack() async throws {
        let (store, folder) = try store()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (view, window) = host(store, "agents")
        defer { window.close() }
        try await settle(view)
        pick("#123456", in: try #require(wells(in: view)["Usage halfway"]))
        let original = Theme.standard.dark.usage
        let usage = store.appearance.theme.dark.usage
        #expect(usage.middle.hex == "#123456")
        #expect(usage.start == original.start && usage.full == original.full)
        #expect(store.appearance.theme.light == Theme.standard.light)

        store.editTheme { $0.dark.usage = $0.defaultUsage(in: \.dark) }
        #expect(store.appearance.theme.encoded() == nil)
        store.duplicateTheme()
        #expect(store.appearance.theme.defaultUsage(in: \.dark) == Appearance.defaultAgentUsageColors)
    }

    @Test func aThemeWhoseFileHasAMistakeCannotBeChanged() async throws {
        let (store, folder) = try store(themes: ["soft": ##"{"dark": {"agents": {"blocked": "red"}}}"##])
        defer { try? FileManager.default.removeItem(at: folder) }
        let (view, window) = host(store, "agents")
        defer { window.close() }
        try await settle(view)
        let wells = wells(in: view)
        #expect(wells.count == 9)
        #expect(wells.values.allSatisfy { !$0.isEnabled })
    }
}
