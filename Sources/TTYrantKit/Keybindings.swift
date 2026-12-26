import Foundation

/// Everything the app can do, by name. Keybindings, menus and (later) the
/// extension API all refer to actions by these ids.
public enum ActionID: String, CaseIterable, Sendable {
    case search = "app.search"
    case newWindow = "window.new"
    case newTab = "tab.new"
    case newQueryTab = "tab.newQuery"
    case saveQuery = "query.save"
    case saveQueryAs = "query.saveAs"
    case reopenClosedTab = "tab.reopenClosed"
    case nextTab = "tab.next"
    case previousTab = "tab.previous"
    case showTab1 = "tab.show1"
    case showTab2 = "tab.show2"
    case showTab3 = "tab.show3"
    case showTab4 = "tab.show4"
    case showTab5 = "tab.show5"
    case showTab6 = "tab.show6"
    case showTab7 = "tab.show7"
    case showTab8 = "tab.show8"
    case showLastTab = "tab.showLast"
    case newWorkspace = "workspace.new"
    case nextWorkspace = "workspace.next"
    case previousWorkspace = "workspace.previous"
    case renameWorkspace = "workspace.rename"
    case closeWorkspace = "workspace.close"
    case showWorkspace1 = "workspace.show1"
    case showWorkspace2 = "workspace.show2"
    case showWorkspace3 = "workspace.show3"
    case showWorkspace4 = "workspace.show4"
    case showWorkspace5 = "workspace.show5"
    case showWorkspace6 = "workspace.show6"
    case showWorkspace7 = "workspace.show7"
    case showWorkspace8 = "workspace.show8"
    case showWorkspace9 = "workspace.show9"
    case toggleWorkspacesPanel = "panel.workspaces"
    case toggleGitPanel = "panel.git"
    case toggleAgentsPanel = "panel.agents"
    case toggleConnectionsPanel = "panel.connections"
    case newConnection = "connection.new"
    case toggleMacrosPanel = "panel.macros"
    case newMacro = "macro.new"
    case toggleAgentDetail = "panel.agentDetail"
    case toggleTicketsPanel = "panel.tickets"
    case newAgent = "agent.new"
    case nextWaitingAgent = "agent.nextWaiting"
    case clearFinishedTurns = "agent.clearFinishedTurns"
    case splitRight = "pane.splitRight"
    case splitDown = "pane.splitDown"
    case broadcastInput = "pane.broadcastInput"
    case closePane = "pane.close"
    case openInFinder = "pane.openInFinder"
    case push = "git.push"
    case pull = "git.pull"
    case rebase = "git.rebase"
    case fetch = "git.fetch"
    case goBack = "history.back"
    case goForward = "history.forward"
    case focusNextPane = "pane.focusNext"
    case focusPreviousPane = "pane.focusPrevious"
    case clear = "terminal.clear"
    case undo = "edit.undo"
    case redo = "edit.redo"
    case copy = "terminal.copy"
    case paste = "terminal.paste"
    case selectAll = "terminal.selectAll"
    case lineStart = "terminal.lineStart"
    case lineEnd = "terminal.lineEnd"
    case deleteLine = "terminal.deleteLine"
    case find = "terminal.find"
    case findNext = "terminal.findNext"
    case findPrevious = "terminal.findPrevious"
    case useSelectionForFind = "terminal.useSelectionForFind"
    case previousPrompt = "terminal.previousPrompt"
    case nextPrompt = "terminal.nextPrompt"
    case about = "app.about"
    case checkForUpdates = "app.checkForUpdates"
    case openSettings = "app.openSettings"
    case newShortcut = "shortcut.new"
    case openKeybindings = "app.openKeybindings"
    case quit = "app.quit"

    public var title: String {
        switch self {
        case .search: "Search Everything…"
        case .newWindow: "New Window"
        case .newTab: "New Tab"
        case .newQueryTab: "New Query Tab"
        case .saveQuery: "Save Query"
        case .saveQueryAs: "Save Query As…"
        case .reopenClosedTab: "Reopen Closed Tab"
        case .nextTab: "Show Next Tab"
        case .previousTab: "Show Previous Tab"
        case .showTab1, .showTab2, .showTab3, .showTab4, .showTab5, .showTab6, .showTab7, .showTab8:
            "Show Tab \(tabPosition! + 1)"
        case .showLastTab: "Show Last Tab"
        case .newWorkspace: "New Workspace"
        // Named for what they did first; they step through the side panel on show.
        case .nextWorkspace: "Next in Side Panel"
        case .previousWorkspace: "Previous in Side Panel"
        case .renameWorkspace: "Rename Workspace"
        case .closeWorkspace: "Close Workspace"
        case .showWorkspace1, .showWorkspace2, .showWorkspace3, .showWorkspace4, .showWorkspace5,
            .showWorkspace6, .showWorkspace7, .showWorkspace8, .showWorkspace9:
            "Show Workspace \(workspacePosition! + 1)"
        case .toggleWorkspacesPanel: "Workspaces"
        case .toggleGitPanel: "Git"
        case .toggleAgentsPanel: "Agents"
        case .toggleConnectionsPanel: "Connections"
        case .newConnection: "New Connection…"
        case .toggleMacrosPanel: "Macros"
        case .newMacro: "New Macro"
        case .toggleAgentDetail: "Agent Detail"
        case .toggleTicketsPanel: "Tickets"
        case .newAgent: "New Agent…"
        case .nextWaitingAgent: "Go to Next Agent That Needs You"
        case .clearFinishedTurns: "Clear Finished Turns…"
        case .splitRight: "Split Right"
        case .splitDown: "Split Down"
        case .broadcastInput: "Broadcast to Panes"
        case .closePane: "Close Pane"
        case .openInFinder: "Open in Finder"
        case .push: "Push Branch"
        case .pull: "Pull"
        case .rebase: "Rebase onto Main Branch"
        case .fetch: "Fetch"
        case .goBack: "Back"
        case .goForward: "Forward"
        case .focusNextPane: "Select Next Pane"
        case .focusPreviousPane: "Select Previous Pane"
        case .clear: "Clear"
        case .undo: "Undo"
        case .redo: "Redo"
        case .copy: "Copy"
        case .paste: "Paste"
        case .selectAll: "Select All"
        case .lineStart: "Move to Beginning of Line"
        case .lineEnd: "Move to End of Line"
        case .deleteLine: "Delete Line"
        case .find: "Find…"
        case .findNext: "Find Next"
        case .findPrevious: "Find Previous"
        case .useSelectionForFind: "Use Selection for Find"
        case .previousPrompt: "Scroll to Previous Prompt"
        case .nextPrompt: "Scroll to Next Prompt"
        case .about: "About TTYrant"
        case .checkForUpdates: "Check for Updates…"
        case .openSettings: "Settings…"
        case .newShortcut: "New Custom Shortcut…"
        case .openKeybindings: "Open Keybindings File"
        case .quit: "Quit TTYrant"
        }
    }

    public var defaultChord: String? {
        switch self {
        case .search: "cmd+p"
        case .newWindow: "cmd+n"
        case .newTab: "cmd+t"
        case .newQueryTab: "cmd+opt+t"
        case .saveQuery: "cmd+s"
        case .saveQueryAs: "cmd+shift+s"
        case .reopenClosedTab: "cmd+shift+t"
        case .nextTab: "cmd+shift+]"
        case .previousTab: "cmd+shift+["
        // Cmd with a number is for tabs alone: no other action has one by default.
        case .showTab1, .showTab2, .showTab3, .showTab4, .showTab5, .showTab6, .showTab7, .showTab8:
            "cmd+\(tabPosition! + 1)"
        case .showLastTab: "cmd+9"
        case .newWorkspace: "cmd+shift+n"
        case .nextWorkspace: "cmd+opt+]"
        case .previousWorkspace: "cmd+opt+["
        case .renameWorkspace: nil
        case .closeWorkspace: nil
        case .showWorkspace1, .showWorkspace2, .showWorkspace3, .showWorkspace4, .showWorkspace5,
            .showWorkspace6, .showWorkspace7, .showWorkspace8, .showWorkspace9:
            "ctrl+\(workspacePosition! + 1)"
        case .toggleWorkspacesPanel: "cmd+opt+1"
        case .toggleGitPanel: "cmd+opt+2"
        case .toggleAgentsPanel: "cmd+opt+3"
        case .toggleConnectionsPanel: "cmd+opt+4"
        case .newConnection: nil
        case .toggleMacrosPanel: "cmd+opt+6"
        case .newMacro: nil
        case .toggleAgentDetail: "cmd+opt+5"
        case .toggleTicketsPanel: "cmd+opt+7"
        case .newAgent: "cmd+shift+a"
        case .nextWaitingAgent: "cmd+opt+a"
        case .clearFinishedTurns: nil
        case .splitRight: "cmd+d"
        case .splitDown: "cmd+shift+d"
        case .broadcastInput: "cmd+opt+i"
        case .closePane: "cmd+w"
        case .openInFinder: nil
        case .push: "cmd+shift+p"
        case .pull: nil
        case .rebase: nil
        case .fetch: nil
        case .goBack: "cmd+["
        case .goForward: "cmd+]"
        case .focusNextPane: "ctrl+cmd+]"
        case .focusPreviousPane: "ctrl+cmd+["
        case .clear: "cmd+k"
        case .undo: "cmd+z"
        case .redo: "cmd+shift+z"
        case .copy: "cmd+c"
        case .paste: "cmd+v"
        case .selectAll: "cmd+a"
        case .lineStart: "cmd+left"
        case .lineEnd: "cmd+right"
        case .deleteLine: "cmd+delete"
        case .find: "cmd+f"
        case .findNext: "cmd+g"
        case .findPrevious: "cmd+shift+g"
        case .useSelectionForFind: "cmd+e"
        case .previousPrompt: "cmd+up"
        case .nextPrompt: "cmd+down"
        case .about: nil
        case .checkForUpdates: nil
        case .openSettings: "cmd+,"
        case .newShortcut: "cmd+opt+k"
        case .openKeybindings: nil
        case .quit: "cmd+q"
        }
    }
}

extension ActionID {
    /// The actions that show a workspace by its place in the list, first to ninth.
    public static let showWorkspace: [ActionID] = [
        .showWorkspace1, .showWorkspace2, .showWorkspace3, .showWorkspace4, .showWorkspace5,
        .showWorkspace6, .showWorkspace7, .showWorkspace8, .showWorkspace9,
    ]

    /// For the actions that show a workspace by place, that place, from 0.
    public var workspacePosition: Int? { Self.showWorkspace.firstIndex(of: self) }

    /// The actions that show a tab by its place in the tab bar, first to eighth.
    public static let showTab: [ActionID] = [
        .showTab1, .showTab2, .showTab3, .showTab4, .showTab5, .showTab6, .showTab7, .showTab8,
    ]

    /// For the actions that show a tab by place, that place, from 0.
    public var tabPosition: Int? { Self.showTab.firstIndex(of: self) }

    /// The actions in the order and groups the settings window lists them.
    public static let groups: [(title: String, actions: [ActionID])] = [
        ("App", [.about, .checkForUpdates, .openSettings, .newShortcut, .openKeybindings, .quit]),
        ("Shell", [.newWindow, .newTab, .newQueryTab, .saveQuery, .saveQueryAs, .newConnection, .newMacro, .reopenClosedTab, .newAgent, .clearFinishedTurns, .splitRight, .splitDown, .broadcastInput, .closePane, .openInFinder, .push, .pull, .rebase, .fetch]),
        ("Edit", [.undo, .redo, .copy, .paste, .selectAll, .clear, .lineStart, .lineEnd, .deleteLine, .find, .findNext, .findPrevious, .useSelectionForFind, .previousPrompt, .nextPrompt]),
        ("Workspaces", [.newWorkspace, .renameWorkspace, .closeWorkspace, .nextWorkspace, .previousWorkspace] + showWorkspace),
        ("View", [.search, .goBack, .goForward, .toggleWorkspacesPanel, .toggleGitPanel, .toggleAgentsPanel, .toggleConnectionsPanel, .toggleMacrosPanel, .toggleTicketsPanel, .toggleAgentDetail]),
        ("Window", [.focusNextPane, .focusPreviousPane, .nextTab, .previousTab] + showTab + [.showLastTab, .nextWaitingAgent]),
    ]
}

public enum BindingTarget: Equatable, Sendable {
    case action(ActionID)
    case sendText(String)
    case runCommand(ShellCommand)

    /// What the binding does, in a few words, for naming it in a conflict.
    public var title: String {
        switch self {
        case .action(let action): action.title
        case .sendText(let text): text.isEmpty ? "an empty text shortcut" : "typing “\(SendText.escaped(text))”"
        case .runCommand(let command): command.command.isEmpty ? "an empty command shortcut" : "running “\(command.command)”"
        }
    }
}

/// One entry of the user's file: a chord bound to something, or taken away.
public enum UserBinding: Equatable, Sendable {
    case bind(BindingTarget)
    case unbind
}

/// The defaults with the user's file applied on top.
///
/// The file is a JSON object from chord to target:
/// `"cmd+k": "terminal.clear"` runs an action, `"cmd+shift+l": {"send": "ls -la\n"}`
/// types text into the focused pane, `"cmd+shift+o": {"run": "open ."}` runs a
/// shell command in the background (`"in": "tab"`, `"splitRight"` or `"splitDown"`
/// runs it in a new pane instead; see `ShellCommand`), and `"cmd+w": null` removes
/// a binding.
public struct Keybindings: Equatable, Sendable {
    public static let defaults: [KeyChord: ActionID] = {
        var defaults: [KeyChord: ActionID] = [:]
        for action in ActionID.allCases {
            if let chord = action.defaultChord.flatMap(KeyChord.init) { defaults[chord] = action }
        }
        return defaults
    }()

    /// What the user's file says, entry by entry.
    public private(set) var userEntries: [KeyChord: UserBinding] = [:]
    /// The defaults with `userEntries` applied.
    public private(set) var bindings: [KeyChord: BindingTarget] = [:]
    /// Entries of the user's file that were skipped, in plain words.
    public private(set) var problems: [String] = []

    public init(userJSON: Data? = nil) {
        defer { rebuild() }
        guard let userJSON, !userJSON.isEmpty else { return }

        guard let object = try? JSONSerialization.jsonObject(with: userJSON) as? [String: Any] else {
            problems.append("The keybindings file is not a JSON object; using the defaults.")
            return
        }
        for (text, value) in object.sorted(by: { $0.key < $1.key }) {
            guard let chord = KeyChord(text) else {
                problems.append("\"\(text)\" is not a key combination.")
                continue
            }
            if value is NSNull {
                userEntries[chord] = .unbind
            } else if let name = value as? String {
                if let action = ActionID(rawValue: name) {
                    userEntries[chord] = .bind(.action(action))
                } else {
                    problems.append("\"\(text)\": there is no action named \"\(name)\".")
                }
            } else if let dictionary = value as? [String: Any], let send = dictionary["send"] as? String {
                userEntries[chord] = .bind(.sendText(send))
            } else if let dictionary = value as? [String: Any], let run = dictionary["run"] as? String {
                let placeName = dictionary["in"] as? String ?? ShellCommand.Place.background.rawValue
                if let place = ShellCommand.Place(rawValue: placeName) {
                    userEntries[chord] = .bind(.runCommand(ShellCommand(run, in: place)))
                } else {
                    let places = ShellCommand.Place.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
                    problems.append("\"\(text)\": \"in\" is \"\(placeName)\"; expected one of \(places).")
                }
            } else {
                problems.append("\"\(text)\": expected an action name, {\"send\": \"text\"}, {\"run\": \"command\"} or null.")
            }
        }
    }

    private mutating func rebuild() {
        bindings = Self.defaults.mapValues { .action($0) }
        for (chord, entry) in userEntries {
            switch entry {
            case .bind(let target): bindings[chord] = target
            case .unbind: bindings[chord] = nil
            }
        }
    }

    /// The chord shown beside an action in the menus. With several, the shortest wins.
    public func chord(for action: ActionID) -> KeyChord? {
        chords(for: action).first
    }

    /// Every chord that runs an action, the shortest first.
    public func chords(for action: ActionID) -> [KeyChord] {
        bindings
            .filter { $0.value == .action(action) }
            .map(\.key)
            .sorted { ($0.description.count, $0.description) < ($1.description.count, $1.description) }
    }

    /// The chords that type text, in a stable order.
    public var sendBindings: [(chord: KeyChord, text: String)] {
        bindings
            .compactMap { chord, target in
                if case .sendText(let text) = target { (chord, text) } else { nil }
            }
            .sorted { $0.chord.description < $1.chord.description }
    }

    /// The chords that run a shell command, in a stable order.
    public var commandBindings: [(chord: KeyChord, command: ShellCommand)] {
        bindings
            .compactMap { chord, target in
                if case .runCommand(let command) = target { (chord, command) } else { nil }
            }
            .sorted { $0.chord.description < $1.chord.description }
    }

    public func isDefault(_ action: ActionID) -> Bool {
        chords(for: action) == [action.defaultChord.flatMap(KeyChord.init)].compactMap { $0 }
    }

    // MARK: Editing

    /// Makes `chord` the one chord of an action, taking it from whatever had
    /// it. Nil leaves the action with no chord.
    public mutating func setChord(_ chord: KeyChord?, for action: ActionID) {
        for existing in chords(for: action) { clear(existing) }
        if let chord { put(.action(action), at: chord) }
        rebuild()
    }

    /// Adds a chord to an action's others, taking it from whatever had it.
    public mutating func addChord(_ chord: KeyChord, for action: ActionID) {
        put(.action(action), at: chord)
        rebuild()
    }

    /// Swaps one of an action's chords for another, keeping the rest.
    public mutating func replaceChord(_ old: KeyChord, with new: KeyChord, for action: ActionID) {
        guard old != new else { return }
        clear(old)
        put(.action(action), at: new)
        rebuild()
    }

    /// Moves a text or command shortcut to another chord.
    public mutating func moveBinding(from old: KeyChord, to new: KeyChord) {
        guard old != new, let target = bindings[old] else { return }
        clear(old)
        put(target, at: new)
        rebuild()
    }

    /// Gives an action its default chord back, taking it from whatever has it now.
    public mutating func reset(_ action: ActionID) {
        for existing in chords(for: action) { clear(existing) }
        if let chord = action.defaultChord.flatMap(KeyChord.init) { userEntries[chord] = nil }
        rebuild()
    }

    public mutating func setSendText(_ text: String, for chord: KeyChord) {
        put(.sendText(text), at: chord)
        rebuild()
    }

    public mutating func setCommand(_ command: ShellCommand, for chord: KeyChord) {
        put(.runCommand(command), at: chord)
        rebuild()
    }

    public mutating func removeBinding(_ chord: KeyChord) {
        clear(chord)
        rebuild()
    }

    public mutating func resetAll() {
        userEntries = [:]
        rebuild()
    }

    private mutating func clear(_ chord: KeyChord) {
        userEntries[chord] = Self.defaults[chord] == nil ? nil : .unbind
    }

    private mutating func put(_ target: BindingTarget, at chord: KeyChord) {
        if case .action(let action) = target, Self.defaults[chord] == action {
            userEntries[chord] = nil
        } else {
            userEntries[chord] = .bind(target)
        }
    }

    /// The user's file for these bindings: only what differs from the defaults.
    public func encoded() -> Data {
        var object: [String: Any] = [:]
        for (chord, entry) in userEntries {
            switch entry {
            case .unbind: object[chord.description] = NSNull()
            case .bind(.action(let action)): object[chord.description] = action.rawValue
            case .bind(.sendText(let text)): object[chord.description] = ["send": text]
            case .bind(.runCommand(let command)):
                var entry: [String: String] = ["run": command.command]
                if command.place != .background { entry["in"] = command.place.rawValue }
                object[chord.description] = entry
            }
        }
        let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return (data ?? Data("{}".utf8)) + Data("\n".utf8)
    }
}
