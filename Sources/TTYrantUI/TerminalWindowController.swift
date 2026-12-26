import AppKit
import DatabaseDriver
import TerminalEngine
import TTYrantKit

/// One window: a tab bar over the selected workspace's selected tab, the left
/// dock beside it, and a status bar under them. The layout model says what is
/// where; the panes themselves are kept by id, so moving a tab around, or to
/// another window, or showing another workspace never touches a running
/// terminal.
@MainActor
final class TerminalWindowController: NSWindowController, NSWindowDelegate, TabBarDelegate {
    private(set) var layout = WindowLayout() {
        didSet {
            if layout.paneGroups() != oldValue.paneGroups() { app?.panesMoved() }
        }
    }
    private(set) var panes: [PaneID: any Pane] = [:]
    private var treeViews: [TabID: SplitTreeView] = [:]
    /// Each tab's broadcast bar, while the app runs: never saved.
    private var broadcasts: [TabID: Broadcast] = [:]
    private lazy var broadcastBar = makeBroadcastBar()
    /// How commands ended in tabs out of view, by pane, until their tab is shown.
    private var unseenCommands: [PaneID: CommandOutcome] = [:]
    /// Ticks once a second while the active pane runs a command, to count it up in the status bar.
    private var commandClock: Timer?
    /// Whether closing the tab on show goes back to the one on show before it.
    private var closingReturnsToLastTab = false
    let tabBar = TabBarView(frame: .zero)
    private let area: DockAreaView
    private var center: NSView { area.center }
    private let workspacesModel = WorkspacesPanelModel()
    /// The Workspaces panel, to find which workspace a tab dragged off the
    /// tab bar is over.
    private let workspacesView: NSView
    private let gitModel = GitPanelModel()
    private let diffModel = DiffPanelModel()
    let agentsModel: AgentsPanelModel
    let connectionsModel: ConnectionsPanelModel
    let macrosModel: MacrosPanelModel
    let ticketsModel: TicketsPanelModel
    /// The panels that can have the keyboard, by id: those "Next in Side
    /// Panel" steps through.
    let keyboardPanels: [String: any KeyboardPanel]
    /// The panels that take part in the history.
    private let historyPanels: [String: any HistoryPanel]
    /// Where the side panels have been.
    private(set) var history = PanelHistory<AnyHashable>() {
        didSet { tabBar.show(canGoBack: history.canGoBack, canGoForward: history.canGoForward) }
    }
    private let git = GitMonitor()
    /// How the Diff panel asks git for a change, from the settings.
    private var diffOptions = GitDiff.Options()
    /// Whether discarding changes from the Git panel asks first.
    private var confirmsDiscard = true
    let statusBar = StatusBarView(frame: .zero)
    private var frameCorners: [FrameCornerView] = []
    private(set) weak var app: AppDelegate?
    private var responderObservation: NSKeyValueObservation?
    /// Whether the window buttons are to be put back level with the tabs.
    private var windowButtonsPending = false

    static let workspacesPanel = "workspaces"
    static let gitPanel = "git"
    static let agentsPanel = "agents"
    static let connectionsPanel = "connections"
    static let macrosPanel = "macros"
    static let agentDetailPanel = "agentDetail"
    static let diffPanel = "diff"
    static let ticketsPanel = "tickets"

    /// The docks a first window opens with: the Workspaces panel on show.
    static var defaultDocks: [DockEdge: Dock] {
        var left = Dock()
        left.selectedPanel = workspacesPanel
        left.isVisible = true
        left.length = 300
        return [.left: left]
    }

    /// Docks holding exactly this window's panels, whatever they were handed
    /// or saved with, and none on show that is turned off. A diff needs a file
    /// clicked, so a slot showing it shows the agent's detail when that lives
    /// there too, and nothing otherwise.
    private static func arranged(_ docks: [DockEdge: Dock], _ store: PanelStore) -> [DockEdge: Dock] {
        var layout = WindowLayout()
        layout.docks = docks
        if docks[.right] == nil { layout.docks[.right] = Dock(length: 320) }
        if docks[.bottom] == nil { layout.docks[.bottom] = Dock(length: 220) }
        layout.arrangePanels(store.panels.map { ($0.id, $0.home) })
        if layout.isShowing(diffPanel), let place = layout.place(of: diffPanel) {
            if layout.place(of: agentDetailPanel) == place {
                layout.showPanel(agentDetailPanel)
            } else {
                layout.hidePanel(diffPanel)
            }
        }
        store.absent.forEach { layout.hidePanel($0) }
        return layout.docks
    }

    init(app: AppDelegate, docks: [DockEdge: Dock] = TerminalWindowController.defaultDocks) {
        self.app = app
        agentsModel = AgentsPanelModel(store: app.agents)
        connectionsModel = ConnectionsPanelModel(store: app.connections)
        macrosModel = MacrosPanelModel(store: app.macros)
        ticketsModel = TicketsPanelModel(finder: app.agents.tickets)
        historyPanels = [Self.connectionsPanel: connectionsModel]
        let workspaces = WorkspacesPanelView.hosted(workspacesModel)
        workspacesView = workspaces
        let gitView = GitPanelView.hosted(gitModel)
        let agentsView = AgentsPanelView.hosted(agentsModel)
        let connectionsView = ConnectionsPanelView.hosted(connectionsModel)
        let macrosView = MacrosPanelView.hosted(macrosModel)
        keyboardPanels = [
            Self.workspacesPanel: workspaces, Self.gitPanel: gitView, Self.agentsPanel: agentsView,
            Self.connectionsPanel: connectionsView, Self.macrosPanel: macrosView,
        ]
        let views: [String: NSView] = [
            Self.workspacesPanel: workspaces, Self.gitPanel: gitView, Self.agentsPanel: agentsView,
            Self.connectionsPanel: connectionsView, Self.agentDetailPanel: AgentDetailView.hosted(agentsModel),
            Self.diffPanel: DiffPanelView.hosted(diffModel), Self.macrosPanel: macrosView,
            Self.ticketsPanel: TicketsPanelView.hosted(ticketsModel),
        ]
        area = DockAreaView(
            frame: NSRect(
                x: 0, y: StatusBarView.height, width: 900, height: 600 - TabBarView.height - StatusBarView.height),
            panels: app.panels.panels.compactMap { info in views[info.id].map { DockPanel(info: info, view: $0) } })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.tabbingMode = .disallowed
        // The tab bar lies in the title bar's strip, where the system moves
        // the window on any drag, whatever the view under the pointer says.
        // So the title bar moves nothing, and the tab bar starts window
        // moves from its empty part.
        window.isMovable = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 320, height: 200)
        super.init(window: window)
        window.delegate = self

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        tabBar.frame = NSRect(x: 0, y: 600 - TabBarView.height, width: 900, height: TabBarView.height)
        tabBar.autoresizingMask = [.width, .minYMargin]
        tabBar.delegate = self
        statusBar.frame = NSRect(x: 0, y: 0, width: 900, height: StatusBarView.height)
        statusBar.autoresizingMask = [.width, .maxYMargin]
        statusBar.onOpenDirectory = { [weak self] in self?.openActiveDirectoryInFinder() }
        area.autoresizingMask = [.width, .height]
        area.onToggle = { [weak self] in self?.togglePanel($0, byClick: true) }
        area.onMove = { [weak self] in self?.movePanel($0, to: $1, at: $2) }
        area.onResize = { [weak self] edge, length in
            guard let self else { return }
            layout.docks[edge]?.length = length
            area.show(layout.docks(without: absentPanels))
        }
        area.onResizeShare = { [weak self] edge, share in
            guard let self else { return }
            layout.docks[edge]?.upperShare = share
            area.show(layout.docks(without: absentPanels))
        }
        content.addSubview(area)
        content.addSubview(statusBar)
        content.addSubview(tabBar)
        // The frame's top corners, over the ends of the tab bar's strip.
        let top = 600 - TabBarView.height + TabBarView.stripHeight
        for side in [FrameCornerView.Side.left, .right] {
            let corner = FrameCornerView(side: side)
            let size = FrameCornerView.radius
            corner.frame = NSRect(x: side == .left ? 0 : 900 - size, y: top - size, width: size, height: size)
            corner.autoresizingMask = side == .left ? [.minYMargin] : [.minXMargin, .minYMargin]
            content.addSubview(corner)
            frameCorners.append(corner)
        }
        window.contentView = content

        layout.docks = Self.arranged(docks, app.panels)
        area.show(layout.docks(without: absentPanels))

        workspaces.onStep = { [weak self] in self?.stepThroughPanel(offset: $0) }
        workspaces.onReturnKeyboard = { [weak self] in self?.focusActivePane() }
        agentsView.onStep = { [weak self] in self?.stepThroughPanel(offset: $0) }
        agentsView.onReturnKeyboard = { [weak self] in self?.focusActivePane() }
        macrosView.onReturnKeyboard = { [weak self] in self?.focusActivePane() }
        connectionsModel.onReturnKeyboard = { [weak self] in self?.focusActivePane() }
        workspacesModel.onSelect = { [weak self] in self?.selectWorkspace($0) }
        workspacesModel.onRename = { [weak self] in self?.renameWorkspace($0, to: $1) }
        workspacesModel.onClose = { [weak self] in self?.closeWorkspace($0) }
        workspacesModel.onNew = { [weak self] in self?.app?.perform(.newWorkspace) }
        workspacesModel.onSelectTab = { [weak self] in self?.selectTabFromPanel($0) }
        workspacesModel.onMoveTab = { [weak self] in self?.moveTab($0, toWorkspace: $1) }
        workspacesModel.onMoveWorkspace = { [weak self] in self?.moveWorkspace($0, to: $1) }
        workspacesModel.onSetColor = { [weak self] id, color in self?.changeWorkspace(id) { $0.color = color } }
        workspacesModel.onSetSymbol = { [weak self] id, symbol in self?.changeWorkspace(id) { $0.symbol = symbol } }
        workspacesModel.onSetCollapsed = { [weak self] id, collapsed in
            self?.changeWorkspace(id) { $0.isCollapsed = collapsed ? true : nil }
        }
        workspacesModel.onEndEditing = { [weak self] in self?.focusActivePane() }
        workspacesModel.onHide = { [weak self] in self?.hidePanel(Self.workspacesPanel) }
        gitModel.onHide = { [weak self] in self?.hidePanel(Self.gitPanel) }
        agentsModel.onHide = { [weak self] in self?.hidePanel(Self.agentsPanel) }
        wireMacrosPanel()
        connectionsModel.onHide = { [weak self] in self?.hidePanel(Self.connectionsPanel) }
        connectionsModel.onVisit = { [weak self] in self?.history.visit($0, in: Self.connectionsPanel) }
        connectionsModel.onNew = { [weak self] in self?.showConnectionSheet(editing: nil) }
        connectionsModel.onEdit = { [weak self] in self?.showConnectionSheet(editing: $0) }
        connectionsModel.onRemove = { [weak self] id in Task { await self?.removeConnection(id) } }
        connectionsModel.onDisconnect = { [weak self] id, database in Task { await self?.disconnect(id, database: database) } }
        connectionsModel.onOpenQuery = { [weak self] in self?.newQueryTab(connection: $0, database: $1, schema: $2) }
        connectionsModel.onOpenSavedQuery = { [weak self] in self?.openSavedQuery($0) }
        connectionsModel.onRunSavedQuery = { [weak self] in self?.runSavedQuery($0) }
        connectionsModel.onRenameSavedQuery = { [weak self] in self?.renameSavedQuery($0, to: $1) ?? true }
        connectionsModel.onDuplicateSavedQuery = { [weak self] in self?.duplicateSavedQuery($0) }
        connectionsModel.onDeleteSavedQuery = { [weak self] in self?.deleteSavedQuery($0) }
        connectionsModel.onOpenTable = { [weak self] in self?.openTable($0, database: $1, schema: $2, table: $3) }
        connectionsModel.onViewDDL = { [weak self] in self?.openDDL($0, database: $1, of: $2) }
        connectionsModel.onCopyDDL = { [weak self] in self?.copyDDL($0, database: $1, of: $2) }
        connectionsModel.onRenameTable = { [weak self] in
            await self?.renameTable($0, database: $1, table: $2, to: $3) ?? false
        }
        connectionsModel.onChangeTable = { [weak self] in self?.showTableChangeSheet($0, database: $1, table: $2, change: $3) }
        connectionsModel.onDuplicateTable = { [weak self] in
            self?.showTableDuplicateSheet($0, database: $1, table: $2)
        }
        connectionsModel.onMaintainTable = { [weak self] in self?.maintain($0, database: $1, table: $2, $3) }
        connectionsModel.onExport = { [weak self] in self?.export($0, database: $1, $2, $3) }
        connectionsModel.onCreate = { [weak self] in self?.create($0, database: $1, schema: $2, kind: $3) }
        connectionsModel.onEditView = { [weak self] in self?.editView($0, database: $1, $2) }
        connectionsModel.onEditRoutine = { [weak self] in self?.openRoutine($0, database: $1, $2) }
        connectionsModel.onExecute = { [weak self] in self?.newQueryTab(connection: $0, database: $1, schema: $2, text: $3) }
        connectionsModel.onDesignTable = { [weak self] in self?.openDesign($0, database: $1, of: $2) }
        agentsModel.onSelect = { [weak self] in self?.app?.reveal(pane: $0) }
        agentsModel.onNew = { [weak self] in self?.newAgent() }
        agentsModel.onMove = { [weak self] in self?.app?.move($0) }
        agentsModel.onClearFinished = { [weak self] in self?.clearFinishedTurns() }
        agentsModel.onToggleDetail = { [weak self] in self?.togglePanel(Self.agentDetailPanel) }
        gitModel.onRefresh = { [weak self] in self?.fetch() }
        gitModel.onPush = { [weak self] in self?.push() }
        gitModel.onPull = { [weak self] in self?.pull() }
        gitModel.onRebase = { [weak self] in self?.rebase() }
        gitModel.onOpenWorktree = { [weak self] in self?.openWorktree($0) }
        gitModel.onRemoveWorktree = { [weak self] in self?.removeWorktree($0) }
        statusBar.onShowGit = { [weak self] in self?.togglePanel(Self.gitPanel) }
        gitModel.onShowDiff = { [weak self] in self?.showDiff(of: $0, staged: $1) }
        gitModel.onStage = { [weak self] in self?.changeIndex($0, stage: true) }
        gitModel.onUnstage = { [weak self] in self?.changeIndex($0, stage: false) }
        gitModel.onCommit = { [weak self] in self?.commit(message: $0) }
        gitModel.onDiscard = { [weak self] in self?.discard($0) }
        gitModel.onReturnKeyboard = { [weak self] in self?.focusActivePane() }
        gitModel.onAmend = { [weak self] in self?.setAmending($0) }
        diffModel.onHide = { [weak self] in self?.hidePanel(Self.diffPanel) }
        diffModel.onToggleStaged = { [weak self] in self?.changeIndex([$0.file], stage: !$0.staged) }
        ticketsModel.onHide = { [weak self] in self?.hidePanel(Self.ticketsPanel) }
        agentsModel.onShowTicket = { [weak self] in self?.show($0) }
        agentsModel.onReview = { [weak self] in self?.openReview(of: $0, turn: $1, file: $2) }
        agentsModel.onOpenSubagent = { [weak self] in self?.openSubagent(of: $0, subagent: $1) }
        git.onChange = { [weak self] in self?.showGitStatus() }

        keepWindowButtonsCentered()
        apply(app.appearance)

        responderObservation = window.observe(\.firstResponder) { [weak self] _, _ in
            Task { @MainActor in self?.responderChanged() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Panes

    var activePane: (any Pane)? {
        layout.selected.flatMap { panes[$0.activePane] }
    }

    /// The active pane's id, as the hooks and the agents name it.
    var activePaneName: String? { layout.selected?.activePane.rawValue.uuidString }

    /// The user is looking at the active pane, if this window is in front:
    /// its agent need not call for them.
    func markActivePaneSeen() {
        guard NSApp.isActive, window?.isKeyWindow == true, let name = activePaneName,
            app?.agents.roster[name]?.needsAttention == true
        else { return }
        AgentNotifier.shared.clear(pane: name)
        app?.agents.seen(pane: name)
    }

    /// The agents that call for the user changed: the tabs, the workspaces
    /// and the strip say which.
    func agentsChanged() {
        updateTitles()
    }

    /// The active pane, when the keyboard is in it and not in a panel.
    var paneWithKeyboard: (any Pane)? {
        guard let pane = activePane, let responder = window?.firstResponder as? NSView,
            responder.isDescendant(of: pane.view)
        else { return nil }
        return pane
    }

    /// The active terminal, when the terminal itself has the keyboard and not
    /// a field of its own, such as its find bar: a field edits its own text.
    var terminalTakingEdits: TerminalPane? {
        guard let pane = activePane as? TerminalPane, window?.firstResponder === pane.keyView else { return nil }
        return pane
    }

    func pane(_ id: PaneID) -> (any Pane)? { panes[id] }

    func apply(_ appearance: Appearance) {
        ChromeColors.shared.follow(appearance)
        closingReturnsToLastTab = appearance.closingReturnsToLastTab
        tabBar.paintChrome()
        area.paintChrome()
        statusBar.paintChrome()
        // Menus, text fields and other system parts follow the theme too.
        window?.appearance = NSAppearance(named: ChromeColors.shared.isLight ? .aqua : .darkAqua)
        frameCorners.forEach { $0.needsDisplay = true }
        tabBar.font = appearance.appFont
        workspacesModel.font = appearance.appFont
        gitModel.font = appearance.appFont
        diffModel.font = appearance.appFont
        diffModel.codeFont = appearance.diffFont
        diffModel.codeColors = CodeColors(appearance, on: .panel)
        diffModel.wraps = appearance.diffWraps
        diffModel.colorsSyntax = appearance.diffColorsSyntax
        let options = GitDiff.Options(
            contextLines: appearance.diffContextLines, ignoresWhitespace: appearance.diffIgnoresWhitespace)
        if options != diffOptions {
            diffOptions = options
            loadDiff()
        }
        git.showsUntracked = appearance.gitShowsUntracked
        confirmsDiscard = appearance.gitConfirmsDiscard
        gitModel.showsMessageGuide = appearance.gitMessageGuide
        agentsModel.activityLines = appearance.agentActivityLines
        agentsModel.showsReviewCount = appearance.agentShowsReviewCount
        connectionsModel.showsSystemSchemas = appearance.connectionsShowSystemSchemas
        connectionsModel.opensCurrentDatabase = appearance.connectionsOpenCurrentDatabase
        agentsModel.font = appearance.appFont
        connectionsModel.font = appearance.appFont
        macrosModel.font = appearance.appFont
        ticketsModel.font = appearance.appFont
        ticketsModel.codeFont = appearance.diffFont
        agentsModel.clearMark = appearance.agentClearMark
        agentsModel.showsUsageBar = appearance.agentUsageBar
        agentsModel.usageColors = appearance.agentUsageColors
        area.usageRing.colors = appearance.agentUsageColors
        area.usageRing.width = appearance.agentUsageBorderWidth
        usageBorderMark = appearance.agentUsageBorder ? appearance.agentClearMark : nil
        showPaneUsage()
        area.panelColor = appearance.panelColor
        area.centerColor = appearance.backgroundColor
        // A window lets what is behind it through only when it says it is
        // not solid; one that is solid is cheaper to draw, so it stays so
        // unless asked.
        area.isTranslucent = appearance.isTranslucent
        area.blursBehind = appearance.theme.backgroundBlur
        if let window, window.isOpaque == appearance.isTranslucent {
            window.isOpaque = !appearance.isTranslucent
            window.backgroundColor = appearance.isTranslucent ? .clear : .windowBackgroundColor
            window.invalidateShadow()
        }
        statusBar.font = appearance.appFont
        for pane in panes.values { pane.apply(appearance) }
        treeViews.values.forEach { $0.paintChrome() }
        center.subviews.forEach { ($0 as? BroadcastBar)?.paintChrome() }
        showBadge()
    }

    /// How many agents call for the user, on the strip.
    private func showBadge() {
        let attention = app?.agents.roster.attention ?? [:]
        area.setBadge(
            attention.count, color: (attention.values.max() ?? .unread).color, panel: Self.agentsPanel)
    }

    /// What closing the window would cut short.
    var activeWork: [ActiveWork] { activeWork(in: layout.panes) }

    private func activeWork(in ids: [PaneID]) -> [ActiveWork] {
        ids.compactMap { id in
            guard let pane = panes[id], pane.isBusy else { return nil }
            guard let terminal = pane as? TerminalPane else { return .query }
            return .terminal(
                program: terminal.busyWith, isClaude: terminal.runsClaude,
                agent: app?.agents.roster[id.rawValue.uuidString],
                tab: layout.tab(containing: id).flatMap { panes[$0.activePane]?.title })
        }
    }

    private func makePane(
        directory: String?, startupCommand: String? = nil, runs: Bool = true, extraEnvironment: [String: String] = [:]
    ) -> PaneID {
        let id = PaneID()
        let pane = TerminalPane(
            id: id, directory: directory, appearance: app?.appearance ?? Appearance(), startupCommand: startupCommand,
            runsStartupCommand: runs, extraEnvironment: extraEnvironment)
        panes[id] = pane
        wire(pane, id)
        return id
    }

    /// Opens a query tab beside the selected one: blank, or on a saved
    /// connection (and one of its server's databases) with `text` in it, run
    /// at once when `runs` says so. That text is the app's, not the user's:
    /// closing the tab asks nothing until it is edited.
    @discardableResult
    func newQueryTab(
        connection: String? = nil, database: String? = nil, schema: String? = nil, text: String = "", runs: Bool = false
    ) -> QueryPane {
        var settings = ["text": text]
        if let connection { settings["connection"] = connection }
        if let database { settings["database"] = database }
        if let schema { settings["schema"] = schema }
        if !text.isEmpty { settings[QueryPane.uneditedKey] = "true" }
        return openQueryTab(settings, runs: runs)
    }

    /// A blank query tab that runs where the user is: where the active query
    /// tab does, or on the Connections panel's selected row, or nowhere yet.
    /// While the tree has the keyboard, its selected row comes first.
    @discardableResult
    func newQueryTabHere() -> QueryPane {
        // Only a row that can be seen.
        let place = layout.isShowing(Self.connectionsPanel) ? connectionsModel.selectedPlace : nil
        let isInTree = place != nil && keyboardPanels[Self.connectionsPanel]?.hasKeyboard == true
        if !isInTree, let settings = (activePane as? QueryPane)?.settingsForAnotherTab { return openQueryTab(settings) }
        if let place { return newQueryTab(connection: place.connection, database: place.database, schema: place.schema) }
        return newQueryTab()
    }

    @discardableResult
    private func openQueryTab(_ settings: [String: String], runs: Bool = false) -> QueryPane {
        let id = PaneID()
        let pane = QueryPane(settings: settings, appearance: app?.appearance ?? Appearance(), connections: app?.connections)
        panes[id] = pane
        wire(pane, id)
        layout.insert(Tab(pane: id))
        refresh()
        if runs { pane.runAll() }
        return pane
    }

    /// What saving a query asks; tests answer for the user.
    var queryPrompts = QueryPrompts()
    /// Asks before something is lost: the question, what would be, and the
    /// button. Tests answer.
    var confirm: @MainActor (String, String, String) -> Bool = { Confirm.ask($0, detail: $1, button: $2) }

    /// Opens a saved query in a tab on its connection and database, or brings
    /// forward the tab that has it, in whatever window. Nil when it cannot
    /// be opened.
    @discardableResult
    func openSavedQuery(_ query: SavedQuery) -> QueryPane? {
        guard let app else { return nil }
        let store = app.connections
        for window in app.allWindows(first: self) {
            if let pane = window.reveal(query: query) { return pane }
        }
        do {
            let text = try store.queries.text(of: query)
            var settings = ["connection": query.connection, "text": text, QueryPane.uneditedKey: "true"]
            if !query.database.isEmpty { settings["database"] = query.database }
            settings["schema"] = store.queries.schema(of: query)
            return openQueryTab(settings.merging(QueryPane.settings(for: query)) { $1 })
        } catch {
            queryPrompts.failed("“\(query.name)” could not be opened.", error.localizedDescription)
            store.queries.reload()
            return nil
        }
    }

    /// Brings forward the tab a saved query is open in, if this window has it.
    private func reveal(query: SavedQuery) -> QueryPane? {
        for (id, pane) in panes {
            if let pane = pane as? QueryPane, pane.file == query, reveal(id) { return pane }
        }
        return nil
    }

    /// Opens a saved query and runs all of it, with the changes its tab has.
    func runSavedQuery(_ query: SavedQuery) {
        guard let pane = openSavedQuery(query) else { return }
        // The tab may have been pointed at another server since.
        if !pane.runs(on: query.connection, database: query.database.isEmpty ? nil : query.database) {
            guard confirm(
                "Run “\(query.name)” somewhere else?",
                "Its tab is no longer on the connection and database it is saved with. It runs where the tab is now.", "Run")
            else { return }
        }
        pane.runAll()
    }

    /// Gives a saved query another name, which the tabs it is open in take
    /// too. False when it cannot have that one, once the user has been told.
    func renameSavedQuery(_ query: SavedQuery, to name: String) -> Bool {
        guard let app else { return true }
        let queries = app.connections.queries
        let failed = "“\(query.name)” could not be renamed."
        if let problem = queries.problem(renaming: query, to: name) {
            queryPrompts.failed(failed, problem)
            return false
        }
        do {
            let renamed = try queries.rename(query, to: name)
            for pane in app.allWindows(first: self).flatMap({ $0.queryPanes(of: query) }) { pane.fileWasRenamed(to: renamed) }
            // Not when a click on another row ended the typing.
            if connectionsModel.selected == ConnectionsPanelModel.path(of: query) { connectionsModel.select(renamed) }
            return true
        } catch {
            queryPrompts.failed(failed, error.localizedDescription)
            return false
        }
    }

    /// Copies a saved query's file. Changes in a tab that are not saved are
    /// not in the copy.
    func duplicateSavedQuery(_ query: SavedQuery) {
        guard let queries = app?.connections.queries else { return }
        do {
            connectionsModel.select(try queries.duplicate(query))
        } catch {
            queryPrompts.failed("“\(query.name)” could not be duplicated.", error.localizedDescription)
        }
    }

    /// Moves a saved query to the Trash once the user agrees. A tab that has
    /// it open is left with text of its own.
    func deleteSavedQuery(_ query: SavedQuery) {
        guard let app else { return }
        let panes = app.allWindows(first: self).flatMap { $0.queryPanes(of: query) }
        let detail = "Its file is moved to the Trash." + (panes.isEmpty ? "" : " The tab it is open in keeps the text.")
        guard confirm("Delete “\(query.name)”?", detail, "Delete") else { return }
        do {
            try app.connections.queries.trash(query)
            for pane in panes { pane.forgetFile() }
        } catch {
            queryPrompts.failed("“\(query.name)” could not be deleted.", error.localizedDescription)
        }
    }

    private func queryPanes(of query: SavedQuery) -> [QueryPane] {
        panes.values.compactMap { $0 as? QueryPane }.filter { $0.file == query }
    }

    /// Brings a pane of this window forward, and the window with it.
    private func reveal(_ id: PaneID) -> Bool {
        guard let tab = layout.tab(containing: id) else { return false }
        layout.select(tab.id)
        layout.update(tab.id) { $0.activate(id) }
        refresh()
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// Save in a designer or an editor tab shows what it would run.
    func saveActiveQuery(asNew: Bool = false) {
        if !asNew, let edited = activePane as? any ReviewedPane { return edited.review() }
        if !asNew, let macro = activePane as? MacroPane {
            macro.model.save()
            return
        }
        guard let pane = activePane as? QueryPane else { return NSSound.beep() }
        if pane.viewTab != nil { return asNew ? NSSound.beep() : pane.saveView() }
        if asNew { pane.saveAs(queryPrompts) } else { pane.save(queryPrompts) }
    }

    /// The connections whose tabs are being asked about, not to ask twice.
    private var disconnecting: Set<String> = []

    /// Asks about each of these panes that holds a query or a macro with unsaved
    /// changes, or a design not applied, showing it as it asks. False when
    /// the user calls it off.
    func offerToSave(_ ids: [PaneID]) -> Bool {
        for id in ids {
            let (query, edited) = (panes[id] as? QueryPane, panes[id] as? any ReviewedPane)
            let macro = panes[id] as? MacroPane
            guard query?.isEdited == true || edited?.hasUnappliedEdits == true || macro?.model.isEdited == true else { continue }
            show(id)
            if let macro, !queryPrompts.discardMacro(macro.model.title) { return false }
            if let query, !query.offerToSave(queryPrompts) { return false }
            if let edited, !queryPrompts.discardDesign(edited.editedName) { return false }
        }
        return true
    }

    /// Brings a pane into view in this window, and this window forward when
    /// another has the keyboard.
    func show(_ id: PaneID) {
        if let tab = layout.tab(containing: id), layout.selected?.id != tab.id || tab.activePane != id {
            layout.select(tab.id)
            layout.update(tab.id) { $0.activate(id) }
            refresh()
        }
        if let window, window.isVisible, !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
    }

    /// The query, designer and editor panes here on a saved connection, or on one of
    /// its databases, in the order of their tabs.
    func databasePanes(on connection: String, database: String?) -> [(id: PaneID, pane: any Pane)] {
        layout.panes.compactMap { id in
            switch panes[id] {
            case let query as QueryPane where query.runs(on: connection, database: database): (id, query)
            case let edited as any ReviewedPane where edited.isOn(connection, database: database): (id, edited)
            default: nil
            }
        }
    }

    /// Closes panes the user has been asked about. A tab goes with its last
    /// pane, but the window stays: a terminal takes the last tab's place.
    func closePanes(_ ids: [PaneID]) {
        let closing = Set(ids)
        guard !closing.isEmpty else { return }
        if layout.panes.allSatisfy(closing.contains) { newTab(directory: nil) }
        for id in ids { remove(id, remember: true) }
    }

    /// Turns off a connection, or one of its databases, once the tabs on it
    /// have closed.
    func disconnect(_ id: String, database: String?) async {
        guard let app, let connection = app.connections.saved.connection(id), disconnecting.insert(id).inserted else { return }
        defer { disconnecting.remove(id) }
        let closing = Disconnecting(
            windows: app.allWindows(first: self), connection: id, database: database, name: database ?? connection.name)
        guard await closing.closeTabs() else { return }
        if let database { connectionsModel.closeDatabase(id, database) } else { connectionsModel.disconnect(id) }
    }

    /// The tables and functions with changes nobody applied, which quitting would lose.
    var unappliedDesigns: [String] {
        layout.panes.compactMap { panes[$0] as? any ReviewedPane }.filter { $0.hasUnappliedEdits }.map { $0.editedName }
    }

    // MARK: Views

    /// New View in the Connections panel: a query tab whose Save makes a view.
    func newView(_ connection: String, database: String?, schema: String?, isMaterialized: Bool = false) {
        open(ViewTab(database: database, schema: schema, isMaterialized: isMaterialized), text: nil, on: connection)
    }

    /// Views being read for a tab, not to open two.
    private var openingViews: [(connection: String, database: String?, view: CatalogObject)] = []

    /// Opens a view's query in a tab whose Save puts it in the view, or
    /// brings forward the one it is in, in whatever window.
    func editView(_ connection: String, database: String?, _ view: CatalogObject) {
        if reveal(view: view, database: database, on: connection)
            || app?.reveal(view: view, database: database, on: connection) == true { return }
        let place = (connection: connection, database: database, view: view)
        guard let store = app?.connections, !openingViews.contains(where: { $0 == place }) else { return }
        openingViews.append(place)
        Task {
            defer { openingViews.removeAll { $0 == place } }
            do {
                let definition = try await store.withConnection(connection, database: database) {
                    try await $0.viewDefinition(of: view)
                }
                guard let driver = store.saved.connection(connection).flatMap({ store.driver(of: $0) }) else { return }
                open(
                    ViewTab(
                        name: view.name, database: database, schema: view.schema,
                        isMaterialized: view.kind == .materializedView, definition: definition),
                    text: SQLFormatter.format(definition.query, dialect: driver.dialect), on: connection)
            } catch {
                Confirm.tell("Could not read the view “\(view.name)”.", detail: ConnectionStore.describe(error))
            }
        }
    }

    /// Brings forward the tab a view is edited in, if this window has it.
    func reveal(view: CatalogObject, database: String?, on connection: String) -> Bool {
        let found = panes.first {
            guard let pane = $0.value as? QueryPane, let tab = pane.viewTab else { return false }
            return pane.savedConnectionID == connection && tab.name == view.name && tab.schema == view.schema
                && tab.database == database
        }
        return found.map { reveal($0.key) } ?? false
    }

    private func open(_ tab: ViewTab, text: String?, on connection: String) {
        var settings = ["connection": connection, "text": text ?? ""]
        settings["database"] = tab.database
        settings["schema"] = tab.schema
        openQueryTab(settings.merging(tab.settings(unedited: text)) { $1 })
    }

    // MARK: Designing tables

    /// Opens a table in a designer tab, or brings forward the one it is in,
    /// in whatever window.
    func openDesign(_ connection: String, database: String?, of table: CatalogObject) {
        let place = TablePlace(connection: connection, database: database, schema: table.schema, table: table.name)
        if reveal(design: place) || app?.reveal(design: place) == true { return }
        openDesign(place)
    }

    /// Brings forward the tab a table is designed in, if this window has it.
    func reveal(design place: TablePlace) -> Bool {
        guard let id = panes.first(where: { ($0.value as? TableDesignPane)?.model.place == place })?.key else { return false }
        return reveal(id)
    }

    /// Gives a table another name, which the designer tabs on it take too.
    /// Not while one has changes that are not applied. False when it kept
    /// its name, once the user has been told why.
    func renameTable(_ connection: String, database: String?, table: CatalogObject, to name: String) async -> Bool {
        guard let app else { return false }
        let place = TablePlace(connection: connection, database: database, schema: table.schema, table: table.name)
        func designs() -> [TableDesignModel] {
            app.allWindows(first: self).flatMap(\.panes.values).compactMap { ($0 as? TableDesignPane)?.model }
                .filter { $0.place == place }
        }
        func checkDesigns() throws {
            guard designs().contains(where: \.isEdited) else { return }
            throw DatabaseError(
                kind: .query, message: "It has changes in a designer tab that are not applied. Apply or discard them first.")
        }
        do {
            try checkDesigns()
            // Again once connected: that can take a while.
            try await app.connections.rename(connection, database: database, table: table, to: name) { _ in try checkDesigns() }
            for design in designs() { design.tableWasRenamed(to: name) }
            return true
        } catch {
            queryPrompts.failed("“\(table.name)” could not be renamed.", ConnectionStore.describe(error))
            return false
        }
    }

    /// Opens a new designer tab, whether or not the table is in another.
    func openDesign(_ place: TablePlace) {
        let id = PaneID()
        let pane = TableDesignPane(place: place, connections: app?.connections, appearance: app?.appearance ?? Appearance())
        panes[id] = pane
        wire(pane, id)
        layout.insert(Tab(pane: id))
        refresh()
    }

    /// Opens a function or a procedure in an editor tab, or brings forward the
    /// one it is in, in whatever window.
    func openRoutine(_ connection: String, database: String?, _ routine: CatalogObject) {
        let place = RoutinePlace(connection: connection, database: database, routine: routine)
        if reveal(routine: place) || app?.reveal(routine: place) == true { return }
        openRoutine(place)
    }

    /// Opens a new editor tab, whether or not the function is in another.
    private func openRoutine(_ place: RoutinePlace) {
        let id = PaneID()
        let pane = RoutinePane(place: place, connections: app?.connections, appearance: app?.appearance ?? Appearance())
        panes[id] = pane
        wire(pane, id)
        layout.insert(Tab(pane: id))
        refresh()
    }

    /// Brings forward the tab a function is edited in, if this window has it.
    func reveal(routine place: RoutinePlace) -> Bool {
        guard let id = panes.first(where: { ($0.value as? RoutinePane)?.model.place == place })?.key else { return false }
        return reveal(id)
    }

    /// New in the Connections panel: a designer for a table, an editor for a
    /// function or a procedure, a statement to fill in for anything else.
    private func create(_ connection: String, database: String?, schema: String?, kind: CatalogObject.Kind) {
        let store = app?.connections
        let capabilities = store?.saved.connection(connection).flatMap { store?.driver(of: $0) }?.capabilities
        switch kind {
        case .table where capabilities?.canDesignTables == true:
            openDesign(TablePlace(connection: connection, database: database, schema: schema))
        case .function where capabilities?.canEditRoutines == true, .procedure where capabilities?.canEditRoutines == true:
            openRoutine(
                RoutinePlace(
                    connection: connection, database: database, routine: CatalogObject(kind: kind, schema: schema, name: "")))
        case .view where capabilities != nil, .materializedView where capabilities != nil:
            newView(connection, database: database, schema: schema, isMaterialized: kind == .materializedView)
        default:
            openTemplate(connection, database: database, schema: schema, creating: kind)
        }
    }

    private var designReviewSheet: NSWindow?
    /// The designer or editor pane whose statements the sheet shows.
    private(set) var reviewedDesign: PaneID?

    private func show(_ review: TableDesignReview, of id: PaneID) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        let sheet = TableDesignReviewSheet.window(review)
        designReviewSheet = sheet
        reviewedDesign = id
        review.onClose = { [weak self] in
            guard let self, let sheet = designReviewSheet else { return }
            designReviewSheet = nil
            reviewedDesign = nil
            self.window?.endSheet(sheet)
            if sheet.isVisible { sheet.orderOut(nil) }
        }
        window.beginSheet(sheet)
    }

    /// Opens a turn of an agent's in a review tab, beside the selected tab,
    /// or brings forward the one already open on it. With a file, the review
    /// scrolls to that file's change.
    func openReview(of agentPane: String, turn id: Int, file: String?) {
        let existing = panes.first { ($0.value as? ReviewPane).map { $0.model.agentPane == agentPane && $0.model.turnID == id } == true }
        let pane: ReviewPane
        if let (paneID, found) = existing.map({ ($0.key, $0.value as! ReviewPane) }), let tab = layout.tab(containing: paneID) {
            pane = found
            layout.select(tab.id)
        } else {
            guard let agent = app?.agents.roster[agentPane], let turn = agent.turns.first(where: { $0.id == id }) else { return }
            let paneID = PaneID()
            pane = ReviewPane(
                model: ReviewModel(agentPane: agentPane, turn: turn, agentTitle: agent.title, store: app?.agents),
                appearance: app?.appearance ?? Appearance())
            panes[paneID] = pane
            wire(pane, paneID)
            layout.insert(Tab(pane: paneID))
        }
        if let file, let part = pane.model.turn.parts.first(where: { $0.files?.contains { $0.path == file } == true }) {
            pane.model.show(ReviewModel.key(root: part.root, path: file))
        }
        refresh()
    }

    /// Opens a subagent of an agent's in a tab of its own, beside the
    /// selected tab, or brings forward the one already open on it.
    func openSubagent(of agentPane: String, subagent id: String) {
        let existing = panes.first { ($0.value as? SubagentPane).map { $0.model.agentPane == agentPane && $0.model.subagent.id == id } == true }
        if let tab = existing.flatMap({ layout.tab(containing: $0.key) }) {
            layout.select(tab.id)
        } else {
            guard let agent = app?.agents.roster[agentPane], let subagent = agent.subagent(id) else { return }
            let paneID = PaneID()
            let pane = SubagentPane(
                model: SubagentModel(
                    agentPane: agentPane, subagent: subagent, agentTitle: agent.title,
                    sessionTranscript: agent.sessionTranscript(ofSubagent: id), store: app?.agents),
                appearance: app?.appearance ?? Appearance())
            panes[paneID] = pane
            wire(pane, paneID)
            layout.insert(Tab(pane: paneID))
        }
        refresh()
    }

    /// The statements that make a table, a view or a function, in a new query
    /// tab. They do not run by themselves.
    func openDDL(_ connection: String, database: String?, of object: CatalogObject) {
        guard let driver = app?.connections.saved.connection(connection)?.driver else { return }
        readDDL(connection, database: database, of: object) { [weak self] in self?.show(ddl: $0, of: object, driver: driver) }
    }

    /// Puts the same statements on the clipboard.
    func copyDDL(_ connection: String, database: String?, of object: CatalogObject) {
        readDDL(connection, database: database, of: object) { ConnectionsPanelModel.copy($0) }
    }

    private func readDDL(
        _ connection: String, database: String?, of object: CatalogObject, then use: @escaping @MainActor (String) -> Void
    ) {
        guard let store = app?.connections else { return }
        Task {
            do {
                use(try await store.ddl(connection, database: database, for: object))
            } catch {
                Confirm.tell("Could not read the DDL of “\(object.name)”.", detail: ConnectionStore.describe(error))
            }
        }
    }

    private func show(ddl: String, of object: CatalogObject, driver: String) {
        let id = PaneID()
        let pane = DDLPane(
            name: object.name, ddl: ddl, driver: driver, connections: app?.connections, appearance: app?.appearance ?? Appearance())
        panes[id] = pane
        wire(pane, id)
        layout.insert(Tab(pane: id))
        refresh()
    }

    /// A table from the Connections panel: its first rows, in a new query tab.
    func openTable(_ connection: String, database: String?, schema: String?, table: String) {
        guard let saved = app?.connections.saved.connection(connection),
            let dialect = app?.connections.driver(of: saved)?.dialect
        else { return NSSound.beep() }
        newQueryTab(
            connection: connection, database: database, schema: schema,
            text: QueryText.preview(schema: schema, table: table, in: dialect), runs: true)
    }

    /// New in one of the Connections panel's folders: a statement to fill
    /// in, in a new query tab. It does not run by itself.
    func openTemplate(_ connection: String, database: String?, schema: String?, creating kind: CatalogObject.Kind) {
        guard let saved = app?.connections.saved.connection(connection),
            let driver = app?.connections.driver(of: saved),
            let text = driver.template(
                creating: kind,
                named: QueryText.qualified(
                    "new_\(kind.rawValue.replacingOccurrences(of: " ", with: "_"))", schema: schema, in: driver.dialect))
        else { return NSSound.beep() }
        newQueryTab(connection: connection, database: database, schema: schema, text: text)
    }

    /// Puts a new pane in a tab of its own, beside the selected one.
    func open(_ pane: any Pane) {
        let id = PaneID()
        panes[id] = pane
        wire(pane, id)
        layout.insert(Tab(pane: id))
        refresh()
    }

    private func wire(_ pane: any Pane, _ id: PaneID) {
        pane.onTitleChange = { [weak self] in self?.updateTitles() }
        pane.onDirectoryChange = { [weak self] in
            self?.updateStatusBar()
            self?.updateWorkspaces()
        }
        pane.onClose = { [weak self] in self?.remove(id) }
        if let query = pane as? QueryPane {
            query.onRan = { [weak self] in self?.connectionsModel.reveal($0, database: $1, named: $2, current: $3) }
            query.onNeedsNames = { [weak self] in self?.connectionsModel.reveal($0, database: $1, named: [], current: $2) }
        }
        if let macro = pane as? MacroPane {
            macro.model.onTry = { [weak self, weak model = macro.model] in
                if let model { self?.tryMacro($0, from: model) }
            }
            macro.model.mayDiscard = { [weak self] in
                self?.confirm("Discard the changes to “\($0)”?", "You can’t undo this.", "Discard") ?? false
            }
            macro.model.onNamesNeeded = { [weak self] in
                self?.connectionsModel.reveal($0, database: $1, named: [], current: nil)
            }
        }
        if let edited = pane as? any ReviewedPane {
            edited.onReview = { [weak self] in self?.show($0, of: id) }
        }
        if let names = (pane as? RoutinePane)?.model.names ?? (pane as? TableDesignPane)?.model.names {
            names.onNeeded = { [weak self] in self?.connectionsModel.reveal($0, database: $1, named: [], current: nil) }
        }
        if let review = pane as? ReviewPane {
            review.model.send = { [weak self, weak review] text, submits in
                guard let pane = review?.model.agentPane else { return false }
                return self?.app?.paste(text, intoPane: pane, submitting: submits) ?? false
            }
            review.model.resume = { [weak self] in await self?.app?.resume(session: $0) ?? false }
        }
        guard let pane = pane as? TerminalPane else { return }
        pane.onOpenDirectory = { [weak self] path in self?.newTab(directory: path) }
        pane.onSplit = { [weak self] axis, command in
            guard let self, let tab = layout.selected, tab.panes.contains(id) else { return }
            // The click made it so, but that is noted a moment later.
            layout.update(tab.id) { $0.activate(id) }
            split(axis, startupCommand: command)
        }
        pane.onNotification = { [weak self, weak pane] title, body in
            guard let self, let pane else { return }
            // The user is looking at the pane, where the program has told them.
            if NSApp.isActive, window?.isKeyWindow == true, paneWithKeyboard === pane { return }
            AgentNotifier.shared.postProgram(
                title: title, body: body, tab: pane.title, pane: id.rawValue.uuidString
            ) { [weak self] name in
                NSApp.activate(ignoringOtherApps: true)
                self?.app?.reveal(pane: name)
            }
        }
        // Claude writes paths from where it works, often not the shell's folder.
        pane.engine.setLinkResolver { [weak self] link, shell in
            let agent = self?.app?.agents.roster[id.rawValue.uuidString]?.directory
            return LocalLink.resolve(link, in: [agent, shell].compactMap { $0 })
        }
        // Back at a prompt, or gone: either way no Claude runs there now.
        pane.onPromptStarted = { [weak self] in self?.app?.agents.forget(pane: id) }
        pane.onTerminate = { [weak self] in self?.app?.agents.forget(pane: id) }
        pane.onCommandChange = { [weak self, weak pane] in
            guard let self, let pane else { return }
            commandChanged(in: id, pane)
        }
    }

    // MARK: Broadcast

    private func makeBroadcastBar() -> BroadcastBar {
        let bar = BroadcastBar(frame: .zero)
        bar.onSend = { [weak self] line in self?.broadcastLine(line) }
        bar.onControl = { [weak self] byte in
            self?.eachTarget { $0.send(text: String(UnicodeScalar(byte))) }
        }
        bar.onKey = { [weak self] event in self?.eachTarget { $0.engine.type(event) } }
        bar.onToggle = { [weak self] id in self?.toggleTarget(id) }
        bar.onLiveChange = { [weak self] live in self?.updateBroadcast { $0.isLive = live } }
        bar.onClose = { [weak self] in self?.closeBroadcastBar() }
        bar.onOlder = { [weak self] draft in
            var line: String?
            self?.updateBroadcast { line = $0.older(than: draft) }
            return line
        }
        bar.onNewer = { [weak self] in
            var line: String?
            self?.updateBroadcast { line = $0.newer() }
            return line
        }
        return bar
    }

    /// Changes the selected tab's broadcast, without drawing it again.
    private func updateBroadcast(_ change: (inout Broadcast) -> Void) {
        guard let id = layout.selectedTab else { return }
        var broadcast = broadcasts[id] ?? Broadcast()
        change(&broadcast)
        broadcasts[id] = broadcast
        showBroadcast()
    }

    /// The selected tab's terminal panes, in order.
    private func terminalPanes(of tab: Tab) -> [(id: PaneID, pane: TerminalPane)] {
        tab.panes.compactMap { id in (panes[id] as? TerminalPane).map { (id, $0) } }
    }

    /// The bar and the panes' chips, as the selected tab's broadcast says.
    private func showBroadcast() {
        guard let tab = layout.selected else { return }
        let terminals = terminalPanes(of: tab)
        guard var broadcast = broadcasts[tab.id], broadcast.isOpen else {
            terminals.forEach { $0.pane.broadcastChip = nil }
            return
        }
        broadcast.keep(only: terminals.map(\.id))
        broadcasts[tab.id] = broadcast
        var shown: [BroadcastBar.Pane] = []
        for (index, terminal) in terminals.enumerated() {
            let isTarget = broadcast.isTarget(terminal.id)
            terminal.pane.broadcastChip = (index + 1, terminal.pane.title, isTarget)
            terminal.pane.onBroadcastChipClick = { [weak self] in self?.toggleTarget(terminal.id) }
            shown.append(.init(id: terminal.id, number: index + 1, title: terminal.pane.title, isTarget: isTarget))
        }
        broadcastBar.show(shown, live: broadcast.isLive)
    }

    private func toggleTarget(_ id: PaneID) {
        updateBroadcast { $0.toggle(id) }
    }

    /// Runs `body` on each pane the selected tab's bar sends to; a beep when there is none.
    private func eachTarget(_ body: (TerminalPane) -> Void) {
        guard let tab = layout.selected, let broadcast = broadcasts[tab.id] else { return }
        let targets = terminalPanes(of: tab).filter { broadcast.isTarget($0.id) }
        guard !targets.isEmpty else { return NSSound.beep() }
        targets.forEach { body($0.pane) }
    }

    private func broadcastLine(_ line: String) {
        updateBroadcast { $0.sent(line) }
        eachTarget { $0.send(text: line + "\r") }
    }

    /// Opens the selected tab's broadcast bar and gives it the keyboard; a
    /// second time, while the bar has it, closes the bar.
    func toggleBroadcastBar() {
        guard let tab = layout.selected, !isHeldBySheet else { return }
        if broadcasts[tab.id]?.isOpen == true {
            if broadcastBar.hasKeyboard {
                closeBroadcastBar()
            } else {
                broadcastBar.takeKeyboard()
            }
            return
        }
        broadcasts[tab.id, default: Broadcast()].isOpen = true
        refresh()
        broadcastBar.takeKeyboard()
    }

    private func closeBroadcastBar() {
        guard let id = layout.selectedTab else { return }
        broadcasts[id]?.isOpen = false
        refresh()
    }

    /// Whether the selected tab's broadcast bar is open.
    var isBroadcastBarOpen: Bool { layout.selectedTab.flatMap { broadcasts[$0]?.isOpen } ?? false }

    /// Clears the panes the bar sends to, when the bar has the keyboard.
    func clearBroadcastTargets() -> Bool {
        guard broadcastBar.hasKeyboard else { return false }
        eachTarget { $0.clear() }
        return true
    }

    /// Pastes into the panes the bar sends to, when the bar has the
    /// keyboard in live mode. In line mode the field takes the paste.
    func pasteToBroadcastTargets() -> Bool {
        guard broadcastBar.hasKeyboard, let id = layout.selectedTab, broadcasts[id]?.isLive == true else {
            return false
        }
        if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            eachTarget { $0.engine.paste(text: text) }
        }
        return true
    }

    /// A command started or ended. One that ended in a tab out of view
    /// marks the tab, until the tab is shown.
    private func commandChanged(in id: PaneID, _ pane: TerminalPane) {
        let shown = layout.tab(containing: id)?.id == layout.selectedTab
        let mark = shown ? nil : pane.command.outcome
        if unseenCommands[id] != mark {
            unseenCommands[id] = mark
            updateTitles()
        } else {
            showCommandStatus()
            // A program started or ended: the workspace's line says so.
            updateWorkspaces()
        }
    }

    /// The active pane's command in the status bar, and the clock that counts it up.
    private func showCommandStatus() {
        let pane = activePane as? TerminalPane
        // Claude's time counts from its conversation, which `/clear` starts again.
        let conversation = activePaneName.flatMap { app?.agents.roster[$0]?.sessionStarted }
        statusBar.show(command: pane?.command.summary(now: Date(), program: pane?.busyWith, runningSince: conversation))
        let running = if case .running = pane?.command.phase { true } else { false }
        if running, commandClock == nil {
            commandClock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.showCommandStatus() }
            }
        } else if !running {
            commandClock?.invalidate()
            commandClock = nil
        }
    }

    /// Opens the directory of the pane that has the keyboard in Finder.
    func openActiveDirectoryInFinder() {
        guard let directory = activePane?.currentDirectory else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: directory, isDirectory: true))
    }

    func split(_ axis: SplitAxis, startupCommand: String? = nil) {
        guard let tab = layout.selected else { return }
        let new = makePane(directory: activePane?.currentDirectory, startupCommand: startupCommand)
        layout.update(tab.id) { $0.splitActivePane(along: axis, adding: new) }
        refresh()
    }

    func closeActivePane() {
        guard let tab = layout.selected, let pane = panes[tab.activePane] else { return }
        if let detail = ActiveWork.warning(activeWork(in: [tab.activePane])) {
            guard confirm("Close this pane?", detail, "Close") else { return }
        }
        guard offerToSave([tab.activePane]) else { return }
        remove(tab.activePane, remember: true)
    }

    /// Takes a pane out of its tab. The tab goes with its last pane, and the
    /// window with its last tab. A tab the user closed is remembered, to be
    /// reopened; one whose shell ended by itself is not.
    func remove(_ id: PaneID, remember: Bool = false) {
        guard let tab = layout.tab(containing: id) else { return }
        guard tab.panes.count > 1 else {
            removeTab(tab.id, remember: remember)
            return
        }
        layout.update(tab.id) { $0.close(id) }
        panes.removeValue(forKey: id)?.terminate()
        unseenCommands[id] = nil
        refresh()
    }

    func focusNeighbor(offset: Int) {
        guard let tab = layout.selected, tab.panes.count > 1 else { return }
        layout.update(tab.id) { $0.activate($0.neighbor(offset: offset)) }
        focusActivePane()
        // The pane is already the active one when the keyboard reaches it,
        // so nothing else would move the mark, or the tab's title.
        updateTitles()
    }

    func focusActivePane() {
        guard let pane = activePane, !isHeldBySheet else { return }
        window?.makeFirstResponder(pane.keyView)
    }

    /// Follows the keyboard: the pane that takes it becomes its tab's active pane.
    private func responderChanged() {
        // The broadcast bar may have taken the keyboard, or given it back.
        showFocusRings()
        guard let responder = window?.firstResponder as? NSView, let tab = layout.selected,
            let id = tab.panes.first(where: { panes[$0].map { responder.isDescendant(of: $0.view) } ?? false }),
            id != tab.activePane
        else { return }
        layout.update(tab.id) { $0.activate(id) }
        updateTitles()
    }

    // MARK: Tabs

    /// `startupCommand` is typed at the first prompt, and run unless `runs` is false.
    /// `extraEnvironment` is for its shell alone.
    func newTab(
        directory: String?, startupCommand: String? = nil, runs: Bool = true, extraEnvironment: [String: String] = [:]
    ) {
        layout.insert(
            Tab(
                pane: makePane(
                    directory: directory, startupCommand: startupCommand, runs: runs, extraEnvironment: extraEnvironment)))
        refresh()
    }

    func selectTab(offset: Int) {
        layout.selectNeighbor(offset: offset)
        refresh()
    }

    /// Shows the tab at a position in the tab bar, from 0.
    func showTab(at position: Int) {
        guard layout.tabs.indices.contains(position) else {
            NSSound.beep()
            return
        }
        layout.selectTab(at: position)
        refresh()
    }

    func showLastTab() { showTab(at: layout.tabs.count - 1) }

    private func closeTab(_ id: TabID) {
        guard let tab = layout.tab(id) else { return }
        if let detail = ActiveWork.warning(activeWork(in: tab.panes)) {
            guard confirm("Close this tab?", detail, "Close") else { return }
        }
        guard offerToSave(tab.panes) else { return }
        removeTab(id, remember: true)
    }

    private func removeTab(_ id: TabID, remember: Bool = false) {
        if remember, let closed = closedTab(id) { app?.remember(closed) }
        guard let tab = layout.remove(id, toLastUsed: closingReturnsToLastTab) else { return }
        broadcasts[id] = nil
        tab.panes.forEach {
            panes.removeValue(forKey: $0)?.terminate()
            unseenCommands[$0] = nil
        }
        treeViews.removeValue(forKey: id)?.removeFromSuperview()
        if layout.allTabs.isEmpty {
            window?.close()
        } else {
            refresh()
        }
    }

    // MARK: Saving and restoring

    /// The window as it is now, to open the same way after a restart. Nil
    /// for a window with nothing in it.
    /// The panes restored with a Claude session to resume, as they were saved.
    private var resuming: [PaneID: SavedState.Pane] = [:]
    private var resumeDeadline = Date.distantPast

    /// `logging` is for the save at quit: the ones made while running would
    /// fill the log.
    func snapshot(logging: Bool = true) -> SavedState.Window? {
        guard let window, !layout.allTabs.isEmpty else { return nil }
        let saved = layout.panes.map { savedPane($0, logging: logging) }
        let frame = window.frame
        return SavedState.Window(
            frame: .init(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
            layout: layout, panes: saved, ticket: ticketsModel.shown?.listed)
    }

    /// A pane as it is now, as a save writes it down.
    private func savedPane(_ id: PaneID, logging: Bool) -> SavedState.Pane {
        let integration = ShellIntegration.standard
        let pane = panes[id]
        // A session file is only believed while something runs in the
        // pane: a Claude that was killed leaves its file behind.
        let running = (pane as? TerminalPane)?.hasForegroundJob == true
        let found = integration.claudeSession(inPane: id.rawValue.uuidString)
        let session = running ? found : nil
        // A pane just restored has not got its Claude back yet. Until
        // it has, or has had the time to, it is saved as it was: a
        // crash right after a launch must not lose the sessions.
        if let was = resuming[id] {
            if session == nil, Date() < resumeDeadline { return was }
            resuming[id] = nil
        }
        if logging {
            integration.log(
                "quit pane=\(id.rawValue.uuidString) job=\(running) session=\(found?.id ?? "none") "
                    + "directory=\(pane?.currentDirectory ?? "none")")
        }
        return SavedState.Pane(
            id: id, directory: pane?.currentDirectory, claudeSession: session, kind: pane?.savedKind,
            settings: pane?.savedSettings)
    }

    /// A tab about to close, as it would be saved, to reopen later.
    private func closedTab(_ id: TabID) -> ClosedTab? {
        guard let workspace = layout.workspaces.first(where: { $0.tabs.contains { $0.id == id } }),
            let index = workspace.tabs.firstIndex(where: { $0.id == id })
        else { return nil }
        let tab = workspace.tabs[index]
        var transcripts: [PaneID: String] = [:]
        for id in tab.panes {
            transcripts[id] = (panes[id] as? TerminalPane)?.historyToReopen
        }
        return ClosedTab(
            tab: tab, panes: tab.panes.map { savedPane($0, logging: false) }, workspace: workspace.id, index: index,
            transcripts: transcripts)
    }

    /// Puts a closed tab back: in its workspace at its place when this
    /// window still has that workspace, else in the one shown, with each
    /// pane in its directory and Claude resumed.
    func reopen(_ closed: ClosedTab) {
        let ownWorkspace = layout.workspaces.contains { $0.id == closed.workspace }
        if ownWorkspace { layout.selectWorkspace(closed.workspace) }
        layout.insert(closed.tab, at: ownWorkspace ? min(closed.index, layout.tabs.count) : nil)
        layout.select(closed.tab.id)
        for id in closed.tab.panes {
            let was = closed.pane(id)
            ShellIntegration.standard.log(
                "reopen pane=\(id.rawValue.uuidString) session=\(was?.claudeSession ?? "none") "
                    + "typing=\(was?.resumeCommand ?? "nothing")")
            let pane = restoredPane(id, was, replaying: closed.transcripts[id])
            panes[id] = pane
            wire(pane, id)
            if let was, was.claudeSession != nil { resuming[id] = was }
        }
        resumeDeadline = max(resumeDeadline, Date().addingTimeInterval(60))
        refresh()
    }

    /// A pane made again from how it was saved.
    private func restoredPane(_ id: PaneID, _ was: SavedState.Pane?, replaying transcript: String? = nil) -> any Pane {
        if was?.kind == ReviewPane.kind,
            let review = ReviewPane(
                settings: was?.settings ?? [:], store: app?.agents, appearance: app?.appearance ?? Appearance())
        {
            return review
        }
        if was?.kind == SubagentPane.kind,
            let subagent = SubagentPane(
                settings: was?.settings ?? [:], store: app?.agents, appearance: app?.appearance ?? Appearance())
        {
            return subagent
        }
        if was?.kind == QueryPane.kind {
            return QueryPane(
                settings: was?.settings ?? [:], appearance: app?.appearance ?? Appearance(),
                connections: app?.connections)
        }
        if was?.kind == TableDesignPane.kind,
            let design = TableDesignPane(
                settings: was?.settings ?? [:], connections: app?.connections, appearance: app?.appearance ?? Appearance())
        {
            return design
        }
        if was?.kind == RoutinePane.kind,
            let routine = RoutinePane(
                settings: was?.settings ?? [:], connections: app?.connections, appearance: app?.appearance ?? Appearance())
        {
            return routine
        }
        if was?.kind == MacroPane.kind {
            return MacroPane(
                settings: was?.settings ?? [:], store: app?.macros, connections: app?.connections, appearance: app?.appearance ?? Appearance())
        }
        if was?.kind == DDLPane.kind,
            let ddl = DDLPane(
                settings: was?.settings ?? [:], connections: app?.connections, appearance: app?.appearance ?? Appearance())
        {
            return ddl
        }
        // A pane saved as a kind this build does not know, by a later one,
        // comes back as a shell in its place so the tabs and splits stay as
        // they were.
        if let kind = was?.kind {
            ShellIntegration.standard.log("launch pane=\(id.rawValue.uuidString) unknown kind=\(kind)")
        }
        let appearance = app?.appearance ?? Appearance()
        return TerminalPane(
            id: id, directory: was?.directory, appearance: appearance,
            startupCommand: was?.kind == nil ? was?.resumeCommand : nil, replaying: transcript,
            history: transcript == nil && app?.historySetting.isOn == true ? app?.history.replay(id.rawValue.uuidString) : nil)
    }

    /// Fills a new window from a saved one: its workspaces, tabs and splits,
    /// each pane in the directory it was in, and Claude resumed where a
    /// session was running. Returns false, doing nothing, when there is
    /// nothing to restore.
    @discardableResult
    func restore(_ saved: SavedState.Window) -> Bool {
        guard let app, panes.isEmpty, !saved.layout.allTabs.isEmpty else { return false }
        var restored = saved.layout
        // An edge the saved window has no dock for keeps this window's.
        for (edge, dock) in layout.docks where restored.docks[edge] == nil { restored.docks[edge] = dock }
        restored.docks = Self.arranged(restored.docks, app.panels)
        layout = restored
        if let ticket = saved.ticket { ticketsModel.restore(ticket) }
        showDocks()

        for id in layout.panes {
            let was = saved.pane(id)
            ShellIntegration.standard.log(
                "launch pane=\(id.rawValue.uuidString) session=\(was?.claudeSession ?? "none") "
                    + "transcript=\(was?.claudeTranscript ?? "none") typing=\(was?.resumeCommand ?? "nothing")")
            let pane = restoredPane(id, was)
            panes[id] = pane
            wire(pane, id)
            if let was, was.claudeSession != nil { resuming[id] = was }
        }
        resumeDeadline = Date().addingTimeInterval(60)
        giveHiddenTabsTheirSize()
        refresh()
        window?.contentView?.layoutSubtreeIfNeeded()
        return true
    }

    // MARK: Workspaces

    /// Adds a workspace with one tab and shows it.
    func newWorkspace(directory: String?) {
        layout.addWorkspace()
        newTab(directory: directory)
    }

    func selectWorkspace(_ id: WorkspaceID) {
        layout.selectWorkspace(id)
        refresh()
    }

    func selectWorkspace(offset: Int) {
        layout.selectWorkspaceNeighbor(offset: offset)
        refresh()
    }

    /// Shows the workspace at a place in the list, from 0. Beeps past the end.
    func showWorkspace(at position: Int) {
        guard layout.workspaces.indices.contains(position) else {
            NSSound.beep()
            return
        }
        layout.selectWorkspace(at: position)
        refresh()
    }

    private func selectTabFromPanel(_ id: TabID) {
        layout.select(id)
        refresh()
    }

    /// Moves a tab into another workspace; the window keeps showing what it
    /// showed, unless the move emptied that workspace.
    func moveTab(_ id: TabID, toWorkspace target: WorkspaceID, at index: Int? = nil) {
        layout.move(id, toWorkspace: target, at: index)
        refresh()
    }

    /// Moves a tab into a new workspace after the one in view, and shows it.
    func moveTabToNewWorkspace(_ id: TabID) {
        let target = layout.addWorkspace()
        layout.move(id, toWorkspace: target)
        layout.selectWorkspace(target)
        refresh()
    }

    func moveWorkspace(_ id: WorkspaceID, to index: Int) {
        layout.moveWorkspace(id, to: index)
        updateWorkspaces()
    }

    private func changeWorkspace(_ id: WorkspaceID, _ change: (inout Workspace) -> Void) {
        layout.updateWorkspace(id, change)
        updateWorkspaces()
        updateTitles()
    }

    /// Steps through what a panel on show lists: agents, changed files (the
    /// Git panel taking the keyboard), the rows of the connections' tree (which
    /// takes it too) or the tabs listed under the workspaces when their panel
    /// is up, workspaces otherwise. With more than one of those on show, the
    /// one that has the keyboard, which it keeps; when none has it, the first
    /// in reading order: left dock, right dock, bottom.
    func stepThroughPanel(offset: Int) {
        let order = [
            DockPlace(.left), DockPlace(.left, .lower), DockPlace(.right), DockPlace(.right, .lower), DockPlace(.bottom),
        ]
        let shown = layout.shownPanels
        let stepping = order.compactMap { shown[$0] }.filter { keyboardPanels[$0] != nil }
        let focused = stepping.first { keyboardPanels[$0]?.hasKeyboard == true }
        // Going to an agent or a tab gives its pane the keyboard.
        defer { focused.flatMap { keyboardPanels[$0] }?.takeKeyboard() }
        switch focused ?? stepping.first {
        case Self.agentsPanel:
            if let agent = agentsModel.neighbor(offset: offset) {
                app?.reveal(pane: agent.paneID)
            }
        case Self.gitPanel:
            // The file list takes the keyboard and moves as the arrow keys
            // move it, showing each file's diff.
            gitModel.onTakeKeyboard()
            _ = gitModel.press(offset > 0 ? .down : .up)
        case Self.connectionsPanel:
            keyboardPanels[Self.connectionsPanel]?.takeKeyboard()
            connectionsModel.move(by: offset)
        case Self.macrosPanel:
            keyboardPanels[Self.macrosPanel]?.takeKeyboard()
            macrosModel.move(by: offset)
        case Self.workspacesPanel:
            layout.selectListedTab(offset: offset)
            refresh()
        default:
            selectWorkspace(offset: offset)
        }
    }

    func renameWorkspace(_ id: WorkspaceID, to title: String) {
        layout.renameWorkspace(id, to: title)
        updateWorkspaces()
    }

    /// Opens the Workspaces panel with the selected workspace's title ready
    /// to type over.
    func beginRenamingWorkspace() {
        if !layout.isShowing(Self.workspacesPanel) { togglePanel(Self.workspacesPanel) }
        workspacesModel.editing = layout.selectedWorkspace
    }

    func closeSelectedWorkspace() { closeWorkspace(layout.selectedWorkspace) }

    /// Closes a workspace and every tab in it. The only workspace is the
    /// window: closing it closes the window.
    func closeWorkspace(_ id: WorkspaceID) {
        guard let workspace = layout.workspace(id) else { return }
        guard layout.workspaces.count > 1 else {
            window?.performClose(nil)
            return
        }
        if let detail = ActiveWork.warning(activeWork(in: workspace.panes)) {
            guard confirm("Close \(workspace.title)?", detail, "Close") else { return }
        }
        // Asking may show a tab of a workspace out of view; the user goes back to theirs.
        let shown = layout.selectedWorkspace
        guard offerToSave(workspace.panes) else { return }
        if shown != id { layout.selectWorkspace(shown) }
        layout.removeWorkspace(id)
        for tab in workspace.tabs {
            tab.panes.forEach { panes.removeValue(forKey: $0)?.terminate() }
            treeViews.removeValue(forKey: tab.id)?.removeFromSuperview()
        }
        refresh()
    }

    // MARK: Docks

    /// Whether a panel's shortcut gives it the keyboard before it hides it.
    /// The Git, Connections and Macros panels have keys of their own. The others only
    /// need it to be the one stepped through, when there is a choice.
    private func shortcutGivesKeyboard(to panel: String, byClick: Bool) -> Bool {
        if panel == Self.gitPanel { return true }
        guard !byClick, keyboardPanels[panel] != nil else { return false }
        if panel == Self.connectionsPanel || panel == Self.macrosPanel { return true }
        return layout.isShowing(panel)
            && layout.shownPanels.values.contains { $0 != panel && keyboardPanels[$0] != nil }
    }

    /// The panels turned off, or gone with their plugin.
    private var absentPanels: Set<String> { app?.panels.absent ?? [] }

    /// Turns a panel that is about to be opened back on, so that its shortcut
    /// or a click that needs it never does nothing. False when it is gone.
    private func bringBack(_ panel: String) -> Bool {
        app?.panels.set(panel, on: true)
        return !absentPanels.contains(panel)
    }

    private func showPanel(_ panel: String) {
        guard bringBack(panel) else { return }
        layout.showPanel(panel)
        showDocks()
    }

    /// Takes panels turned off out of the docks, and puts back those turned on.
    func panelsChanged() {
        let gone = layout.shownPanels.values.filter(absentPanels.contains)
        gone.forEach { layout.hidePanel($0) }
        showDocks()
        // A panel taken away with the keyboard leaves it with the window.
        if !gone.isEmpty, window?.firstResponder === window { focusActivePane() }
    }

    /// Shows a panel where it lives, or hides it when it is on show. A
    /// shortcut may give it the keyboard first; a click on its button does
    /// that for the Git panel only.
    func togglePanel(_ panel: String, byClick: Bool = false) {
        guard bringBack(panel) else { return }
        if shortcutGivesKeyboard(to: panel, byClick: byClick), let view = keyboardPanels[panel],
            let place = layout.place(of: panel), let dock = layout.docks[place.edge]
        {
            switch dock.shortcutStep(for: panel, panelHasKeyboard: view.hasKeyboard) {
            case .showWithKeyboard:
                layout.togglePanel(panel)
                showDocks()
                view.takeKeyboard()
                return
            case .takeKeyboard:
                view.takeKeyboard()
                return
            case .hide:
                break
            }
        }
        layout.togglePanel(panel)
        showDocks()
        focusActivePane()
    }

    func hidePanel(_ panel: String) {
        layout.hidePanel(panel)
        showDocks()
        focusActivePane()
    }

    /// Moves a panel to another place, as dragging its button does.
    func movePanel(_ panel: String, to place: DockPlace, at index: Int) {
        layout.movePanel(panel, to: place, at: index, without: absentPanels)
        showDocks()
    }

    // MARK: History

    /// Undoes the last move in the side panels.
    func goBack() { travel { $0.goBack($1) } }

    /// Makes the move again that was undone last.
    func goForward() { travel { $0.goForward($1) } }

    private func travel(_ step: (inout PanelHistory<AnyHashable>, (String, AnyHashable) -> Bool) -> Bool) {
        // On a copy, as a panel may look at the history while it goes.
        var traveled = history
        if step(&traveled, go) { history = traveled }
    }

    /// Takes a panel to a place, and shows it if it was hidden. False when
    /// that changes nothing on screen, or the panel is turned off.
    private func go(_ panel: String, to place: AnyHashable) -> Bool {
        guard !absentPanels.contains(panel), let model = historyPanels[panel] else { return false }
        let isShown = layout.isShowing(panel)
        if isShown, model.isAt(place) { return false }
        guard model.go(to: place) else { return false }
        guard !isShown else { return true }
        showPanel(panel)
        // The panel it took the place of may have had the keyboard.
        if window?.firstResponder === window { focusActivePane() }
        return true
    }

    /// Draws the docks as the model has them, and tells the panels that
    /// mark what is on show.
    private func showDocks() {
        area.show(layout.docks(without: absentPanels))
        agentsModel.showsDetail = layout.isShowing(Self.agentDetailPanel)
        let showsDiff = layout.isShowing(Self.diffPanel)
        gitModel.shown = showsDiff ? diffModel.subject.map { ($0.file.path, $0.staged) } : nil
    }

    // MARK: Diffs and the index

    /// Shows a file's change in the right dock: the staged one, or the one
    /// in the working tree.
    func showDiff(of file: GitFile, staged: Bool) {
        guard let root = git.status?.root else { return }
        let subject = DiffPanelModel.Subject(root: root, file: file, staged: staged)
        if diffModel.subject != subject {
            diffModel.subject = subject
            diffModel.diff = nil
        }
        showPanel(Self.diffPanel)
        loadDiff()
    }

    private func loadDiff() {
        guard let subject = diffModel.subject else { return }
        let options = diffOptions
        Task.detached(priority: .userInitiated) { [weak self] in
            let diff = GitDiff.load(subject.file, staged: subject.staged, options: options, in: subject.root) ?? GitDiff()
            await self?.loaded(diff, for: subject, options: options)
        }
    }

    private func loaded(_ diff: GitDiff, for subject: DiffPanelModel.Subject, options: GitDiff.Options) {
        // An answer asked with the settings as they were is not shown.
        guard diffModel.subject == subject, options == diffOptions else { return }
        if diffModel.diff != diff { diffModel.diff = diff }
    }

    /// The repository changed: the diff on show is asked for again. When the
    /// file's change has moved between the index and the working tree, as
    /// after staging it, the diff follows it there.
    private func followDiff() {
        guard var subject = diffModel.subject, let status = git.status, status.root == subject.root else { return }
        if let file = status.files.first(where: { $0.path == subject.file.path }) {
            subject.file = file
            let has = (staged: file.staged != nil, unstaged: file.unstaged != nil)
            if subject.staged, !has.staged, has.unstaged { subject.staged = false }
            if !subject.staged, !has.unstaged, has.staged { subject.staged = true }
        }
        diffModel.subject = subject
        if layout.isShowing(Self.diffPanel) {
            gitModel.shown = (subject.file.path, subject.staged)
            loadDiff()
        }
    }

    /// Stages files' changes or takes them out of the index, off the main
    /// thread. Git's refusal is shown in the Git panel.
    private func changeIndex(_ files: [GitFile], stage: Bool) {
        guard let root = git.status?.root, !files.isEmpty else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let refusal = stage ? Git.stage(files, in: root) : Git.unstage(files, in: root)
            await self?.indexChanged(refusal)
        }
    }

    private func indexChanged(_ refusal: String?) {
        gitModel.problem = refusal
        git.refresh()
    }

    /// Commits what is staged in the repository on show, off the main
    /// thread: hooks may take their time. The message is kept when git
    /// refuses, with what it said shown in the panel.
    private func commit(message: String) {
        guard let root = git.status?.root, !gitModel.isCommitting else { return }
        let amend = gitModel.isAmending
        if amend, git.status?.canAmendLastCommit != true { return }
        gitModel.isCommitting = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let refusal = Git.commit(message: message, amend: amend, in: root)
            await self?.committed(message, refusal)
        }
    }

    private func committed(_ message: String, _ refusal: String?) {
        gitModel.isCommitting = false
        gitModel.problem = refusal
        if refusal == nil {
            gitModel.isAmending = false
            amendedMessage = nil
            // What was typed while the hooks ran belongs to the next commit.
            if gitModel.message == message { gitModel.message = "" }
        }
        git.refresh()
    }

    /// The last commit's message, as put in the box when amending was turned on.
    private var amendedMessage: String?

    /// Turns amending on or off. On, an empty box gets the last commit's
    /// message to edit; off, that message goes again unless it was changed.
    private func setAmending(_ on: Bool) {
        gitModel.isAmending = on
        guard let root = git.status?.root else { return }
        if on {
            guard gitModel.message.isEmpty else { return }
            Task.detached(priority: .userInitiated) { [weak self] in
                let last = Git.lastCommitMessage(in: root)
                await self?.fillAmendMessage(last)
            }
        } else {
            if let amendedMessage, gitModel.message == amendedMessage { gitModel.message = "" }
            amendedMessage = nil
        }
    }

    private func fillAmendMessage(_ last: String?) {
        guard gitModel.isAmending, gitModel.message.isEmpty, let last else { return }
        gitModel.message = last
        amendedMessage = last
    }

    /// Throws away files' changes in the working tree, once the user says so.
    /// Tracked files go back to what is staged; untracked ones go to the Trash.
    private func discard(_ files: [GitFile]) {
        let files = files.filter { !$0.isConflicted && $0.unstaged != nil }
        guard let root = git.status?.root, !files.isEmpty, !isHeldBySheet else { return }
        let untracked = files.filter(\.isUntracked).count
        let tracked = files.count - untracked
        let title = files.count == 1
            ? (untracked == 1 ? "Move “\(files[0].path)” to the Trash?" : "Discard the changes to “\(files[0].path)”?")
            : "Discard the changes to \(files.count) files?"
        var detail: [String] = []
        if tracked > 0 { detail.append(tracked == 1 && files.count == 1 ? "The change can't be undone. What is staged stays." : "Changes to \(tracked) tracked \(tracked == 1 ? "file" : "files") can't be undone. What is staged stays.") }
        if untracked == 1, files.count == 1 { detail.append("It can be put back from the Trash.") }
        if untracked > 0, files.count > 1 { detail.append("\(untracked) untracked \(untracked == 1 ? "file goes" : "files go") to the Trash.") }
        if confirmsDiscard {
            guard Confirm.ask(title, detail: detail.joined(separator: " "), button: untracked == files.count ? "Move to Trash" : "Discard") else { return }
        }
        gitModel.selection = []
        Task.detached(priority: .userInitiated) { [weak self] in
            let refusal = Git.discard(files, in: root)
            await self?.indexChanged(refusal)
        }
    }

    /// Pushes the branch of the repository on show, off the main thread.
    /// A branch with no upstream is published, once the user says where.
    /// Never forces. What went wrong is shown in the Git panel.
    func push() {
        guard !isHeldBySheet, !gitModel.isPushing else { return }
        guard let status = git.status, let branch = status.branch else {
            Confirm.tell("Nothing to push.", detail: git.status == nil ? "This is not a git repository." : "HEAD is not on a branch.")
            return
        }
        let root = status.root
        if status.upstreamIsRebasedAway {
            guard confirmForcePush(branch: branch, upstream: status.upstream ?? "its upstream") else { return }
            gitModel.isPushing = true
            gitModel.problem = nil
            Task.detached(priority: .userInitiated) { [weak self] in
                let problem = Git.forcePush(in: root)
                await self?.pushed(problem)
            }
            return
        }
        var remote: String?
        if status.upstream == nil {
            guard let chosen = publishRemote(for: branch, in: root) else { return }
            remote = chosen
        } else if status.ahead == 0 {
            NSSound.beep()
            return
        }
        gitModel.isPushing = true
        gitModel.problem = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let problem = Git.push(in: root, publishingTo: remote)
            await self?.pushed(problem)
        }
    }

    private static let forcePushConfirmedKey = "git.forcePushConfirmed"

    /// Asks before the first forced push, until the user says not to ask again.
    private func confirmForcePush(branch: String, upstream: String) -> Bool {
        if UserDefaults.standard.bool(forKey: Self.forcePushConfirmedKey) { return true }
        let alert = NSAlert.ttyrant()
        alert.messageText = "Force push \(branch)?"
        alert.informativeText =
            "It was rebased, so it replaces what \(upstream) has. That loses nothing: every commit there is in the branch as an equal change. If someone pushes to it before this does, the push is refused."
        alert.addButton(withTitle: "Force Push")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Do not ask again"
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: Self.forcePushConfirmedKey)
        }
        return true
    }

    /// Fetches, then rebases the branch of the repository on show onto the
    /// remote's main branch, off the main thread. Never stashes; a conflict
    /// is undone and named in the Git panel.
    func rebase() {
        guard !isHeldBySheet, !gitModel.isRebasing else { return }
        guard let status = git.status, status.branch != nil else {
            Confirm.tell("Nothing to rebase.", detail: git.status == nil ? "This is not a git repository." : "HEAD is not on a branch.")
            return
        }
        guard let base = status.base else {
            Confirm.tell("Nothing to rebase onto.", detail: "This is the main branch, or the remote has no default branch (origin/HEAD).")
            return
        }
        let root = status.root
        gitModel.isRebasing = true
        gitModel.problem = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let problem = Git.rebase(in: root, onto: base)
            await self?.rebased(problem)
        }
    }

    private func rebased(_ problem: String?) {
        gitModel.isRebasing = false
        gitModel.problem = problem
        git.refresh()
    }

    /// Fetches, then fast-forwards the branch of the repository on show to
    /// its upstream, off the main thread. Never merges or rebases: what
    /// stands in the way is shown in the Git panel.
    func pull() {
        guard !isHeldBySheet, !gitModel.isPulling else { return }
        guard let status = git.status, status.branch != nil else {
            Confirm.tell("Nothing to pull.", detail: git.status == nil ? "This is not a git repository." : "HEAD is not on a branch.")
            return
        }
        guard status.upstream != nil else {
            Confirm.tell("\(status.headName) has no upstream.", detail: "Publish it first, or set one with git branch --set-upstream-to.")
            return
        }
        let root = status.root
        gitModel.isPulling = true
        gitModel.problem = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let problem = Git.pull(in: root)
            await self?.pulled(problem)
        }
    }

    private func pulled(_ problem: String?) {
        gitModel.isPulling = false
        gitModel.problem = problem
        git.refresh()
    }

    /// Asks where a branch with no upstream goes. Nil when the user cancels
    /// or there is no remote to go to.
    private func publishRemote(for branch: String, in root: String) -> String? {
        let remotes = Git.remotes(in: root)
        guard let first = remotes.first else {
            Confirm.tell("\(branch) has nowhere to go.", detail: "The repository has no remote.")
            return nil
        }
        let alert = NSAlert.ttyrant()
        alert.addButton(withTitle: "Publish")
        alert.addButton(withTitle: "Cancel")
        var picker: NSPopUpButton?
        if remotes.count > 1 {
            alert.messageText = "Publish \(branch)?"
            alert.informativeText = "It is pushed under its own name and tracked from then on."
            let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26), pullsDown: false)
            popUp.addItems(withTitles: remotes)
            popUp.selectItem(withTitle: remotes.contains("origin") ? "origin" : first)
            alert.accessoryView = popUp
            picker = popUp
        } else {
            alert.messageText = "Publish \(branch) to \(first)?"
            alert.informativeText = "It is pushed under its own name and tracked from then on."
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return picker?.titleOfSelectedItem ?? first
    }

    /// Fetches the repository on show from its remotes, off the main
    /// thread, then reads its status again. With no repository it only
    /// refreshes.
    func fetch() {
        guard let root = git.status?.root else {
            git.refresh()
            return
        }
        guard !gitModel.isFetching else { return }
        gitModel.isFetching = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let problem = Git.fetch(in: root)
            await self?.fetched(problem)
        }
    }

    private func fetched(_ problem: String?) {
        gitModel.isFetching = false
        gitModel.problem = problem
        git.refresh()
    }

    private func pushed(_ problem: String?) {
        gitModel.isPushing = false
        gitModel.problem = problem
        git.refresh()
    }

    /// The left dock as it is now, for a new window to start with.
    var docksState: [DockEdge: Dock] { layout.docks }

    /// Hands a tab and its running panes over, for another window to adopt.
    /// A window left with no tabs closes.
    func detach(_ id: TabID) -> (tab: Tab, panes: [PaneID: any Pane])? {
        guard let tab = layout.remove(id) else { return nil }
        // A tab moved to another window leaves its broadcast bar behind.
        broadcasts[id] = nil
        var moved: [PaneID: any Pane] = [:]
        for paneID in tab.panes {
            guard let pane = panes.removeValue(forKey: paneID) else { continue }
            pane.releaseOwner()
            (pane as? TerminalPane)?.broadcastChip = nil
            pane.view.removeFromSuperview()
            moved[paneID] = pane
        }
        treeViews.removeValue(forKey: id)?.removeFromSuperview()
        if layout.allTabs.isEmpty {
            window?.close()
        } else {
            refresh()
        }
        return (tab, moved)
    }

    func adopt(_ tab: Tab, panes moved: [PaneID: any Pane], at index: Int? = nil) {
        for (id, pane) in moved {
            panes[id] = pane
            wire(pane, id)
        }
        layout.insert(tab, at: index)
        refresh()
    }

    // MARK: Drawing the layout

    /// Lays out the tabs behind the selected one whose terminals are about to
    /// draw their history, so that it is wrapped at the right width at once.
    /// Each is in the window for that, as split views need one; it is not on
    /// screen yet.
    private func giveHiddenTabsTheirSize() {
        window?.contentView?.layoutSubtreeIfNeeded()
        for tab in layout.allTabs where tab.id != layout.selectedTab {
            guard terminalPanes(of: tab).contains(where: \.pane.isReplaying) else { continue }
            let tree = treeViews[tab.id] ?? makeTreeView(for: tab.id)
            tree.render(tab.root) { [panes] in panes[$0]?.view }
            placeInCenter(tree, bar: false)
            tree.layoutSubtreeIfNeeded()
        }
    }

    /// Makes the window match the layout model.
    private func refresh() {
        guard let tab = layout.selected else { return }
        layout.noteShown()
        let tree = treeViews[tab.id] ?? makeTreeView(for: tab.id)
        tree.render(tab.root) { [panes] in panes[$0]?.view }

        placeInCenter(tree, bar: broadcasts[tab.id]?.isOpen == true)
        tab.panes.forEach { panes[$0]?.viewDidAttach() }
        focusActivePane()
        updateTitles()
    }

    /// Which pane typing goes to, marked only where there is a choice, and
    /// on none while the broadcast bar has the keyboard: typing goes to the
    /// panes the bar picks then, not to the one used last.
    private func showFocusRings() {
        area.panelWithKeyboard = keyboardPanels.first { $0.value.hasKeyboard }?.key
        guard let tab = layout.selected else { return }
        let barHasKeyboard = broadcasts[tab.id]?.isOpen == true && broadcastBar.hasKeyboard
        for id in tab.panes {
            panes[id]?.showsFocus = tab.panes.count > 1 && id == tab.activePane && !barHasKeyboard
        }
    }

    /// The selected tab's panes, over its broadcast bar when that is open.
    private func placeInCenter(_ tree: SplitTreeView, bar showsBar: Bool) {
        let wanted: [NSView] = showsBar ? [tree, broadcastBar] : [tree]
        center.subviews.filter { !wanted.contains($0) }.forEach { $0.removeFromSuperview() }
        let barHeight = showsBar ? BroadcastBar.height : 0
        let treeFrame = NSRect(
            x: 0, y: barHeight, width: center.bounds.width, height: max(center.bounds.height - barHeight, 0))
        if tree.superview !== center || tree.frame != treeFrame {
            tree.frame = treeFrame
            if tree.superview !== center { center.addSubview(tree) }
        }
        guard showsBar else { return }
        broadcastBar.frame = NSRect(x: 0, y: 0, width: center.bounds.width, height: barHeight)
        broadcastBar.autoresizingMask = [.width, .maxYMargin]
        if broadcastBar.superview !== center { center.addSubview(broadcastBar) }
    }

    private func makeTreeView(for id: TabID) -> SplitTreeView {
        let tree = SplitTreeView(frame: center.bounds)
        tree.onRatioChange = { [weak self] path, ratio in
            self?.layout.update(id) { $0.setRatio(ratio, at: path) }
        }
        treeViews[id] = tree
        return tree
    }

    private func updateTitles() {
        // The tab in view has nothing left to tell.
        layout.selected?.panes.forEach { unseenCommands[$0] = nil }
        tabBar.update(items: tabItems(), selected: layout.selectedTab)
        showBadge()
        window?.title = activePane?.title ?? "TTYrant"
        // Which pane types go to is marked only where there is a choice.
        showFocusRings()
        showBroadcast()
        updateStatusBar()
        updateWorkspaces()
    }

    private func tabItems() -> [TabBarItem] {
        let attention = app?.agents.roster.attention ?? [:]
        func calls(_ tab: Tab) -> Attention? { tab.panes.compactMap { attention[$0.rawValue.uuidString] }.max() }
        return layout.tabs.map {
            TabBarItem(
                id: $0.id, title: panes[$0.activePane]?.title ?? "Shell", kind: kind(of: $0), attention: calls($0),
                command: commandMark(of: $0))
        }
    }

    /// How a command ended in one of a tab's panes while it was out of view, a failure first.
    private func commandMark(of tab: Tab) -> CommandOutcome? {
        tab.panes.compactMap { unseenCommands[$0] }.max()
    }

    func updateWorkspaces() {
        let roster = app?.agents.roster
        let attention = roster?.attention ?? [:]
        let keybindings = app?.keybindings
        let items = layout.workspaces.enumerated().map { position, workspace in
            var item = WorkspacesPanelModel.Item(
                id: workspace.id, title: workspace.title, color: workspace.color, symbol: workspace.symbol,
                isCollapsed: workspace.isCollapsed == true)
            item.tabs = workspace.tabs.map { tab in
                WorkspacesPanelModel.TabRow(
                    id: tab.id, title: panelTitle(of: tab), kind: kind(of: tab),
                    attention: tab.panes.compactMap { attention[$0.rawValue.uuidString] }.max(),
                    command: commandMark(of: tab),
                    isSelected: tab.id == workspace.selectedTab)
            }
            let agents = workspace.panes.compactMap { roster?[$0.rawValue.uuidString] }
            item.working = agents.filter { $0.state == .working }.count
            item.blocked = agents.filter { $0.state == .blocked }.count
            // One waiting on its background work goes on by itself.
            item.done = agents.filter { $0.state == .done && !$0.isWaitingOnTasks }.count
            item.attention = workspace.panes.compactMap { attention[$0.rawValue.uuidString] }.max()
            (item.programs, item.hosts) = programs(in: workspace)
            if position < ActionID.showWorkspace.count {
                item.shortcut = keybindings?.chord(for: ActionID.showWorkspace[position])?.displayString
            }
            return item
        }
        if workspacesModel.items != items { workspacesModel.items = items }
        if workspacesModel.selected != layout.selectedWorkspace { workspacesModel.selected = layout.selectedWorkspace }
        let accent = layout.workspace(layout.selectedWorkspace)?.color?.nsColor
        if tabBar.accent != accent { tabBar.accent = accent }
    }

    /// The terminals whose history can be saved. One that is still being
    /// drawn from its file keeps that file.
    var historySources: [TerminalHistoryStore.Source] {
        layout.workspaces.flatMap(\.panes).compactMap { id in
            guard let pane = panes[id] as? TerminalPane, !pane.isReplaying else { return nil }
            return TerminalHistoryStore.Source(
                pane: id.rawValue.uuidString, beforePrompt: pane.runsClaude, read: pane.engine.historyReader())
        }
    }

    /// The panes with a Claude session in front, as the system sees it: the
    /// hooks have no part in it.
    var panesRunningClaude: [String] {
        layout.workspaces.flatMap(\.panes).filter { (panes[$0] as? TerminalPane)?.runsClaude == true }
            .map(\.rawValue.uuidString)
    }

    /// The programs a workspace's shells run, by name, each once, in tab
    /// order, and the hosts its `ssh` connects to. Claude is told apart as an
    /// agent, not listed here. An `ssh` whose host cannot be read is a program.
    private func programs(in workspace: Workspace) -> (names: [String], hosts: [String]) {
        var names: [String] = []
        var hosts: [String] = []
        for id in workspace.panes where app?.agents.roster[id.rawValue.uuidString] == nil {
            guard let pane = panes[id] as? TerminalPane, pane.isBusy, let name = pane.busyWith, !name.isEmpty
            else { continue }
            if name == "ssh", let host = pane.sshHost {
                if !hosts.contains(host) { hosts.append(host) }
            } else if !names.contains(name) {
                names.append(name)
            }
        }
        return (names, hosts)
    }

    /// A tab as the Workspaces panel lists it. A shell is its folder, from
    /// home, and the program it runs if any: the title the shell sets,
    /// `user@host:path`, says little more and is too long for the panel.
    private func panelTitle(of tab: Tab) -> String {
        let id = tab.activePane
        guard let pane = panes[id] as? TerminalPane, app?.agents.roster[id.rawValue.uuidString] == nil,
            let directory = pane.currentDirectory
        else { return panes[id]?.title ?? "Shell" }
        let path = Self.fromHome(directory)
        if pane.isBusy, let program = pane.busyWith, !program.isEmpty { return "\(program) · \(path)" }
        return path
    }

    /// A path with the home folder written `~`.
    nonisolated static func fromHome(_ path: String, home: String = NSHomeDirectory()) -> String {
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private func kind(of tab: Tab) -> TabBarItem.Kind {
        if app?.agents.roster[tab.activePane.rawValue.uuidString] != nil { return .agent }
        if panes[tab.activePane] is ReviewPane { return .review }
        if panes[tab.activePane] is TableDesignPane { return .design }
        if panes[tab.activePane] is RoutinePane { return .routine }
        if panes[tab.activePane] is DDLPane { return .ddl }
        if panes[tab.activePane] is MacroPane { return .macro }
        if panes[tab.activePane] is SubagentPane { return .subagent }
        guard let query = panes[tab.activePane] as? QueryPane else { return .terminal }
        return query.viewTab == nil ? .query : .view
    }

    private func updateStatusBar() {
        let directory = activePane?.currentDirectory
        statusBar.show(directory: directory)
        showCommandStatus()
        agentsModel.activePane = activePaneName
        agentsModel.tabPanes = layout.selected?.panes.map(\.rawValue.uuidString) ?? []
        agentsModel.subjectPane = (activePane as? ReviewPane)?.model.agentPane ?? (activePane as? SubagentPane)?.model.agentPane
        showAgentStatus()
        markActivePaneSeen()
        // Git is asked in the background about wherever the active pane works.
        git.track(directory: layout.selected.flatMap { workingDirectory(of: $0.activePane) })
        countWorktreePanes()
    }

    /// The active pane's agent, at the status bar's right end: its model and
    /// how full its context is.
    func showAgentStatus() {
        // An agent starting or ending in a pane changes its tab's icon.
        tabBar.update(items: tabItems(), selected: layout.selectedTab)
        // An agent may have moved into another working tree.
        git.track(directory: layout.selected.flatMap { workingDirectory(of: $0.activePane) })
        countWorktreePanes()
        let agent = activePaneName.flatMap { app?.agents.roster[$0] }
        let percent = agent?.contextPercent.map { "\(Int($0.rounded()))%" }
        let parts = [agent?.model, percent].compactMap { $0 }
        statusBar.show(agent: parts.isEmpty ? nil : parts.joined(separator: " · "))
        showPaneUsage()
    }

    /// The mark the line around an agent's pane runs toward; nil while
    /// that line is turned off.
    private var usageBorderMark: ClearMark?

    /// Draws the selected pane's agent's usage around the terminals.
    private func showPaneUsage() {
        let agent = activePaneName.flatMap { app?.agents.roster[$0] }
        area.usageRing.usage = agent.flatMap { agent in usageBorderMark.flatMap { $0.progress(agent) } }
    }

    private func showGitStatus() {
        gitModel.status = git.status
        followDiff()
        statusBar.show(branch: git.status?.headName)
        countWorktreePanes()
    }

    // MARK: Worktrees

    /// Where a pane's work happens, for git: its agent's directory when
    /// Claude runs there and is in a repository (it may have gone into
    /// another working tree while the shell stayed put), else the shell's.
    func workingDirectory(of id: PaneID) -> String? {
        if let agent = app?.agents.roster[id.rawValue.uuidString]?.directory, Self.isInRepository(agent) {
            return agent
        }
        return panes[id]?.currentDirectory
    }

    /// Whether a directory is in a git working tree: a `.git` in it or above.
    static func isInRepository(_ directory: String) -> Bool {
        var url = URL(fileURLWithPath: directory).standardizedFileURL
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return true }
            url.deleteLastPathComponent()
        }
        return false
    }

    /// The window's panes that are in a working tree of the repository on
    /// show, in the order the workspaces and tabs have them.
    private func panes(inWorktree path: String) -> [PaneID] {
        let paths = git.status?.worktrees.map(\.path) ?? [path]
        return layout.panes.filter { id in
            guard let directory = workingDirectory(of: id) else { return false }
            return GitWorktree.path(holding: directory, among: paths) == path
        }
    }

    private func countWorktreePanes() {
        var counts: [String: Int] = [:]
        for worktree in git.status?.worktrees ?? [] {
            let count = panes(inWorktree: worktree.path).count
            if count > 0 { counts[worktree.path] = count }
        }
        if gitModel.paneCounts != counts { gitModel.paneCounts = counts }
    }

    /// A sheet holds the window still: its tabs, panes and panels stay as
    /// they are until it is answered.
    var isHeldBySheet: Bool { window?.attachedSheet != nil }

    /// Removes the finished turns of the agent in the active pane, the row
    /// the Agents panel marks, or of every agent when that pane has none.
    /// It asks first, unlike the detail's own button: it may take every
    /// agent's, and the detail, where Undo is, may be hidden.
    func clearFinishedTurns() {
        guard let store = app?.agents else { return }
        let agent = activePaneName.flatMap { store.roster[$0] }
        let count = store.roster.finishedTurnCount(paneID: agent?.paneID)
        guard count > 0 else {
            NSSound.beep()
            return
        }
        let turns = count == 1 ? "1 finished turn" : "\(count) finished turns"
        let scope = agent.map { "“\($0.title)”" } ?? "all sessions"
        guard
            Confirm.ask(
                "Remove \(turns) from \(scope)?", detail: "Running turns stay. Undo, beside Turns in an agent's detail, brings its turns back.",
                button: "Remove")
        else { return }
        store.removeFinishedTurns(paneID: agent?.paneID)
    }

    /// What starts an agent, as typed at a prompt.
    var agentCommand = "claude"

    /// Asks which directory a new agent is to work in, and starts `claude`
    /// there, or in a new working tree of its repository; in a new tab or in
    /// the active pane. The app makes a working tree and its branch only when
    /// asked, and never touches a checkout that exists.
    func newAgent() {
        showAgentSheet(
            NewAgentModel(
                directory: activePane?.currentDirectory ?? NSHomeDirectory(), needsNewTab: Self.needsNewTab(activePane)))
    }

    /// Why an agent cannot start in a pane; nil when its shell is at a prompt.
    private static func needsNewTab(_ pane: (any Pane)?) -> String? {
        guard let terminal = pane as? TerminalPane else { return "This tab is not a terminal." }
        if terminal.runsClaude { return "Claude is already running in this terminal." }
        return terminal.hasForegroundJob ? "A program is running in this terminal." : nil
    }

    /// Puts the New Agent dialog on the window.
    func showAgentSheet(_ model: NewAgentModel) {
        guard let dialog = DialogSheet.show(NewAgentSheet(model: model), titled: "New Agent", on: window) else { return }
        let pane = activePane
        model.onCancel = { [weak self] in
            dialog.close()
            self?.focusActivePane()
        }
        model.onCreate = { [weak self, weak pane] directory, inNewTab in
            guard let self else { return }
            dialog.close()
            // Asked again: something may have started there in the meantime.
            if !inNewTab, let terminal = pane as? TerminalPane, Self.needsNewTab(terminal) == nil {
                terminal.run(agentCommand, in: directory)
                focusActivePane()
            } else {
                newTab(directory: directory, startupCommand: agentCommand)
            }
        }
    }

    // MARK: Connections

    /// Puts the connection dialog on the window, for a new connection or to
    /// edit the saved one with this id.
    func showConnectionSheet(editing id: String?) {
        guard let store = app?.connections else { return }
        let editing = id.flatMap { store.saved.connection($0) }
        let model = ConnectionSheetModel(
            registry: store.registry, editing: editing, taken: store.saved.connections)
        guard let dialog = DialogSheet.show(
            ConnectionSheet(model: model), titled: model.isNew ? "New Connection" : "Edit Connection", on: window)
        else { return }
        if let id { model.fillSecrets { try await store.storedSecrets(id) } }
        model.onCancel = { dialog.close() }
        model.onSave = { [weak self] connection, secrets in
            try await store.saveOnceSecretsAreKept(connection, secrets: secrets)
            dialog.close()
            self?.connectionsModel.selected = connection.id
        }
    }

    private var tableChangeSheet: NSWindow?

    /// Asks for the name of a table, a function or a procedure before
    /// truncating or dropping it.
    func showTableChangeSheet(_ id: String, database: String?, table: CatalogObject, change: TableChange) {
        guard let window, window.attachedSheet == nil, let store = app?.connections,
            let connection = store.saved.connection(id), let driver = store.driver(of: connection)
        else { return }
        let container = [database, table.schema].compactMap { $0 }.joined(separator: ".")
        let model = TableChangeModel(
            change: change, table: table,
            place: container.isEmpty ? "On \(connection.name)" : "In \(container) on \(connection.name)", driver: driver)
        model.perform = { sql, willSend in
            try await store.change(id, database: database, sql: sql, willSend: willSend)
        }
        let sheet = TableChangeSheet.window(model)
        tableChangeSheet = sheet
        model.onClose = { [weak self] in self?.closeTableChangeSheet() }
        window.beginSheet(sheet)
    }

    private func closeTableChangeSheet() {
        guard let sheet = tableChangeSheet else { return }
        tableChangeSheet = nil
        window?.endSheet(sheet)
        if sheet.isVisible { sheet.orderOut(nil) }
    }

    /// Duplicate Table in the Connections panel.
    func showTableDuplicateSheet(_ id: String, database: String?, table: CatalogObject) {
        guard let store = app?.connections,
            let connection = store.saved.connection(id), let driver = store.driver(of: connection)
        else { return NSSound.beep() }
        let container = [database, table.schema].compactMap { $0 }.joined(separator: ".")
        var taken: Set<String> = []
        if case .loaded(let nodes)? = store.catalog(id, database: database) {
            let beside = table.schema.map { schema in nodes.first { $0.name == schema }?.children ?? [] } ?? nodes
            taken = Set(beside.map { $0.name.lowercased() })
        }
        let model = TableDuplicateModel(
            table: table,
            place: container.isEmpty ? "On \(connection.name)" : "In \(container) on \(connection.name)",
            parts: driver.capabilities.duplicateParts ?? [], taken: taken)
        model.perform = { [weak self] copy, willSend in
            try await store.duplicate(id, database: database, table: table, as: copy, willSend: willSend)
            self?.connectionsModel.showTable(copy.name, id, database: database, schema: table.schema)
        }
        guard let dialog = DialogSheet.show(TableDuplicateSheet(model: model), titled: "Duplicate Table", on: window)
        else { return }
        model.onClose = { dialog.close() }
    }

    private var tableMaintenanceSheet: NSWindow?

    /// Maintenance in the Connections panel: runs at once, unless it keeps
    /// others from the table, which it asks about first.
    func maintain(_ id: String, database: String?, table: CatalogObject, _ maintenance: TableMaintenance) {
        guard let window, window.attachedSheet == nil, let store = app?.connections,
            let connection = store.saved.connection(id), let driver = store.driver(of: connection)
        else { return NSSound.beep() }
        let container = [database, table.schema].compactMap { $0 }.joined(separator: ".")
        let model = TableMaintenanceModel(
            maintenance: maintenance, table: table,
            place: container.isEmpty ? "On \(connection.name)" : "In \(container) on \(connection.name)",
            dialect: driver.dialect)
        if let warning = maintenance.warning {
            guard confirm("\(model.title)?", "\(model.place).\n\n\(warning)", maintenance.name) else { return }
        }
        model.perform = { willSend, onMessage in
            try await store.maintain(id, database: database, sql: model.sql, willSend: willSend, onMessage: onMessage)
        }
        let sheet = TableMaintenanceSheet.window(model)
        tableMaintenanceSheet = sheet
        model.onClose = { [weak self] in
            guard let self, let sheet = tableMaintenanceSheet else { return }
            tableMaintenanceSheet = nil
            self.window?.endSheet(sheet)
            if sheet.isVisible { sheet.orderOut(nil) }
        }
        window.beginSheet(sheet)
        model.run()
    }

    private var exportSheet: NSWindow?

    /// Export Table, or Export View, in the Connections panel.
    func export(_ id: String, database: String?, _ object: CatalogObject, _ export: TableExport) {
        guard let window, window.attachedSheet == nil, let store = app?.connections,
            let connection = store.saved.connection(id), let driver = store.driver(of: connection)
        else { return NSSound.beep() }
        if export == .structure { return exportStructure(id, database: database, object) }
        let model = export.wizard(
            object, database: database ?? store.ownDatabase(of: id), connection: connection.name, driver: driver
        ) {
            try await store.open(id, database: database)
        }
        let sheet = ExportWizard.window(model)
        exportSheet = sheet
        model.onClose = { [weak self] in
            guard let self, let sheet = exportSheet else { return }
            exportSheet = nil
            self.window?.endSheet(sheet)
            if sheet.isVisible { sheet.orderOut(nil) }
        }
        window.beginSheet(sheet)
    }

    /// Asks where the file goes once its text is there to be written.
    private func exportStructure(_ id: String, database: String?, _ table: CatalogObject) {
        guard let store = app?.connections, let connection = store.saved.connection(id),
            let driver = store.driver(of: connection)
        else { return }
        let name = TableExport.fileName(table, database: database ?? store.ownDatabase(of: id), driver: driver)
        Task { [weak self] in
            do {
                let ddl = try await store.ddl(id, database: database, for: table)
                guard let window = self?.window, window.attachedSheet == nil else { return NSSound.beep() }
                let panel = NSSavePanel()
                panel.allowedContentTypes = [ResultExport.sql.contentType]
                panel.nameFieldStringValue = "\(name).sql"
                panel.canCreateDirectories = true
                guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
                try Data(ddl.utf8).write(to: url, options: .atomic)
            } catch {
                Confirm.tell("Could not export the structure of “\(table.name)”.",
                    detail: error is DatabaseError ? ConnectionStore.describe(error) : error.localizedDescription)
            }
        }
    }

    func removeConnection(_ id: String) async {
        guard let app, let connection = app.connections.saved.connection(id), disconnecting.insert(id).inserted else { return }
        defer { disconnecting.remove(id) }
        let store = app.connections
        let windows = app.allWindows(first: self)
        var detail = "Its password is removed from the Keychain."
        if windows.contains(where: { !$0.databasePanes(on: id, database: nil).isEmpty }) {
            detail += " The tabs open on it are closed."
        }
        let count = store.queries.count(connection: id)
        if count > 0 {
            detail += count == 1 ? " Its saved query is moved to the Trash." : " Its \(count) saved queries are moved to the Trash."
        }
        guard confirm("Remove “\(connection.name)”?", detail, "Remove") else { return }
        let closing = Disconnecting(windows: windows, connection: id, database: nil, name: connection.name, verb: "Remove")
        guard await closing.closeTabs() else { return }
        do {
            try store.queries.trash(connection: id, named: connection.name)
        } catch {
            return queryPrompts.failed(
                "“\(connection.name)” was not removed.",
                "Its saved queries could not be moved to the Trash. \(error.localizedDescription)")
        }
        for window in windows { window.forgetFiles(of: id) }
        store.remove(id)
    }

    /// The saved queries of a connection are gone: a tab that has one open
    /// and runs elsewhere is left with text of its own.
    private func forgetFiles(of connection: String) {
        for case let pane as QueryPane in panes.values where pane.file?.connection == connection { pane.forgetFile() }
    }

    /// The terminal pane by its name, when it is in this window.
    func terminalPane(named name: String) -> TerminalPane? {
        panes.first { $0.key.rawValue.uuidString == name }?.value as? TerminalPane
    }

    /// The sessions of panes just restored, whose Claude is not back yet,
    /// each with its pane.
    var resumingSessions: [String: String] {
        var found: [String: String] = [:]
        for (id, was) in resuming where panes[id] != nil {
            if let session = was.claudeSession { found[session.lowercased()] = id.rawValue.uuidString }
        }
        return found
    }

    /// Shows a pane and gives it the keyboard. False when it is not in this window.
    func reveal(pane name: String) -> Bool {
        guard let id = panes.keys.first(where: { $0.rawValue.uuidString == name }),
            let tab = layout.tab(containing: id)
        else { return false }
        layout.select(tab.id)
        layout.update(tab.id) { $0.activate(id) }
        refresh()
        tabBar.scrollToSelected()
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// Shows a ticket in the Tickets panel, or in the browser when no plugin has tickets.
    func show(_ ticket: AgentTicket) {
        guard bringBack(Self.ticketsPanel) else { return ticket.openInBrowser() }
        ticketsModel.show(ticket)
        showPanel(Self.ticketsPanel)
    }

    /// Shows what the search found of an agent's session in the detail
    /// panel. Claude scrolls its own history, which the terminal never has,
    /// so the pane cannot be taken there.
    func show(_ found: FoundTurn) {
        showPanel(Self.agentDetailPanel)
        agentsModel.show(found)
    }

    /// Shows what the search found in a past session, now or as soon as the
    /// pane that takes the session up has its turns.
    func show(_ turn: PastTurn, in pane: String) {
        agentsModel.wait(for: turn, in: pane)
        showAwaitedTurn()
    }

    /// Called whenever an agent changes, as one does when its turns are back.
    func showAwaitedTurn() {
        if let found = agentsModel.takeAwaited() { show(found) }
    }

    /// Shows a pane with a part of its output selected. False when the pane
    /// is not in this window.
    func reveal(_ range: Range<Int>, of line: TerminalLine, in name: String) -> Bool {
        guard reveal(pane: name) else { return false }
        // A pane that was out of sight takes its size now, which can wrap
        // its lines anew: before the line is looked for, not after.
        window?.layoutIfNeeded()
        // The line may be gone since it was found: the pane is shown anyway.
        _ = terminalPane(named: name)?.engine.reveal(range, of: line)
        return true
    }

    /// Marks a pane the search led to. False when it is not in this window.
    func markFound(pane name: String, title: String, detail: String) -> Bool {
        guard let pane = panes.first(where: { $0.key.rawValue.uuidString == name })?.value else { return false }
        FoundMark.show(title: title, detail: detail, on: pane.view)
        return true
    }

    /// Shows a row of the Connections panel and gives the tree the keyboard:
    /// Return then opens a table, and Escape goes back to the pane.
    func reveal(connectionsRow path: String, under parents: [String]) {
        window?.makeKeyAndOrderFront(nil)
        showPanel(Self.connectionsPanel)
        // A panel that is gone is not shown, and went nowhere.
        guard layout.isShowing(Self.connectionsPanel) else { return }
        connectionsModel.show(path, under: parents)
        history.visit(ConnectionsPanelModel.Place(path: path, parents: parents), in: Self.connectionsPanel)
        keyboardPanels[Self.connectionsPanel]?.takeKeyboard()
    }

    /// The shown one first.
    private var workspacesToSearch: [Workspace] {
        layout.workspaces.filter { $0.id == layout.selectedWorkspace }
            + layout.workspaces.filter { $0.id != layout.selectedWorkspace }
    }

    /// How many lines the window's terminals would drop if each kept `limit`.
    func scrollbackLines(over limit: Int) -> Int {
        panes.values.reduce(0) { $0 + max(0, (($1 as? TerminalPane)?.engine.scrollbackCount ?? 0) - limit) }
    }

    /// Every terminal pane of the window for the search, the active one first.
    func searchableTerminals() -> [SearchableTerminal] {
        let active = layout.selected?.activePane
        let all = workspacesToSearch.flatMap { workspace in
            workspace.tabs.flatMap { tab in tab.panes.map { (pane: $0, workspace: workspace.title) } }
        }
        return (all.filter { $0.pane == active } + all.filter { $0.pane != active }).compactMap { id, workspace in
            guard let pane = panes[id] as? TerminalPane else { return nil }
            return SearchableTerminal(
                pane: id.rawValue.uuidString, title: pane.title, workspace: workspace, read: pane.engine.lineReader())
        }
    }

    /// Every tab of the window for the search, the shown workspace's first.
    func searchableTabs() -> [SearchableTab] {
        let attention = app?.agents.roster.attention ?? [:]
        return workspacesToSearch.flatMap { workspace in
            workspace.tabs.map { tab in
                let panes = [tab.activePane] + tab.panes.filter { $0 != tab.activePane }
                var directories: [String] = []
                for directory in panes.compactMap(workingDirectory) where !directories.contains(directory) {
                    directories.append(directory)
                }
                let calls = tab.panes.compactMap { attention[$0.rawValue.uuidString] }.max()
                return SearchableTab(
                    pane: tab.activePane.rawValue.uuidString, title: self.panes[tab.activePane]?.title ?? "Shell",
                    kind: kind(of: tab), dot: calls?.color ?? commandMark(of: tab)?.color, workspace: workspace.title,
                    directories: directories)
            }
        }
    }

    /// Goes to a working tree: to a pane that is already in it, or else to
    /// a new tab there.
    func openWorktree(_ path: String) {
        let there = panes(inWorktree: path)
        if let active = layout.selected?.activePane, there.contains(active) {
            focusActivePane()
            return
        }
        if let id = there.first, let tab = layout.tab(containing: id) {
            layout.select(tab.id)
            layout.update(tab.id) { $0.activate(id) }
            refresh()
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            NSSound.beep()
            return
        }
        newTab(directory: path)
    }

    /// Removes a working tree whose work is merged, with its branch, after
    /// asking. It stays while a pane is in it, while it has changes, and
    /// while its branch is not merged; the main one always stays.
    func removeWorktree(_ worktree: GitWorktree) {
        guard !isHeldBySheet, let main = git.status?.worktrees.first?.path, worktree.path != main,
            !gitModel.busyWorktrees.contains(worktree.path)
        else { return }
        guard worktreeIsEmpty(worktree) else { return }
        gitModel.busyWorktrees.insert(worktree.path)
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = WorktreeCleanup.plan(for: worktree, main: main)
            await self?.confirmRemoval(of: worktree, outcome, main: main)
        }
    }

    /// False, with the reason shown, while a pane of the window is in the
    /// working tree: its shell would be left in a directory that is gone.
    private func worktreeIsEmpty(_ worktree: GitWorktree) -> Bool {
        let inside = panes(inWorktree: worktree.path).count
        guard inside > 0 else { return true }
        Confirm.tell(
            "\(worktree.name) is in use.",
            detail: inside == 1 ? "Close the pane that is in it first." : "Close the \(inside) panes that are in it first.")
        return false
    }

    private func confirmRemoval(of worktree: GitWorktree, _ outcome: WorktreeCleanup.Outcome, main: String) {
        gitModel.busyWorktrees.remove(worktree.path)
        guard case .ready(let plan) = outcome else {
            if case .refused(let reason) = outcome {
                Confirm.tell("\(worktree.name) stays.", detail: reason)
            }
            return
        }
        guard worktreeIsEmpty(worktree) else { return }
        let alert = NSAlert.ttyrant()
        alert.messageText = "Remove the working tree \((plan.path as NSString).lastPathComponent)?"
        var detail = "This deletes \(plan.path)"
        if let branch = plan.branch {
            detail += " and the branch \(branch), which is merged into \(plan.base == "HEAD" ? "the main working tree's branch" : plan.base)."
        } else {
            detail += "."
        }
        alert.informativeText = detail
        if let branch = plan.branch, plan.remoteTip != nil {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Also delete \(branch) on origin"
            alert.suppressionButton?.state = .on
        }
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let deleteRemote = alert.suppressionButton?.state == .on
        gitModel.busyWorktrees.insert(worktree.path)
        Task.detached(priority: .userInitiated) { [weak self] in
            let problem = WorktreeCleanup.remove(plan, main: main, deleteRemote: deleteRemote)
            await self?.worktreeRemoved(worktree, problem)
        }
    }

    private func worktreeRemoved(_ worktree: GitWorktree, _ problem: String?) {
        gitModel.busyWorktrees.remove(worktree.path)
        if let problem { Confirm.tell("\(worktree.name) was not removed cleanly.", detail: problem) }
        git.refresh()
    }

    // MARK: TabBarDelegate

    func tabBar(_ bar: TabBarView, select id: TabID) {
        layout.select(id)
        refresh()
    }

    func tabBar(_ bar: TabBarView, close id: TabID) { closeTab(id) }

    func tabBar(_ bar: TabBarView, move id: TabID, to index: Int) {
        layout.move(id, to: index)
        updateTitles()
    }

    func tabBarNewTab(_ bar: TabBarView) { app?.perform(.newTab) }
    func tabBarGoBack(_ bar: TabBarView) { goBack() }
    func tabBarGoForward(_ bar: TabBarView) { goForward() }

    func tabBarSearchTabs(_ bar: TabBarView) { app?.searchTabs(from: self) }

    func tabBar(_ bar: TabBarView, menuFor id: TabID) -> NSMenu? {
        let menu = NSMenu()
        let move = NSMenuItem(title: "Move to Workspace", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let holder = layout.workspaces.first { $0.tabs.contains { $0.id == id } }?.id
        for workspace in layout.workspaces where workspace.id != holder {
            submenu.addItem(ActionMenuItem(title: workspace.title) { [weak self] in
                self?.moveTab(id, toWorkspace: workspace.id)
            })
        }
        if !submenu.items.isEmpty { submenu.addItem(.separator()) }
        submenu.addItem(ActionMenuItem(title: "New Workspace") { [weak self] in self?.moveTabToNewWorkspace(id) })
        move.submenu = submenu
        menu.addItem(move)
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "Close Tab") { [weak self] in self?.closeTab(id) })
        return menu
    }

    func tabBar(_ bar: TabBarView, hoverOutsideAt screenPoint: NSPoint?) {
        let target = screenPoint.flatMap(workspace(atScreenPoint:))
        let holder = layout.workspaces.first { $0.tabs.contains { tab in tab.id == bar.draggedTab } }?.id
        let shown = target == holder ? nil : target
        if workspacesModel.dropTarget != shown { workspacesModel.dropTarget = shown }
    }

    func tabBar(_ bar: TabBarView, drop id: TabID, outsideAt screenPoint: NSPoint) -> Bool {
        workspacesModel.dropTarget = nil
        guard let target = workspace(atScreenPoint: screenPoint) else { return false }
        moveTab(id, toWorkspace: target)
        return true
    }

    /// The workspace under a point on the screen in this window's
    /// Workspaces panel, when the panel is on show.
    private func workspace(atScreenPoint screenPoint: NSPoint) -> WorkspaceID? {
        guard let window, layout.isShowing(Self.workspacesPanel),
            workspacesView.window === window, window.frame.contains(screenPoint)
        else { return nil }
        var point = workspacesView.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        guard workspacesView.bounds.contains(point) else { return nil }
        if !workspacesView.isFlipped { point.y = workspacesView.bounds.height - point.y }
        return workspacesModel.workspace(at: point)
    }

    func tabBar(_ bar: TabBarView, tearOff id: TabID, at screenPoint: NSPoint) {
        // A window's only tab is the window: move it.
        guard layout.allTabs.count > 1 else {
            window?.setFrameTopLeftPoint(Self.topLeft(forTabDroppedAt: screenPoint))
            updateTitles()
            return
        }
        app?.moveTabToNewWindow(id, from: self, at: screenPoint)
    }

    func tabBar(_ bar: TabBarView, give id: TabID, to target: TabBarView, at index: Int) {
        app?.moveTab(id, from: self, toWindowOf: target, at: index)
    }

    /// The window corner that puts the first tab under a drop point.
    static func topLeft(forTabDroppedAt point: NSPoint) -> NSPoint {
        NSPoint(x: point.x - 140, y: point.y + TabBarView.height / 2)
    }

    // MARK: NSWindowDelegate

    private static let windowButtons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    /// Puts the close, minimize and zoom buttons level with the tabs, and
    /// back again each time the title bar moves them: it lays itself out
    /// again on a resize, on leaving full screen and when the window's title
    /// changes, and each time puts them back where it keeps them.
    private func keepWindowButtonsCentered() {
        guard let window else { return }
        for kind in Self.windowButtons {
            guard let button = window.standardWindowButton(kind) else { continue }
            button.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowButtonMoved), name: NSView.frameDidChangeNotification, object: button)
        }
        centerWindowButtons()
    }

    /// Moved back once the title bar's layout is done, not in the middle of
    /// it: moved then, it moves them again, back and forth. Still before the
    /// window is drawn, so they are never seen out of place.
    @objc private func windowButtonMoved(_ notification: Notification) {
        guard !windowButtonsPending else { return }
        windowButtonsPending = true
        DispatchQueue.main.async { [weak self] in
            self?.windowButtonsPending = false
            self?.centerWindowButtons()
        }
    }

    private func centerWindowButtons() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        for kind in Self.windowButtons {
            guard let button = window.standardWindowButton(kind), let holder = button.superview else { continue }
            let fromTop = TabBarView.tabCenterFromTop - button.frame.height / 2
            let y = holder.isFlipped ? fromTop : holder.bounds.height - fromTop - button.frame.height
            // Moving it says it moved: only when it is not there already.
            guard button.frame.minY != y else { continue }
            button.setFrameOrigin(NSPoint(x: button.frame.minX, y: y))
        }
    }

    func windowDidResize(_ notification: Notification) { centerWindowButtons() }
    func windowDidBecomeKey(_ notification: Notification) { markActivePaneSeen() }
    func windowDidExitFullScreen(_ notification: Notification) { centerWindowButtons() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let detail = ActiveWork.warning(activeWork) {
            guard confirm("Close this window?", detail, "Close") else { return false }
        }
        return offerToSave(layout.panes)
    }

    func windowWillClose(_ notification: Notification) {
        responderObservation = nil
        commandClock?.invalidate()
        commandClock = nil
        git.stop()
        panes.values.forEach { $0.terminate() }
        panes = [:]
        app?.windowClosed(self)
    }
}

/// Rounds one top corner of the window's frame, the part in the selected
/// tab's color that starts with the strip under the tabs: the strip does not
/// run square into the window's edge but curves down into the side border,
/// and the tab bar's color fills the corner left over.
@MainActor
final class FrameCornerView: NSView {
    enum Side { case left, right }
    static let radius: CGFloat = 10

    private let side: Side

    init(side: Side) {
        self.side = side
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // Only paint: presses go to whatever is underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Self.radius
        let path = NSBezierPath()
        switch side {
        case .left:
            path.move(to: NSPoint(x: 0, y: 0))
            path.line(to: NSPoint(x: 0, y: radius))
            path.line(to: NSPoint(x: radius, y: radius))
            path.appendArc(
                withCenter: NSPoint(x: radius, y: 0), radius: radius, startAngle: 90, endAngle: 180, clockwise: false)
        case .right:
            path.move(to: NSPoint(x: radius, y: 0))
            path.line(to: NSPoint(x: radius, y: radius))
            path.line(to: NSPoint(x: 0, y: radius))
            path.appendArc(
                withCenter: NSPoint(x: 0, y: 0), radius: radius, startAngle: 90, endAngle: 0, clockwise: true)
        }
        path.close()
        NSColor.part(.tabBar).setFill()
        path.fill()
    }
}

@MainActor
extension NSAlert {
    /// An alert with the app's icon. A build run as a bare executable, not
    /// from its bundle, otherwise shows a folder.
    static func ttyrant() -> NSAlert {
        let alert = NSAlert()
        if let icon = NSApp.applicationIconImage { alert.icon = icon }
        return alert
    }
}

@MainActor
enum Confirm {
    static func ask(_ message: String, detail: String, button: String) -> Bool {
        let alert = NSAlert.ttyrant()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Puts ssh's question about a host key it does not know to the user.
    static func trustSSHServer(_ question: String) -> Bool {
        // Its last line says to type yes or no.
        let facts = question.split(whereSeparator: \.isNewline).dropLast().joined(separator: "\n")
        return ask(
            "Trust this SSH server?",
            detail: (facts.isEmpty ? question : facts)
                + "\n\nCheck the fingerprint with whoever runs the server. If you trust it, ssh remembers the key.",
            button: "Trust")
    }

    /// Says something that has one answer.
    static func tell(_ message: String, detail: String) {
        let alert = NSAlert.ttyrant()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
