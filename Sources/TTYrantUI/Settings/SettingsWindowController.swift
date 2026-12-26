import AppKit
import SwiftUI
import TTYrantKit

enum SettingsSection: Hashable, CaseIterable, SidebarItem {
    case general
    case accounts
    case appearance
    case terminal
    case git
    case agents
    case databases
    case plugins
    case keybindings

    /// The section with this id, such as one a link names.
    static func named(_ id: String) -> SettingsSection? { allCases.first { $0.id == id } }

    var id: String { "\(self)" }

    var title: String {
        switch self {
        case .general: "General"
        case .accounts: "Accounts"
        case .appearance: "Appearance"
        case .terminal: "Terminal"
        case .git: "Git"
        case .agents: "Agents"
        case .databases: "Databases"
        case .plugins: "Plugins"
        case .keybindings: "Keyboard Shortcuts"
        }
    }

    var summary: String {
        switch self {
        case .general:
            "Updates, tabs, and settings for the app as a whole."
        case .accounts:
            "Sign in to the services TTYrant works with."
        case .appearance:
            "Choose a theme, change it, or make your own from a copy."
        case .terminal:
            "Choose how many lines terminals keep, and what selecting text does."
        case .git:
            "Choose what the Git panel lists and asks, and how it shows a diff."
        case .agents:
            "Choose what the Agents panel shows of each agent, and when to mark one due a /clear."
        case .databases:
            "Choose how query tabs use their connections and what the Connections panel lists."
        case .plugins:
            "Plugins add to TTYrant. Each runs as a program of its own, so one that fails takes nothing else with it."
        case .keybindings:
            "Choose the keys that run each action; an action can have several. Custom shortcuts type text into a terminal or an editor, or run a command. Changes apply as you make them."
        }
    }

    var icon: Icon {
        switch self {
        case .general: .settings
        case .accounts: .user
        case .appearance: .palette
        case .terminal: .terminalFilled
        case .git: .branch
        case .agents: .sparkleFilled
        case .databases: .databaseFilled
        case .plugins: .plug
        case .keybindings: .keyboardFilled
        }
    }

    var color: Color {
        switch self {
        case .general: .gray
        case .accounts: .blue
        case .appearance: .purple
        case .terminal: .blue
        case .git: .orange
        case .agents: .teal
        case .databases: .green
        case .plugins: .pink
        case .keybindings: .gray
        }
    }
}

/// Where the name in a page's header card is, from the top of the window.
/// Far above the window when there is no header on screen.
private struct HeaderTitleKey: PreferenceKey {
    static let defaultValue = -CGFloat.infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The card at the top of a section: its icon, name and what it is for.
private struct SettingsHeader: View {
    let section: SettingsSection

    var body: some View {
        Section {
            VStack(spacing: 6) {
                SidebarTile(icon: section.icon, color: section.color, size: 52)
                Text(section.title)
                    .font(.title2.bold())
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: HeaderTitleKey.self, value: geometry.frame(in: .global).minY)
                        }
                    }
                Text(section.summary)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }
}

/// One section's page, laid out the way System Settings does it: the rows
/// scroll under the title bar, which has no background at all, and the
/// section's name appears there as the name in the header card scrolls away.
struct SettingsPage<Content: View>: View {
    let section: SettingsSection
    @ViewBuilder var content: Content

    @State private var headerTitleTop = HeaderTitleKey.defaultValue

    private var showsTitle: Bool { headerTitleTop < SettingsView.titleBarHeight - 12 }

    var body: some View {
        Form {
            SettingsHeader(section: section)
            content
        }
        .formStyle(.grouped)
        // The window's own background shows, so the page and the title bar are one color.
        .scrollContentBackground(.hidden)
        // The first card starts where the title bar ends.
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: SettingsView.titleBarHeight - SettingsView.formTopPadding)
        }
        // Rows fade out as they pass under the title bar, so the name stays readable.
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.1), .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: SettingsView.titleBarHeight)
                Color.black
            }
        }
        .onPreferenceChange(HeaderTitleKey.self) { [$headerTitleTop] top in
            $headerTitleTop.wrappedValue = top
        }
        .overlay(alignment: .topLeading) {
            Text(section.title)
                .font(.system(size: 15, weight: .semibold))
                .padding(.leading, 20)
                .frame(height: SettingsView.titleBarHeight)
                .opacity(showsTitle ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: showsTitle)
                .allowsHitTesting(false)
        }
    }
}

/// The floating panel on the left: a search field, and the sections or what
/// the search found.
private struct SettingsSidebar: View {
    @Bindable var place: SettingsPlace
    let keybindings: KeybindingStore
    let plugins: PluginStore
    /// The list of sections comes back when the search is cleared, and must
    /// not take the keyboard from the field then.
    @State private var hasSearched = false

    var body: some View {
        let results = place.isSearching
            ? SettingsIndex.results(
                for: place.query,
                in: SettingsIndex.settings(keybindings: keybindings.keybindings, plugins: plugins.entries))
            : []
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                IconView(.search).foregroundStyle(.secondary)
                TextField("Search", text: $place.query)
                    .textFieldStyle(.plain)
                    .onSubmit { if place.picked == nil, let first = results.first { place.pick(first) } }
                    .onKeyPress(.upArrow) { step(-1, in: results) }
                    .onKeyPress(.downArrow) { step(1, in: results) }
                    .onKeyPress(.escape) {
                        guard !place.query.isEmpty else { return .ignored }
                        place.query = ""
                        return .handled
                    }
                if !place.query.isEmpty {
                    Button {
                        place.query = ""
                    } label: {
                        IconView(.dismissCircleFilled).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear the search")
                    .accessibilityLabel("Clear the search")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.bottom, 10)

            if place.isSearching {
                SettingsResultList(results: results, picked: place.picked, pick: place.pick)
            } else {
                SidebarList(items: SettingsSection.allCases, selection: $place.section, takesFocus: !hasSearched)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        // The traffic lights have the top of the panel.
        .padding(.top, SettingsView.titleBarHeight)
        .padding(.bottom, 10)
        .sidebarPanel(width: SettingsView.sidebarWidth)
        .onChange(of: place.query) { hasSearched = true }
    }

    private func step(_ offset: Int, in results: [SettingsResult]) -> KeyPress.Result {
        guard !results.isEmpty else { return .ignored }
        place.step(offset, in: results)
        return .handled
    }
}

struct SettingsView: View {
    /// The traffic lights are centered in this much of the window's top.
    static var titleBarHeight: CGFloat { 52 }
    /// What a grouped form leaves above its first section.
    static var formTopPadding: CGFloat { 20 }
    static var sidebarWidth: CGFloat { 220 }
    static var detailWidth: CGFloat { 665 }

    let keybindings: KeybindingStore
    let appearance: AppearanceStore
    let accounts: AccountStore
    let agents: AgentStore
    let plugins: PluginStore
    let openFile: (URL) -> Void
    let newShortcut: () -> Void
    /// How many lines the open terminals would drop if each kept this many.
    let scrollbackOver: (Int) -> Int

    @Bindable var place: SettingsPlace

    private var section: SettingsSection {
        get { place.section }
        nonmutating set { place.section = newValue }
    }

    var body: some View {
        // Fixed columns in a plain stack: a split view would add a divider
        // to drag and its own ideas about the title bar.
        HStack(spacing: 0) {
            SettingsSidebar(place: place, keybindings: keybindings, plugins: plugins)
            Group {
                switch section {
                case .general: GeneralPane(store: appearance)
                case .accounts: AccountsPane(store: accounts, agents: agents, appearance: appearance, plugins: plugins)
                case .appearance: AppearancePane(store: appearance, openFile: openFile)
                case .terminal:
                    TerminalSettingsPane(store: appearance, openFile: openFile, linesOver: scrollbackOver)
                case .git: GitPane(store: appearance, openFile: openFile)
                case .agents: AgentsPane(store: appearance, openFile: openFile)
                case .databases: DatabasesPane(store: appearance, openFile: openFile)
                case .plugins:
                    PluginsPane(
                        store: plugins, accounts: accounts, agents: agents, showAccounts: { section = .accounts },
                        openFile: openFile, chosen: $place.plugin)
                case .keybindings:
                    KeybindingsPane(
                        store: keybindings, openFile: openFile, newShortcut: newShortcut, search: $place.shortcutSearch)
                        // Another pick starts without the filters left from before, which could hide it.
                        .id(place.shortcutPicks)
                }
            }
            .frame(width: Self.detailWidth)
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// Which page Settings is on, and what is searched for.
@MainActor
@Observable
final class SettingsPlace {
    var section = SettingsSection.general {
        didSet {
            guard section != oldValue else { return }
            picked = nil
            plugin = nil
            shortcutSearch = ""
        }
    }
    var query = "" {
        didSet { if query != oldValue { picked = nil } }
    }
    var isSearching: Bool { !query.allSatisfy(\.isWhitespace) }

    /// The result on show, until another page or search is.
    private(set) var picked: SettingsResult?
    /// The plugin chosen on the Plugins page.
    var plugin: String?
    /// What the Keyboard Shortcuts page is narrowed to.
    var shortcutSearch = ""
    private(set) var shortcutPicks = 0

    func pick(_ result: SettingsResult) {
        section = result.section
        picked = result
        switch result.target {
        case .page: shortcutSearch = ""
        case .setting: break
        case .plugin(let id): plugin = id
        case .shortcuts(let text):
            shortcutSearch = text
            shortcutPicks += 1
        }
    }

    /// Picks the result `offset` places from the one on show; the first when none is.
    func step(_ offset: Int, in results: [SettingsResult]) {
        guard !results.isEmpty else { return }
        guard let index = picked.flatMap(results.firstIndex(of:)) else { return pick(results[0]) }
        let next = results[min(max(index + offset, 0), results.count - 1)]
        if next != picked { pick(next) }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let place = SettingsPlace()

    init(
        keybindings: KeybindingStore, appearance: AppearanceStore, accounts: AccountStore, agents: AgentStore,
        plugins: PluginStore, openFile: @escaping (URL) -> Void, newShortcut: @escaping () -> Void,
        scrollbackOver: @escaping (Int) -> Int
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsView.sidebarWidth + SettingsView.detailWidth, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        let host = NSHostingController(
            rootView: SettingsView(
                keybindings: keybindings, appearance: appearance, accounts: accounts, agents: agents, plugins: plugins,
                openFile: openFile, newShortcut: newShortcut, scrollbackOver: scrollbackOver, place: place))
        window.contentViewController = host
        window.title = "Settings"
        window.titleVisibility = .hidden
        // An empty toolbar gives the tall title bar of System Settings, and
        // a transparent one lets the page scroll under it.
        window.toolbar = NSToolbar(identifier: "settings")
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // One width, like System Settings; only the height changes.
        let width = SettingsView.sidebarWidth + SettingsView.detailWidth
        window.contentMinSize = NSSize(width: width, height: 420)
        window.contentMaxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        window.setContentSize(NSSize(width: width, height: 620))
        window.center()
        window.setFrameAutosaveName("Settings")
        // The saved frame can have the width of an earlier version.
        window.setContentSize(NSSize(width: width, height: window.contentRect(forFrameRect: window.frame).height))
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows the page with this id. False when there is none.
    func show(page id: String) -> Bool {
        guard let section = SettingsSection.named(id) else { return false }
        place.query = ""
        place.section = section
        show()
        return true
    }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.titleVisibility = .hidden
    }

    /// Ends editing in whatever field has focus, so a value typed and not
    /// yet entered is taken rather than lost with the window.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.makeFirstResponder(nil)
        return true
    }

    func windowDidResignKey(_ notification: Notification) {
        // A sheet on this window records for itself.
        if window?.attachedSheet == nil { ChordRecorder.shared.cancel() }
    }
}
