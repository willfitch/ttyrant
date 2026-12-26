import AppKit
import Foundation
import Observation
import TTYrantKit

/// The keybindings, kept in step with their file in both directions.
@MainActor
@Observable
final class KeybindingStore {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ttyrant/keybindings.json")

    private(set) var keybindings = Keybindings()
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var file: WatchedFile?

    func start() {
        let file = WatchedFile(url: Self.fileURL, format: .keybindings) { [weak self] data in
            self?.set(Keybindings(userJSON: data))
        }
        self.file = file
        file.start()
    }

    func ensureFileExists() {
        file?.ensureExists(initial: Data("{\n}\n".utf8))
    }

    /// Changes the bindings and saves them.
    func edit(_ change: (inout Keybindings) -> Void) {
        var updated = keybindings
        change(&updated)
        guard updated != keybindings else { return }
        file?.write(updated.encoded())
        set(updated)
    }

    private func set(_ updated: Keybindings) {
        guard updated != keybindings else { return }
        keybindings = updated
        onChange?()
    }
}

/// The settings and the themes, kept in step with the config file and the
/// themes folder in both directions.
@MainActor
@Observable
final class AppearanceStore {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ttyrant/config.json")

    private(set) var appearance = Appearance()
    private(set) var library = ThemeLibrary()
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var file: WatchedFile?
    @ObservationIgnored private var folder: ThemeFolder?
    @ObservationIgnored private var systemWatch: NSKeyValueObservation?

    /// Whether the system is dark. A test says, whatever its Mac is set to.
    private let isDark: @MainActor () -> Bool

    init(fileURL: URL = AppearanceStore.fileURL, isDark: @escaping @MainActor () -> Bool = { AppearanceStore.systemIsDark }) {
        self.fileURL = fileURL
        self.isDark = isDark
    }

    /// Whether the system is in dark mode now. The windows' own appearance
    /// is set from the theme; the app's follows the system.
    /// Dark, as `Appearance` has it, before there is an application to
    /// ask, as in a test run.
    static var systemIsDark: Bool {
        guard let app = NSApp else { return true }
        return app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    var themesURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("themes") }

    /// What is wrong in the config file and in the themes' files.
    var problems: [String] {
        var problems = appearance.problems
        if library.theme(appearance.themeID) == nil, library.problems[appearance.themeID] == nil {
            problems.append("There is no theme named \"\(appearance.themeID)\"; using \(appearance.theme.name).")
        }
        return problems + library.problems.sorted { $0.key < $1.key }.map(\.value)
    }

    func start() {
        // The themes first: the config file names one of them.
        let folder = ThemeFolder(url: themesURL) { [weak self] library in self?.set(library) }
        self.folder = folder
        folder.start()
        let file = WatchedFile(url: fileURL, format: .config) { [weak self] data in
            self?.read(data)
        }
        self.file = file
        file.start()
        // Light and dark mode change at the user's word, or at sunset.
        systemWatch = NSApp?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.set(self.appearance)
            }
        }
    }

    /// Saves what was changed last, as the app quits.
    func flush() {
        folder?.flush()
        file?.flush()
    }

    func ensureFileExists() {
        file?.ensureExists(initial: appearance.encoded())
    }

    func edit(_ change: (inout Appearance) -> Void) {
        var updated = appearance
        change(&updated)
        guard updated != appearance else { return }
        updated.fileIsBroken = false
        file?.write(updated.encoded())
        set(updated)
    }

    func use(_ theme: Theme) {
        edit { $0.use(theme) }
    }

    /// Whether the theme in use can be changed: its file has no mistake in it.
    var canChangeTheme: Bool { library.canChange(appearance.theme.id) }

    /// Changes the theme in use, and keeps the change in that theme.
    func editTheme(_ change: (inout Theme) -> Void) {
        guard canChangeTheme else { return }
        var theme = appearance.theme
        change(&theme)
        guard theme != appearance.theme else { return }
        folder?.save(theme)
        var updated = library
        updated.set(theme)
        set(updated)
    }

    /// Adds a copy of the theme in use, and uses it.
    func duplicateTheme() { add(library.duplicate(of: appearance.theme)) }

    /// Adds a theme that starts as the standard one, and uses it.
    func newTheme() { add(library.newTheme()) }

    /// Adds themes from elsewhere, each under a name not taken yet, and uses the first.
    func importThemes(_ themes: [Theme]) {
        let added = themes.map { theme in
            let own = library.renamed(theme)
            add(own)
            return own
        }
        if let first = added.first { use(first) }
    }

    private func add(_ theme: Theme) {
        folder?.save(theme)
        var updated = library
        updated.set(theme)
        set(updated)
        use(theme)
    }

    /// Renames a theme of the user's own, in use or not. Its id stays.
    func renameTheme(_ id: String, to name: String) {
        guard library.canChange(id), var theme = library.theme(id), !theme.isBuiltIn, theme.name != name else { return }
        theme.name = name
        folder?.save(theme)
        var updated = library
        updated.set(theme)
        set(updated)
    }

    /// Deletes a theme of the user's own, or takes back every change to a
    /// built-in one. Deleting the one in use shows the standard one.
    func removeTheme(_ id: String) {
        folder?.remove(id)
        var updated = library
        updated.remove(id)
        if updated.theme(id) == nil, appearance.themeID == id { use(updated.theme(Theme.standard.id) ?? .standard) }
        set(updated)
    }

    private func read(_ data: Data?) {
        var updated = Appearance(json: data)
        updated.takeTheme(from: library)
        if updated.carriedOver != nil, library.canChange(updated.theme.id) {
            // Taken out of the config file only once it is safe in the theme's.
            let theme = updated.carryingOver(to: updated.theme)
            if folder?.saveNow(theme) ?? true {
                library.set(theme)
                updated.takeTheme(from: library)
                updated.dropCarriedOver()
                file?.write(updated.encoded())
            }
        }
        set(updated)
    }

    private func set(_ library: ThemeLibrary) {
        if library != self.library { self.library = library }
        set(appearance)
    }

    private func set(_ updated: Appearance) {
        var updated = updated
        updated.systemIsDark = isDark()
        updated.takeTheme(from: library)
        guard updated != appearance else { return }
        appearance = updated
        onChange?()
    }
}
