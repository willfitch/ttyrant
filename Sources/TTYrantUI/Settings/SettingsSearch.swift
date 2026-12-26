import PluginHost
import SwiftUI
import TTYrantKit

/// Something the search field of Settings finds: a page, or a setting on one.
struct SettingsResult: Identifiable, Hashable {
    /// What picking it shows, besides its page.
    enum Target: Hashable {
        case page
        case setting
        case plugin(String)
        /// The keyboard shortcuts that match this text.
        case shortcuts(String)
    }

    let section: SettingsSection
    let title: String
    /// The part of the page it is in.
    var group = ""
    /// What else finds it, such as the keys of a shortcut.
    var keywords = ""
    var target = Target.setting

    var id: Self { self }

    static func page(_ section: SettingsSection) -> Self {
        Self(section: section, title: section.title, target: .page)
    }

    /// Whether each word is in its name, its group or its page's name, and
    /// not all of them only in the last: that finds the page, not all on it.
    fileprivate func matches(_ words: [String]) -> Bool {
        let own = [title, group, keywords].joined(separator: "\n")
        let isOwn = words.map(own.localizedStandardContains)
        return isOwn.contains(true)
            && zip(words, isOwn).allSatisfy { $1 || section.title.localizedStandardContains($0) }
    }
}

/// Every setting there is to find. `SettingsSearchTests` holds the names here
/// to those in the pages' own code.
@MainActor
enum SettingsIndex {
    /// The pages with a match, each followed by its settings that match.
    static func results(for query: String, in settings: [SettingsResult]) -> [SettingsResult] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let found = Dictionary(grouping: settings.filter { $0.matches(words) }, by: \.section)
        return SettingsSection.allCases.flatMap { section in
            let page = SettingsResult.page(section)
            let settings = found[section] ?? []
            return settings.isEmpty && !page.matches(words) ? [] : [page] + settings
        }
    }

    static func settings(keybindings: Keybindings, plugins: [PluginStore.Entry]) -> [SettingsResult] {
        fixed + colors + plugins.flatMap(settings) + shortcuts(keybindings)
    }

    /// Those named in the code of the pages.
    static let fixed: [SettingsResult] = [
        named(.general, "Updates", [
            "Version", "Check for updates automatically", "Download and install updates automatically", "Last checked",
        ]),
        named(.general, "Tabs", ["Return to the last used tab when closing a tab"]),
        named(.accounts, "", ["GitHub", "GitHub CLI", "Use the GitHub CLI where TTYrant is not approved"]),
        named(.appearance, "", ["Themes"]),
        named(.appearance, "Backgrounds", ["App border", "Panels"], keywords: "Colors"),
        named(.appearance, "Terminal", ["Background", "Text", "Selection", "Cursor"], keywords: "Colors"),
        named(.appearance, "Terminal background", ["Opacity", "Blur what shows through"]),
        named(.appearance, "Terminal font", ["Font", "Size", "Draw bold text in a bold font"]),
        named(.appearance, "Cursor", ["Shape", "Style"]),
        named(.appearance, "App font", ["Font", "Size"]),
        named(.terminal, "Selection", ["Copy text as soon as it is selected"]),
        named(.terminal, "Scrollback", ["Unlimited", "Lines to keep", "Save the history of open terminals"]),
        named(.git, "Changes", [
            "List untracked files", "Ask before discarding changes", "Check the commit message's line lengths",
        ]),
        named(.git, "Diff", [
            "Font", "Size", "Color code by its language", "Wrap long lines", "Ignore changes to whitespace",
            "Lines around each change",
        ]),
        named(.agents, "Activity and Review", [
            "Lines of activity", "Show how many turns are left to review",
            "Submit review comments when sending them to Claude",
        ]),
        named(.agents, "Context", [
            "Mark an agent that is due a /clear", "Go by", "When its context holds", "When its context is",
            "Or when it was compacted", "Show each agent's usage as a bar",
            "Draw the selected agent's usage around the terminals", "Line width",
        ]),
        named(.agents, "Pull Requests", ["Notify Claude when a pull request updates (Experimental)"]),
        named(.databases, "Idle Connections", ["Close a connection that sits unused", "After"]),
        named(.databases, "Results", ["Rows when the query has no LIMIT", "Most rows, whatever the LIMIT"]),
        named(.databases, "Query Editor", [
            "Autocomplete as you type", "Suggest database objects", "Show parameter hints",
        ]),
        named(.databases, "Connections Panel", ["Open the connection's own database", "List system schemas"]),
    ].flatMap { $0 }

    private static func named(
        _ section: SettingsSection, _ group: String, _ titles: [String], keywords: String = ""
    ) -> [SettingsResult] {
        titles.map { SettingsResult(section: section, title: $0, group: group, keywords: keywords) }
    }

    private static let colors: [SettingsResult] =
        named(.appearance, "Terminal", ThemeDetails.ansiNames, keywords: "Colors")
        + ThemePart.groups.flatMap { group in
            named(
                .appearance, "App colors, \(PartGroup.title(of: group))",
                ThemePart.allCases.filter { $0.group == group }.map(\.title)
                    + (group == "agents" ? UsageStop.all.map(\.title) : []))
        }

    private static func settings(of plugin: PluginStore.Entry) -> [SettingsResult] {
        let target = SettingsResult.Target.plugin(plugin.id)
        var results = [SettingsResult(section: .plugins, title: plugin.name, target: target)]
        if let account = plugin.ownAccount { results.append(SettingsResult(section: .accounts, title: account.name)) }
        guard plugin.hasSettings else { return results }
        for item in plugin.form?.groups.flatMap(\.items) ?? [] {
            let label =
                switch item {
                case .field(let field): field.label
                case .status(let request), .button(let request): request.label
                }
            results.append(SettingsResult(section: .plugins, title: label, group: plugin.name, target: target))
        }
        return results
    }

    private static func shortcuts(_ keybindings: Keybindings) -> [SettingsResult] {
        let actions = ActionID.groups.flatMap { group in
            group.actions.map { action in
                SettingsResult(
                    section: .keybindings, title: action.title, group: group.title,
                    keywords: keybindings.chords(for: action).map(\.displayString).joined(separator: "\n"),
                    target: .shortcuts(action.title))
            }
        }
        // By their keys: their text can have line breaks, or be empty.
        let custom =
            keybindings.sendBindings.map { ($0.chord, SendText.escaped($0.text)) }
            + keybindings.commandBindings.map { ($0.chord, $0.command.command) }
        return actions
            + custom.map { chord, text in
                let keys = chord.displayString
                return SettingsResult(
                    section: .keybindings, title: text.isEmpty ? keys : text, group: "Custom", keywords: keys,
                    target: .shortcuts(keys))
            }
    }
}

/// What the search found, in place of the list of pages.
struct SettingsResultList: View {
    let results: [SettingsResult]
    let picked: SettingsResult?
    let pick: (SettingsResult) -> Void

    var body: some View {
        if results.isEmpty {
            Text("No settings found").foregroundStyle(.secondary).padding(.top, 10)
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results) { row($0) }
                    }
                }
                .scrollIndicators(.never)
                .onChange(of: picked) { if let picked { scroller.scrollTo(picked.id) } }
            }
        }
    }

    private func row(_ result: SettingsResult) -> some View {
        let isPicked = result == picked
        return Button {
            pick(result)
        } label: {
            HStack(spacing: 8) {
                if result.target == .page {
                    SidebarTile(icon: result.section.icon, color: result.section.color)
                    Text(result.title).lineLimit(1)
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(result.title).lineLimit(2)
                        if !result.group.isEmpty { SettingsListNote(text: result.group, isChosen: isPicked) }
                    }
                    // In line with the names of the pages.
                    .padding(.leading, 28)
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(minHeight: result.target == .page ? 32 : 28)
            .foregroundStyle(isPicked ? Color.white : Color.primary)
            .background(isPicked ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(result.title)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
        .id(result.id)
    }
}
