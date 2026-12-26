import AppKit
import DatabaseDriver
import GitHubAPI
import TTYrantKit
import UniformTypeIdentifiers

public enum TTYrantApp {
    /// Runs the app. Does not return.
    @MainActor
    public static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [TerminalWindowController] = []
    private(set) var closedTabs = ClosedTabs()
    private let store = KeybindingStore()
    var keybindings: Keybindings { store.keybindings }
    private let appearanceStore = AppearanceStore()
    /// Every pane's Claude session, for the Agents panel of each window.
    let agents: AgentStore
    /// The saved database connections, for the Connections panel of each window.
    let connections: ConnectionStore
    /// The saved macros, for the Macros panel of each window.
    let macros: MacroStore
    let plugins: PluginStore
    /// The accounts the user signs in to, for Settings.
    let accounts = AccountStore()
    /// The panels every window has, and which of them are off.
    let panels: PanelStore
    /// What the open terminals show, saved for the next launch when the user wants that.
    let history: TerminalHistoryStore
    let historySetting: HistorySetting
    private var ticksToHistory = 0
    private lazy var settings = SettingsWindowController(
        keybindings: store, appearance: appearanceStore, accounts: accounts, agents: agents, plugins: plugins,
        openFile: { [weak self] url in self?.openInTextEditor(url) },
        newShortcut: { [weak self] in self?.newShortcut() },
        scrollbackOver: { [weak self] limit in
            self?.controllers.reduce(0) { $0 + $1.scrollbackLines(over: limit) } ?? 0
        })
    private let searchPanel = SearchPanel()
    private lazy var links = AppLinks(AppLinks.Actions(
        showSession: { [weak self] in self?.show(session: $0) },
        showSettings: { [weak self] in self?.showSettings(page: $0) ?? false },
        showPullRequest: { [weak self] in self?.show(pullRequest: $0) },
        showTicket: { [weak self] in self?.show(ticket: $0) },
        newTab: { [weak self] in self?.newTab(in: $0, typing: $1, runs: $2) }))
    private lazy var welcome = Welcome(
        defaults: .standard, accounts: accounts, agents: agents, plugins: plugins,
        host: { [weak self] in
            guard let self, NSApp.modalWindow == nil, !links.isBusy, !searchPanel.isOpen, !Updater.shared.isShowingUpdate,
                NSApp.windows.allSatisfy({ $0.attachedSheet == nil })
            else { return nil }
            return frontController?.window
        })
    private var keyMonitor: Any?
    private var shownProblems: [String] = []
    private lazy var integration = IntegrationKeeper(integration: .standard) { [agents] in
        try agents.listen(at: ShellIntegration.standard.agentSocket)
    }
    private var hasShownIntegrationProblem = false
    /// `gitHubFallsBackToCLI` as the plugins were last told.
    private var gitHubFellBack = true
    /// The docks of the window closed last, for the next window when none is open.
    private var lastDocks: [DockEdge: Dock]?

    /// Tests hand over stores of their own.
    init(
        connections: ConnectionStore, panels: PanelStore = PanelStore(), macros: MacroStore = MacroStore(fileURL: nil),
        plugins: PluginStore = PluginStore(), agents: AgentStore? = nil,
        history: TerminalHistoryStore = TerminalHistoryStore()
    ) {
        self.history = history
        historySetting = HistorySetting(store: history)
        self.connections = connections
        self.macros = macros
        self.panels = panels
        self.plugins = plugins
        let client = accounts.client { [appearanceStore] in appearanceStore.appearance.gitHubFallsBackToCLI }
        self.agents = agents ?? AgentStore(
            defaults: .standard, archive: TurnArchive.standardDirectory, usage: UsageRecorder(), client: client)
        super.init()
    }

    override convenience init() {
        let plugins = PluginStore()
        self.init(
            connections: ConnectionStore(),
            panels: PanelStore(panels: PanelStore.builtIn(with: plugins), defaults: .standard), macros: MacroStore(),
            plugins: plugins)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setDockIcon()
        // First, as an older version left them open to other accounts.
        for folder in [ShellIntegration.standard.root, KeybindingStore.fileURL.deletingLastPathComponent()] {
            try? PrivateFiles.restrict(folder)
            Task.detached(priority: .utility) { PrivateFiles.restrictAll(in: folder) }
        }
        searchPanel.onOpened = { [weak self] in self?.markFound($0) }
        store.onChange = { [weak self] in self?.keybindingsChanged() }
        store.start()
        appearanceStore.onChange = { [weak self] in
            guard let self else { return }
            for controller in controllers { controller.apply(appearance) }
            applyDatabaseIdleTime()
            if historySetting.changed(to: appearance) { saveHistory(quitting: false) }
            agents.pullWatch.isOn = appearance.agentTellsPullRequestNews
            // Turned off, a plugin that runs must not keep the token.
            if gitHubFellBack != appearance.gitHubFallsBackToCLI {
                gitHubFellBack = appearance.gitHubFallsBackToCLI
                plugins.accountsChanged()
                agents.signInChanged()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.agents.wokeUp()
            }
        }
        appearanceStore.start()
        gitHubFellBack = appearance.gitHubFallsBackToCLI
        agents.pullWatch.isOn = appearance.agentTellsPullRequestNews
        applyDatabaseIdleTime()
        connections.start()
        macros.start()
        plugins.tokens = { [accounts, appearanceStore] in
            switch $0 {
            case .gitHub: await accounts.tokens(withFallback: appearanceStore.appearance.gitHubFallsBackToCLI)
            }
        }
        plugins.onRefused = { [accounts] account, refusal in
            switch account {
            case .gitHub: if let refusal = try? refusal.decoded(as: GitHubRefusal.self) { accounts.note(refusal) }
            }
        }
        accounts.onTokenChanged = { [plugins, agents] in
            plugins.accountsChanged()
            agents.signInChanged()
        }
        if accounts.canSignIn { agents.showSignIn = { [weak self] in _ = self?.showSettings(page: "accounts") } }
        agents.signInTrouble = { [accounts] in accounts.trouble }
        agents.tickets.signInTrouble = { [accounts, plugins] id in
            let usesGitHub = plugins.entries.first { $0.id == id }?.accounts.contains(.gitHub) == true
            return (usesGitHub ? accounts.trouble : nil) ?? plugins.signInTrouble(of: id)
        }
        agents.tickets.plugins = { [plugins] in plugins.ticketPlugins }
        agents.tickets.mark = { [plugins] id in plugins.entries.first { $0.id == id }?.mark }
        agents.tickets.isStarting = { [plugins] in plugins.isStartingTickets($0) }
        agents.tickets.onRefresh = { [weak self] ids, date in
            self?.controllers.forEach { $0.ticketsModel.refreshShown(among: ids, at: date) }
        }
        plugins.onTicketsReady = { [weak self, agents] in
            agents.tickets.retry(now: true)
            self?.controllers.forEach { $0.ticketsModel.pluginsReady() }
        }
        plugins.start()
        accounts.onSignedIn = { [weak self] place in
            // The browser is in front, and the user is done there. Activating
            // raises only the key window, so the others are raised first.
            for window in NSApp.orderedWindows.reversed() where window.isVisible && window.isOnActiveSpace {
                window.orderFrontRegardless()
            }
            if let self, place != .welcome || !welcome.bringForward() { _ = settings.show(page: "accounts") }
            NSApp.activate(ignoringOtherApps: true)
        }
        panels.onChange = { [weak self] in self?.controllers.forEach { $0.panelsChanged() } }
        SSHTunnels.shared.setTrust { question in
            await MainActor.run { Confirm.trustSSHServer(question) }
        }
        Updater.shared.isHeldBack = { [weak self] in self?.welcome.isOpen ?? false }
        Updater.shared.start()
        rebuildMenu()
        NSWindow.allowsAutomaticWindowTabbing = false
        agents.isWatched = { [weak self] pane in
            guard NSApp.isActive, let self else { return false }
            return controllers.first { $0.window?.isKeyWindow == true }?.activePaneName == pane
        }
        agents.onAttentionChange = { [weak self] in
            guard let self else { return }
            for controller in controllers { controller.agentsChanged() }
            let count = agents.roster.attention.count
            NSApp.dockTile.badgeLabel = count == 0 ? nil : "\(count)"
        }
        agents.onChange = { [weak self] in
            for controller in self?.controllers ?? [] {
                controller.showAgentStatus()
                controller.showAwaitedTurn()
            }
        }
        agents.onNeedsUser = { [weak self] agent in self?.announce(agent) }
        agents.start()
        integration.start()
        TerminalPane.beforeStart = { [weak self] in self?.integration.check() }
        // Open as the app was when it quit. The session files name the panes
        // of that run; the panes about to start will write their own.
        historySetting.start(with: appearance)
        let state = stateToRestore()
        // One a newer build wrote, for example. Its panes are not known then.
        let windowsAreUnread = state == nil && FileManager.default.fileExists(atPath: SavedState.standardURL.path)
        // Marked as not quit before any of it is opened: if restoring is
        // what brings the app down, the next launch asks first.
        if var marked = state {
            marked.endedCleanly = false
            try? marked.save()
        }
        ShellIntegration.standard.forgetClaudeSessions()
        lastDocks = state?.lastDocks
        let restored = (state?.windows ?? []).filter { restoreWindow($0) }
        if restored.isEmpty { openWindow() }
        TerminalPane.didClose = { [history] in history.remove($0.rawValue.uuidString) }
        if !historySetting.isOn {
            history.removeAll()
        } else if !windowsAreUnread {
            history.keep(only: Set(controllers.flatMap { $0.layout.panes.map(\.rawValue.uuidString) }))
        }
        // From here on the state is kept while running, so that a crash or
        // a kill costs a few seconds of changes and not the whole session.
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveState(quitting: false)
                self.ticksToHistory += 1
                if self.ticksToHistory % 6 == 0 { self.saveHistory(quitting: false) }
                self.integration.check()
                self.reportIntegrationProblem()
                self.agents.look(atPanesRunningClaude: self.controllers.flatMap(\.panesRunningClaude))
            }
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .default)
        quitOnSignals()

        // A menu item carries one shortcut. Bindings that type text, and any
        // further chord for an action, have none, so they are matched here.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let chord = KeyChord(event: event) else { return event }
            if MainActor.assumeIsolated({ ChordRecorder.shared.take(chord) }) { return nil }
            let handled = MainActor.assumeIsolated { self?.handleBindingWithoutMenuItem(chord) ?? false }
            return handled ? nil : event
        }
        bringToFront()
        reportProblems()
        reportIntegrationProblem()
        links.start()
        welcome.onClose = { [weak self] in
            self?.activeController?.focusActivePane()
            self?.reportProblems()
            self?.reportIntegrationProblem()
        }
        welcome.start()
    }

    /// Called before `applicationDidFinishLaunching` for a link that starts the app.
    func application(_ application: NSApplication, open urls: [URL]) { links.open(urls) }

    /// Puts the icon in the Dock. The Dock should find the installed app's
    /// by itself, but after the bundle is replaced it shows a blank one it
    /// has cached; the icon the system draws for the bundle is right, shape
    /// and size, so the app hands the Dock that. A build started with
    /// `swift run` has no bundle and uses the drawing it carries.
    private func setDockIcon() {
        if Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" {
            // Drawn out at full size first. Handed over as it comes, the
            // Dock takes the image's small representation and blows it up.
            let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
            let pixels = 1024
            guard
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                    bitsPerPixel: 0),
                let context = NSGraphicsContext(bitmapImageRep: bitmap)
            else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
            NSGraphicsContext.restoreGraphicsState()
            let sharp = NSImage(size: NSSize(width: 512, height: 512))
            sharp.addRepresentation(bitmap)
            NSApp.applicationIconImage = sharp
        } else if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png") {
            NSApp.applicationIconImage = NSImage(contentsOf: url)
        }
    }

    /// Makes the app the active one, in front of whatever started it. The
    /// plain `activate()` only asks, and the system says no to an app
    /// started from a terminal: it stayed behind, last in the app switcher.
    private func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        // Once more when the launch has settled; the first can come too early.
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            (NSApp.keyWindow ?? NSApp.orderedWindows.first)?.makeKeyAndOrderFront(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Windows, tabs and Claude sessions come back at the next launch, so
        // only what would be lost is asked about.
        let detail = ActiveWork.warning(
            controllers.flatMap(\.activeWork), unappliedDesigns: controllers.flatMap(\.unappliedDesigns))
        guard let detail else { return .terminateNow }
        return Confirm.ask("Quit TTYrant?", detail: detail, button: "Quit") ? .terminateNow : .terminateCancel
    }

    /// How long a query tab's connection may sit unused, from the config.
    private func applyDatabaseIdleTime() {
        let minutes = appearance.databaseIdleMinutes
        connections.idleTimeout = minutes > 0 ? .seconds(minutes * 60) : nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        agents.saveNow(synchronously: true)
        saveState(quitting: true)
        saveHistory(quitting: true)
        appearanceStore.flush()
        connections.stop()
        macros.stop()
        plugins.stopForQuit()
    }

    private var signalSources: [DispatchSourceSignal] = []

    /// Being told to stop is quitting too: Control-C on a build started
    /// from a terminal, that terminal closing, a plain `kill`, a logout.
    /// The windows are written down as at any quit, so the next launch
    /// does not take it for a crash. Nobody is asked: whoever sent the
    /// signal is not waiting for an answer.
    private func quitOnSignals() {
        for number in [SIGINT, SIGTERM, SIGHUP] {
            // The default would end the process before the source hears of it.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.saveState(quitting: true)
                    self?.saveHistory(quitting: true)
                    self?.plugins.stopForQuit()
                }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// The state written last, so that a save with nothing new writes nothing.
    private var savedState: SavedState?

    /// Writes the windows down. While running this happens every few
    /// seconds, and only when something has changed; such a state says the
    /// app did not quit, and the one written at quit says it did.
    private func saveState(quitting: Bool) {
        // Back to front, so the windows stack up again the way they were.
        let ordered = NSApp.orderedWindows.reversed().compactMap { window in
            controllers.first { $0.window === window }
        }
        let rest = controllers.filter { controller in !ordered.contains { $0 === controller } }
        let state = SavedState(
            windows: (rest + ordered).compactMap { $0.snapshot(logging: quitting) },
            docks: activeController?.docksState ?? lastDocks,
            endedCleanly: quitting)
        guard state != savedState else { return }
        do {
            try state.save()
            savedState = state
        } catch {
            NSLog("Could not save the windows: \(error)")
        }
    }

    /// Saves what is new in the terminals, every 30 seconds and at the quit.
    private func saveHistory(quitting: Bool) {
        let sources = historySetting.isOn ? controllers.flatMap(\.historySources) : []
        if quitting { historySetting.quit(saving: sources) } else { history.save(sources) }
    }

    /// The state to open with. After a crash or a kill the user is asked
    /// first: should restoring be what brings the app down, there has to be
    /// a way to start without it. A state that is turned down is kept
    /// beside the file, as a wrong click would otherwise lose it.
    private func stateToRestore() -> SavedState? {
        guard let state = SavedState.load() else { return nil }
        guard state.isFromACrash, !state.windows.isEmpty else { return state }
        let url = SavedState.standardURL
        let tabs = state.windows.reduce(0) { $0 + $1.layout.allTabs.count }
        var detail = tabs == 1 ? "One tab was open" : "\(tabs) tabs were open"
        if let saved = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            detail += " when they were last saved, at \(saved.formatted(date: .omitted, time: .standard))"
        }
        detail += ". Restoring brings them back with their directories and Claude sessions."
        let panes = state.windows.flatMap { $0.layout.panes.map(\.rawValue.uuidString) }
        if historySetting.isOn, history.hasHistory(ofAny: panes) {
            detail += " Start Fresh deletes the saved history of these terminals."
        }
        let alert = NSAlert.ttyrant()
        alert.messageText = "TTYrant did not quit last time."
        alert.informativeText = detail
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Start Fresh")
        ShellIntegration.standard.log("launch after no quit, tabs=\(tabs)")
        NSApp.activate(ignoringOtherApps: true)
        // Once more with the dialog up, as in `bringToFront`: this early in the
        // launch the first is turned down, and the dialog stays behind other apps.
        RunLoop.main.perform(inModes: [.modalPanel]) {
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                alert.window.makeKeyAndOrderFront(nil)
            }
        }
        guard alert.runModal() != .alertFirstButtonReturn else { return state }
        let aside = url.deletingLastPathComponent().appendingPathComponent("state.unrestored.json")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.copyItem(at: url, to: aside)
        ShellIntegration.standard.log("restore declined, state kept at \(aside.path)")
        return SavedState(windows: [], docks: state.lastDocks)
    }

    // MARK: Windows

    var appearance: Appearance { appearanceStore.appearance }

    func applicationDidBecomeActive(_ notification: Notification) {
        connections.queries.reload()
        agents.isInFront(true)
        controllers.first { $0.window?.isKeyWindow == true }?.markActivePaneSeen()
    }

    func applicationDidResignActive(_ notification: Notification) { agents.isInFront(false) }

    /// An agent has come to need the user while they look elsewhere. The
    /// tab, the strip and the Dock icon already say so; with the app in the
    /// background the Dock icon also hops once and a notification goes up.
    private func announce(_ agent: Agent) {
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
        AgentNotifier.shared.post(
            agent,
            open: { [weak self] pane in
                NSApp.activate(ignoringOtherApps: true)
                self?.reveal(pane: pane)
            },
            answer: { [weak self] approval, allow in
                self?.agents.answer(approval: approval, allow: allow)
                AgentNotifier.shared.clear(pane: agent.paneID)
            })
    }

    /// Keeps a tab the user closed, to reopen with cmd+shift+T.
    func remember(_ closed: ClosedTab) {
        closedTabs.remember(closed)
    }

    /// A window's panes moved, came or went: the agents list follows them.
    func panesMoved() {
        agents.setGroups(controllers.enumerated().flatMap { $1.layout.paneGroups(window: $0) })
    }

    /// Moves a tab in whichever window has it, as a drag in the Agents panel asks.
    func move(_ move: TabMove) {
        controllers.first { $0.layout.tab(move.tab) != nil }?
            .moveTab(move.tab, toWorkspace: move.workspace, at: move.index)
    }

    /// Brings an agent's pane to the front: its window, its tab, the keyboard.
    @discardableResult
    func reveal(pane id: String) -> Bool { controllers.contains { $0.reveal(pane: id) } }

    // MARK: Links

    /// The window a link's tab or search goes to. A link comes while another
    /// app is in front, when no window has the keyboard.
    private var frontController: TerminalWindowController? {
        activeController
            ?? NSApp.orderedWindows.lazy.compactMap { window in self.controllers.first { $0.window === window } }.first
    }

    /// The pane each session was resumed in last, and when: Claude takes a
    /// moment to say it has it.
    private var resumed: [String: (pane: String, at: Date)] = [:]
    /// The sessions a link is having read, so that a second click on it does
    /// not resume them twice.
    private var sessionsBeingRead: Set<String> = []

    private func reveal(anyOf panes: [String]) -> Bool {
        panes.contains { reveal(pane: $0) }
    }

    /// Shows the pane of a session, or resumes it in a new tab when no pane
    /// has it. It is not asked about first: a page would have to know the
    /// session's random id, and cannot say anything to Claude with it.
    private func show(session id: String) {
        if reveal(anyOf: agents.roster.panes(ofSession: id) + controllers.compactMap { $0.resumingSessions[id] }) { return }
        if let recent = resumed[id], Date().timeIntervalSince(recent.at) < 60, reveal(pane: recent.pane) { return }
        guard sessionsBeingRead.insert(id).inserted else { return }
        Task {
            defer { sessionsBeingRead.remove(id) }
            if let session = await agents.pastSession(id: id) {
                await start(session, at: nil)
                return
            }
            // Not from the main queue, which the dialog would hold up.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    Confirm.tell(
                        "This session can’t be resumed.",
                        detail: "TTYrant has not saved it, or Claude no longer has its transcript.")
                }
            }
        }
    }

    /// On Settings when that is in front, else on the window in use.
    private func newShortcut() {
        let inFront = NSApp.windows.first { $0.isKeyWindow && $0.windowController is SettingsWindowController }
        let window = inFront ?? (activeController ?? openWindow()).window
        window?.makeKeyAndOrderFront(nil)
        let model = CustomShortcutModel(store: store)
        guard let dialog = DialogSheet.show(CustomShortcutSheet(model: model), titled: "New Custom Shortcut", on: window)
        else { return }
        model.onClose = { dialog.close() }
    }

    private func showSettings(page: String?) -> Bool {
        if let page { return settings.show(page: page) }
        settings.show()
        return true
    }

    /// Shows the agent that opened a pull request, or else what the search
    /// has on it: past sessions, and agents that only worked on its branch.
    private func show(pullRequest url: String) {
        show(anyOf: agents.roster.panes(thatOpened: url), orSearchFor: url) { $0.opener(of: url) != nil }
    }

    /// Shows the agent that works on a ticket, or else what the search has on
    /// it. A past session is only listed, not resumed: any page can guess a
    /// ticket's key, and resuming starts Claude in the session's folder.
    private func show(ticket key: String) {
        show(anyOf: agents.roster.panes(onTicket: key), orSearchFor: key) { $0.works(onTicket: key) }
    }

    private func show(
        anyOf panes: [String], orSearchFor query: String, matching: @escaping @MainActor (SessionRecord) -> Bool
    ) {
        if reveal(anyOf: panes) { return }
        // Right after a launch the agents are not back yet; their saved
        // sessions say what they did.
        let resuming = controllers.reduce(into: [:]) { $0.merge($1.resumingSessions) { first, _ in first } }
        guard !resuming.isEmpty else { return searchFromLink(query) }
        Task {
            let sessions = await agents.pastSessions().filter { matching($0.record) }
            if !reveal(anyOf: sessions.compactMap { resuming[$0.id.lowercased()] }) { searchFromLink(query) }
        }
    }

    private func searchFromLink(_ query: String) {
        let controller = frontController ?? openWindow()
        guard !controller.isHeldBySheet else { return NSSound.beep() }
        controller.window?.makeKeyAndOrderFront(nil)
        search(for: query, over: controller)
    }

    /// The front window, or a new one when a sheet is on it: a tab could not
    /// be used under that.
    private func windowForTab() -> TerminalWindowController {
        frontController.flatMap { $0.isHeldBySheet ? nil : $0 } ?? makeWindow(topLeft: nil)
    }

    private func newTab(in folder: String, typing command: String?, runs: Bool) {
        let controller = windowForTab()
        controller.newTab(directory: folder, startupCommand: command, runs: runs)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Search

    /// Opens the search panel over everything the app has, or puts it away.
    private func toggleSearch() {
        if searchPanel.isOpen { return searchPanel.close() }
        search(for: "", over: activeController)
    }

    private func search(for query: String, over controller: TerminalWindowController?) {
        let model = SearchModel(
            prompt: "Search agents, sessions, tabs, macros, databases and output", query: query,
            sources: [
                AgentSearchSource(store: agents) { [weak self] pane, turn in
                    guard let self else { return }
                    for controller in controllers where controller.reveal(pane: pane) {
                        if let turn { controller.show(turn) }
                        return
                    }
                },
                tabSource(first: controller),
                PastSessionSearchSource(store: agents) { [weak self] in self?.resume($0, at: $1) },
                MacroSearchSource(store: macros, connections: connections) { [weak self] id in
                    guard let self else { return }
                    let controller = windowForTab()
                    controller.window?.makeKeyAndOrderFront(nil)
                    controller.showMacroSheet(id)
                },
                // Last: a server can hold many things of one name.
                DatabaseSearchSource(store: connections, showsSystemSchemas: appearance.connectionsShowSystemSchemas) {
                    [weak self] path, parents in
                    guard let self else { return }
                    (activeController ?? openWindow()).reveal(connectionsRow: path, under: parents)
                },
                OutputSearchSource(terminals: windows(first: controller).flatMap { $0.searchableTerminals() }) {
                    [weak self] pane, line, range in
                    guard let self else { return }
                    for controller in controllers where controller.reveal(range, of: line, in: pane) { return }
                },
            ])
        searchPanel.show(model, over: controller?.window)
    }

    /// Opens the search panel on the tabs alone, on the one in view.
    func searchTabs(from controller: TerminalWindowController) {
        let model = SearchModel(
            prompt: "Search tabs", sources: [tabSource(first: controller)],
            highlighting: controller.activePaneName.map { SearchResult.id(pane: $0) })
        searchPanel.show(model, over: controller.window)
    }

    /// Every window's tabs, one window's before the others'.
    private func tabSource(first: TerminalWindowController?) -> TabSearchSource {
        TabSearchSource(tabs: windows(first: first).flatMap { $0.searchableTabs() }) { [weak self] in self?.reveal(pane: $0) }
    }

    /// Every window, `first` before the others.
    func allWindows(first: TerminalWindowController) -> [TerminalWindowController] {
        [first] + controllers.filter { $0 !== first }
    }

    private func windows(first: TerminalWindowController?) -> [TerminalWindowController] {
        controllers.filter { $0 === first } + controllers.filter { $0 !== first }
    }

    /// Shows which pane a result led to: the view may not have changed.
    private func markFound(_ result: SearchResult) {
        guard let pane = result.pane else { return }
        for controller in controllers where controller.markFound(pane: pane, title: result.title, detail: result.detail) { return }
    }

    /// Resumes a past session in a new tab, in the folder it was started in:
    /// Claude finds a session only from there. One that a pane has taken up
    /// since the search began is shown instead. Either way the detail panel
    /// goes to the turn the words were found in, if they were in one.
    private func resume(_ session: AgentStore.PastSession, at turn: PastTurn?) {
        if let agent = agents.roster.agents.first(where: { $0.sessionID == session.id }) {
            for controller in controllers where controller.reveal(pane: agent.paneID) {
                if let turn { controller.show(turn, in: agent.paneID) }
                return
            }
            return
        }
        Task { await start(session, at: turn) }
    }

    /// Resumes the session of a turn under review. False when it can't be,
    /// which the user is told.
    func resume(session id: String) async -> Bool {
        guard let session = await agents.pastSession(id: id) else {
            Confirm.tell("This session can't be resumed.", detail: "Claude no longer has its transcript.")
            return false
        }
        return await start(session, at: nil)
    }

    @discardableResult
    private func start(_ session: AgentStore.PastSession, at turn: PastTurn?) async -> Bool {
        let transcript = session.transcript
        let found = await Task.detached { TranscriptStart.directory(transcript: transcript) }.value
        var isFolder: ObjCBool = false
        guard let found, FileManager.default.fileExists(atPath: found, isDirectory: &isFolder), isFolder.boolValue else {
            let place = found.map { "It was started in \(TerminalWindowController.fromHome($0)), which is gone." }
            Confirm.tell(
                "“\(session.record.title)” can't be resumed.",
                detail: place ?? "The folder it was started in is not known.")
            return false
        }
        let controller = windowForTab()
        controller.newTab(directory: found, startupCommand: "claude --resume \(session.id)")
        controller.window?.makeKeyAndOrderFront(nil)
        if let pane = controller.activePaneName {
            resumed[session.id.lowercased()] = (pane, Date())
            _ = controller.markFound(pane: pane, title: session.record.title, detail: "Resuming this session")
            if let turn { controller.show(turn, in: pane) }
        }
        return true
    }

    /// Brings the tab a view is edited in to the front, in whatever window.
    /// False when none has it open.
    func reveal(view: CatalogObject, database: String?, on connection: String) -> Bool {
        controllers.contains { $0.reveal(view: view, database: database, on: connection) }
    }

    /// Brings the tab a table is designed in to the front, in whatever
    /// window. False when none has it open.
    func reveal(design place: TablePlace) -> Bool {
        controllers.contains { $0.reveal(design: place) }
    }

    /// The same, of a function or a procedure.
    func reveal(routine place: RoutinePlace) -> Bool {
        controllers.contains { $0.reveal(routine: place) }
    }

    /// Pastes text into a pane, in whatever window, and brings it forward;
    /// with `submitting`, presses Return after it. False when the pane is gone.
    func paste(_ text: String, intoPane id: String, submitting: Bool) -> Bool {
        guard let pane = controllers.lazy.compactMap({ $0.terminalPane(named: id) }).first else { return false }
        pane.engine.paste(text: text)
        if submitting {
            // A Return in the same write as the paste's end can be taken as
            // part of the paste; a moment later it sends it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak pane] in pane?.send(text: "\r") }
        }
        reveal(pane: id)
        return true
    }

    private var activeController: TerminalWindowController? {
        controllers.first { $0.window === NSApp.keyWindow } ?? controllers.first { $0.window === NSApp.mainWindow }
    }

    /// The pane with the keyboard, when a terminal has it: not while a panel
    /// or another window does.
    private var activePane: TerminalPane? {
        controllers.first { $0.window === NSApp.keyWindow }?.paneWithKeyboard as? TerminalPane
    }

    @discardableResult
    private func openWindow(topLeft: NSPoint? = nil) -> TerminalWindowController {
        let directory = activeController?.activePane?.currentDirectory
        let controller = makeWindow(topLeft: topLeft)
        controller.newTab(directory: directory)
        return controller
    }

    /// Opens a window as it was saved. Returns false when there was nothing in it.
    private func restoreWindow(_ saved: SavedState.Window) -> Bool {
        let controller = TerminalWindowController(app: self)
        guard let window = controller.window else { return false }
        let frame = NSRect(x: saved.frame.x, y: saved.frame.y, width: saved.frame.width, height: saved.frame.height)
        // A screen that is gone takes its windows' places with it.
        let onScreen = NSScreen.screens.contains { screen in
            let shared = screen.visibleFrame.intersection(frame)
            return shared.width >= 100 && shared.height >= 50
        }
        if onScreen, frame.width >= window.minSize.width, frame.height >= window.minSize.height {
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }
        guard controller.restore(saved) else {
            window.close()
            return false
        }
        controllers.append(controller)
        panesMoved()
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// A window with no tabs yet, on screen.
    private func makeWindow(topLeft: NSPoint?) -> TerminalWindowController {
        // A new window opens with the dock as the last one had it.
        let controller = TerminalWindowController(
            app: self,
            docks: activeController?.docksState ?? lastDocks ?? TerminalWindowController.defaultDocks)
        controllers.append(controller)
        panesMoved()
        guard let window = controller.window else { return controller }
        if let topLeft {
            window.setFrameTopLeftPoint(topLeft)
        } else if let anchor = NSApp.keyWindow {
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)))
        } else if let screen = window.screen ?? NSScreen.main {
            // The first window, with nothing to go by: all the screen has.
            window.setFrame(screen.visibleFrame, display: false)
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        return controller
    }

    // MARK: Moving tabs between windows

    func moveTabToNewWindow(_ id: TabID, from source: TerminalWindowController, at screenPoint: NSPoint) {
        let size = source.window?.frame.size
        guard let (tab, panes) = source.detach(id) else { return }
        let controller = makeWindow(topLeft: TerminalWindowController.topLeft(forTabDroppedAt: screenPoint))
        if let size, let window = controller.window {
            // Keep the panes the size they were.
            let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
            window.setContentSize(window.contentRect(forFrameRect: NSRect(origin: .zero, size: size)).size)
            window.setFrameTopLeftPoint(topLeft)
        }
        controller.adopt(tab, panes: panes)
    }

    func moveTab(_ id: TabID, from source: TerminalWindowController, toWindowOf bar: TabBarView, at index: Int) {
        guard let target = controllers.first(where: { $0.tabBar === bar }), target !== source,
            let (tab, panes) = source.detach(id)
        else { return }
        target.adopt(tab, panes: panes, at: index)
        target.window?.makeKeyAndOrderFront(nil)
    }

    func windowClosed(_ controller: TerminalWindowController) {
        lastDocks = controller.docksState
        controllers.removeAll { $0 === controller }
        panesMoved()
    }

    // MARK: Actions

    /// What still works while a sheet is on the window: editing the sheet's
    /// text, and what leaves the window alone.
    private static let actionsUnderSheet: Set<ActionID> = [
        .copy, .paste, .selectAll, .lineStart, .lineEnd, .deleteLine, .previousPrompt, .nextPrompt, .newWindow,
        .openSettings, .newShortcut, .openKeybindings, .quit,
    ]

    /// What works in the search panel's field. Anything else closes the panel first.
    private static let actionsInSearch: Set<ActionID> = [
        .search, .undo, .redo, .copy, .paste, .selectAll, .lineStart, .lineEnd, .deleteLine, .previousPrompt, .nextPrompt,
    ]

    func perform(_ action: ActionID) {
        if searchPanel.isOpen, !Self.actionsInSearch.contains(action) {
            searchPanel.close()
            // The panel is what the user closed, not the pane under it.
            if action == .closePane { return }
        }
        if activeController?.isHeldBySheet == true, !Self.actionsUnderSheet.contains(action) {
            NSSound.beep()
            return
        }
        switch action {
        case .search: toggleSearch()
        case .newWindow: openWindow()
        case .newTab:
            if let controller = activeController {
                controller.newTab(directory: controller.activePane?.currentDirectory)
            } else {
                openWindow()
            }
        case .newQueryTab: (activeController ?? openWindow()).newQueryTabHere()
        case .saveQuery: activeController?.saveActiveQuery()
        case .saveQueryAs: activeController?.saveActiveQuery(asNew: true)
        case .reopenClosedTab:
            guard let closed = closedTabs.takeLatest() else {
                NSSound.beep()
                return
            }
            (activeController ?? makeWindow(topLeft: nil)).reopen(closed)
        case .nextTab: activeController?.selectTab(offset: 1)
        case .previousTab: activeController?.selectTab(offset: -1)
        case .showTab1, .showTab2, .showTab3, .showTab4, .showTab5, .showTab6, .showTab7, .showTab8:
            activeController?.showTab(at: action.tabPosition!)
        case .showLastTab: activeController?.showLastTab()
        case .newWorkspace:
            if let controller = activeController {
                controller.newWorkspace(directory: controller.activePane?.currentDirectory)
            } else {
                openWindow()
            }
        case .nextWorkspace: activeController?.stepThroughPanel(offset: 1)
        case .previousWorkspace: activeController?.stepThroughPanel(offset: -1)
        case .nextWaitingAgent:
            if let agent = agents.roster.nextWaiting(after: activeController?.activePaneName) {
                reveal(pane: agent.paneID)
            } else {
                NSSound.beep()
            }
        case .renameWorkspace: activeController?.beginRenamingWorkspace()
        case .closeWorkspace: activeController?.closeSelectedWorkspace()
        case .showWorkspace1, .showWorkspace2, .showWorkspace3, .showWorkspace4, .showWorkspace5,
            .showWorkspace6, .showWorkspace7, .showWorkspace8, .showWorkspace9:
            activeController?.showWorkspace(at: action.workspacePosition!)
        case .toggleWorkspacesPanel:
            activeController?.togglePanel(TerminalWindowController.workspacesPanel)
        case .toggleGitPanel: activeController?.togglePanel(TerminalWindowController.gitPanel)
        case .toggleAgentsPanel: activeController?.togglePanel(TerminalWindowController.agentsPanel)
        case .toggleConnectionsPanel:
            activeController?.togglePanel(TerminalWindowController.connectionsPanel)
        case .newConnection: (activeController ?? openWindow()).showConnectionSheet(editing: nil)
        case .toggleMacrosPanel: activeController?.togglePanel(TerminalWindowController.macrosPanel)
        case .newMacro: (activeController ?? openWindow()).newMacro()
        case .toggleTicketsPanel: activeController?.togglePanel(TerminalWindowController.ticketsPanel)
        case .toggleAgentDetail: activeController?.togglePanel(TerminalWindowController.agentDetailPanel)
        case .newAgent: activeController?.newAgent()
        case .clearFinishedTurns: activeController?.clearFinishedTurns()
        case .splitRight: activeController?.split(.horizontal)
        case .splitDown: activeController?.split(.vertical)
        case .openInFinder: activeController?.openActiveDirectoryInFinder()
        case .push: activeController?.push()
        case .pull: activeController?.pull()
        case .rebase: activeController?.rebase()
        case .fetch: activeController?.fetch()
        case .closePane:
            if let controller = controllers.first(where: { $0.window === NSApp.keyWindow }) {
                controller.closeActivePane()
            } else {
                NSApp.keyWindow?.performClose(nil)
            }
        case .broadcastInput: activeController?.toggleBroadcastBar()
        case .goBack: activeController?.goBack()
        case .goForward: activeController?.goForward()
        case .focusNextPane: activeController?.focusNeighbor(offset: 1)
        case .focusPreviousPane: activeController?.focusNeighbor(offset: -1)
        case .clear:
            // From the broadcast bar, every pane it sends to.
            if activeController?.clearBroadcastTargets() != true { activePane?.clear() }
        // Text views keep their own history; a terminal has none.
        case .undo: editAction({ _ in }, otherwise: Selector(("undo:")))
        case .redo: editAction({ _ in }, otherwise: Selector(("redo:")))
        case .copy: editAction({ $0.engine.copySelection() }, otherwise: #selector(NSText.copy(_:)))
        case .paste:
            if activeController?.pasteToBroadcastTargets() != true {
                editAction({ $0.engine.paste() }, otherwise: #selector(NSText.paste(_:)))
            }
        case .selectAll: editAction({ $0.engine.selectAll() }, otherwise: #selector(NSText.selectAll(_:)))
        // What a shell's line editor, and Claude's, take for these: ctrl+A,
        // ctrl+E and ctrl+U.
        case .lineStart:
            editAction({ $0.send(text: "\u{01}") }, otherwise: #selector(NSResponder.moveToBeginningOfLine(_:)))
        case .lineEnd:
            editAction({ $0.send(text: "\u{05}") }, otherwise: #selector(NSResponder.moveToEndOfLine(_:)))
        case .deleteLine:
            editAction({ $0.send(text: "\u{15}") }, otherwise: #selector(NSResponder.deleteToBeginningOfLine(_:)))
        case .find: finderAction(.showFindInterface)
        case .findNext: finderAction(.nextMatch)
        case .findPrevious: finderAction(.previousMatch)
        case .useSelectionForFind: finderAction(.setSearchString)
        // In a text field or the query editor, the keys keep their usual
        // meaning: the start and end of the text.
        case .previousPrompt:
            editAction({ if !$0.engine.scrollToPrompt(forward: false) { NSSound.beep() } },
                       otherwise: #selector(NSResponder.moveToBeginningOfDocument(_:)))
        case .nextPrompt:
            editAction({ if !$0.engine.scrollToPrompt(forward: true) { NSSound.beep() } },
                       otherwise: #selector(NSResponder.moveToEndOfDocument(_:)))
        case .about: AboutPanel.show(on: (activeController ?? openWindow()).window)
        case .checkForUpdates: Updater.shared.checkNow()
        case .newShortcut: newShortcut()
        case .openSettings: settings.show()
        case .openKeybindings:
            store.ensureFileExists()
            openInTextEditor(KeybindingStore.fileURL)
        case .quit: NSApp.terminate(nil)
        }
    }

    /// Opens a file in the app that handles plain text, not the one that
    /// claims its extension (for .json that is often Xcode).
    private func openInTextEditor(_ url: URL) {
        if let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Find goes to the terminal with the keyboard, even when its find bar has it;
    /// anything else (the query editor) gets it through the responder chain.
    private func finderAction(_ action: NSTextFinder.Action) {
        if let pane = activePane {
            pane.engine.performFind(action)
            return
        }
        // A review and a subagent's tab find for themselves. Their fields, once
        // one has the keyboard, would take the action and do nothing with it.
        if let controller = controllers.first(where: { $0.window === NSApp.keyWindow }),
            controller.paneWithKeyboard != nil || controller.window?.firstResponder === controller.window
        {
            if let pane = controller.activePane as? SubagentPane {
                pane.model.find(action)
                return
            }
            if let review = controller.activePane as? ReviewPane, review.performFind(action) { return }
        }
        let item = NSMenuItem()
        item.tag = action.rawValue
        NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: item)
    }

    /// Runs a keybinding's shell command where it says, from the active pane's directory.
    private func run(_ command: ShellCommand) {
        guard !command.command.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let controller = activeController
        let directory = controller?.activePane?.currentDirectory
        switch command.place {
        case .tab: controller?.newTab(directory: directory, startupCommand: command.command)
        case .splitRight: controller?.split(.horizontal, startupCommand: command.command)
        case .splitDown: controller?.split(.vertical, startupCommand: command.command)
        case .background:
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            Task.detached {
                let outcome = command.runInBackground(shell: shell, directory: directory)
                guard !outcome.succeeded else { return }
                await MainActor.run { self.report(command, outcome) }
            }
        }
    }

    private func report(_ command: ShellCommand, _ outcome: ShellCommand.Outcome) {
        let alert = NSAlert.ttyrant()
        alert.messageText = "“\(command.command)” failed"
        let status = outcome.status < 0 ? "It did not start." : "It ended with status \(outcome.status)."
        alert.informativeText = outcome.errorTail.isEmpty ? status : status + "\n\n" + outcome.errorTail
        if let window = NSApp.keyWindow ?? controllers.first?.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /// Edit commands go to the terminal, or to whatever else has the keyboard:
    /// the terminal's own find bar too.
    private func editAction(_ terminal: (TerminalPane) -> Void, otherwise selector: Selector) {
        if let pane = controllers.first(where: { $0.window === NSApp.keyWindow })?.terminalTakingEdits {
            terminal(pane)
        } else {
            NSApp.sendAction(selector, to: nil, from: nil)
        }
    }

    @objc private func menuItemChosen(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let action = ActionID(rawValue: name) else { return }
        perform(action)
    }

    /// Types a shortcut's text in an editor, over what is selected. False
    /// when that is no editor, or one that only shows its text. A field of
    /// one line has no use for text with a Return in it, and is left alone.
    static func type(_ text: String, into responder: NSResponder?) -> Bool {
        guard let editor = responder as? NSTextView, editor.isEditable, !editor.isFieldEditor else { return false }
        // Escape is for programs in a terminal. In a text it is a stray character.
        editor.insertText(
            text.replacingOccurrences(of: "\u{1b}", with: ""), replacementRange: NSRange(location: NSNotFound, length: 0))
        return true
    }

    /// Whether an action is Back or Forward with nothing that way in the window's history.
    static func isAtAnEnd(_ action: ActionID, of controller: TerminalWindowController?) -> Bool {
        switch action {
        case .goBack: controller?.history.canGoBack != true
        case .goForward: controller?.history.canGoForward != true
        default: false
        }
    }

    private func handleBindingWithoutMenuItem(_ chord: KeyChord) -> Bool {
        switch store.keybindings.bindings[chord] {
        case .sendText(let text):
            guard let pane = activePane else { return Self.type(text, into: NSApp.keyWindow?.firstResponder) }
            pane.send(text: text)
            return true
        case .runCommand(let command):
            run(command)
            return true
        case .action(let action):
            // The key of a dimmed menu item would go on to the terminal.
            if Self.isAtAnEnd(action, of: activeController) { return true }
            // The chord shown in the menu is left to the menu, when the menu
            // gets to see it.
            guard !actionsInMenus.contains(action) || store.keybindings.chord(for: action) != chord
                || !chord.reachesMenus
            else { return false }
            perform(action)
            return true
        case nil:
            return false
        }
    }

    // MARK: Keybindings and menus

    private func keybindingsChanged() {
        rebuildMenu()
        controllers.forEach { $0.updateWorkspaces() }
        reportProblems()
    }

    private func reportProblems() {
        // Said when the welcome dialog closes, as is the next one.
        guard !welcome.isOpen else { return }
        let problems = store.keybindings.problems
        guard problems != shownProblems else { return }
        shownProblems = problems
        guard !problems.isEmpty, let window = NSApp.keyWindow ?? controllers.first?.window else { return }
        let alert = NSAlert.ttyrant()
        alert.messageText = "Some keybindings were skipped"
        alert.informativeText = problems.joined(separator: "\n")
        alert.beginSheetModal(for: window)
    }

    /// Says once that the shell integration could not be put in place, and
    /// again only after it has worked in between. With no window open it
    /// waits for one. The errors themselves are in the log.
    private func reportIntegrationProblem() {
        guard integration.problem != nil else {
            hasShownIntegrationProblem = false
            return
        }
        guard !hasShownIntegrationProblem, !welcome.isOpen, let window = NSApp.keyWindow ?? controllers.first?.window
        else { return }
        hasShownIntegrationProblem = true
        let folder = (ShellIntegration.standard.root.path as NSString).abbreviatingWithTildeInPath
        let alert = NSAlert.ttyrant()
        alert.messageText = "Claude sessions may not show up"
        alert.informativeText = """
            TTYrant can’t set up the files it needs in \(folder). Your terminals still work, but Claude sessions \
            may be missing from the Agents panel.

            Make sure it’s a folder you can write to and that your disk isn’t full. TTYrant will keep trying.
            """
        // Nothing to see: it makes the alert wide enough for the text, which
        // AppKit would set in a narrow column.
        alert.accessoryView = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 0))
        alert.beginSheetModal(for: window)
    }

    /// The actions with a menu item, which the menu runs from its own chord.
    private var actionsInMenus: Set<ActionID> = []

    private func rebuildMenu() {
        actionsInMenus = []
        let main = NSMenu()
        main.addItem(menu("TTYrant", [.about, nil, .checkForUpdates, nil, .openSettings, .newShortcut, nil, .quit]))
        main.addItem(menu("Shell", [.newWindow, .newWorkspace, .newTab, .newQueryTab, .newConnection, .newMacro, .reopenClosedTab, .newAgent, .clearFinishedTurns, nil, .saveQuery, .saveQueryAs, nil, .splitRight, .splitDown, nil, .broadcastInput, nil, .openInFinder, .push, .pull, .rebase, .fetch, nil, .closePane]))
        main.addItem(menu("Edit", [.undo, .redo, nil, .copy, .paste, .selectAll, nil, .lineStart, .lineEnd, .deleteLine, nil, .find, .findNext, .findPrevious, .useSelectionForFind, nil, .previousPrompt, .nextPrompt, nil, .clear]))
        main.addItem(menu("View", [.search, nil, .goBack, .goForward, nil, .toggleWorkspacesPanel, .toggleGitPanel, .toggleAgentsPanel, .toggleConnectionsPanel, .toggleMacrosPanel, .toggleTicketsPanel, nil, .toggleAgentDetail]))
        main.addItem(toolsMenu())
        let window = menu(
            "Window",
            [
                .focusNextPane, .focusPreviousPane, nil, .nextTab, .previousTab, nil,
                .nextWorkspace, .previousWorkspace, .nextWaitingAgent, nil, .renameWorkspace, .closeWorkspace,
            ])
        main.addItem(window)
        NSApp.mainMenu = main
        NSApp.windowsMenu = window.submenu
    }

    /// Lists the panels, each checked while it is on. Filled as it opens.
    private func toolsMenu() -> NSMenuItem {
        let submenu = NSMenu(title: "Tools")
        submenu.delegate = self
        let item = NSMenuItem()
        item.submenu = submenu
        return item
    }

    @objc private func panelItemChosen(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        panels.set(id, on: !panels.isOn(id))
    }

    private func menu(_ title: String, _ actions: [ActionID?]) -> NSMenuItem {
        let submenu = NSMenu(title: title)
        for action in actions {
            guard let action else {
                submenu.addItem(.separator())
                continue
            }
            actionsInMenus.insert(action)
            let chord = store.keybindings.chord(for: action)
            let item = NSMenuItem(
                title: action.title, action: #selector(menuItemChosen(_:)),
                keyEquivalent: chord?.menuKeyEquivalent ?? "")
            item.keyEquivalentModifierMask = chord?.menuModifierMask ?? []
            item.target = self
            item.representedObject = action.rawValue
            submenu.addItem(item)
        }
        let item = NSMenuItem()
        item.submenu = submenu
        return item
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items = panels.available.map { panel in
            let item = NSMenuItem(title: panel.title, action: #selector(panelItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = panel.id
            item.state = panels.isOn(panel.id) ? .on : .off
            return item
        }
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// Every item stays enabled but Check for Updates…, which a build that
    /// does not update itself turns off, saving a query, whose keys go on to
    /// the terminal when no query tab is active, and Back and Forward at the
    /// ends of the history, whose keys do not; the broadcast item is
    /// checked while the selected tab's bar is open.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.representedObject as? String {
        case ActionID.broadcastInput.rawValue:
            item.state = activeController?.isBroadcastBarOpen == true ? .on : .off
        case ActionID.saveQuery.rawValue, ActionID.saveQueryAs.rawValue:
            let pane = activeController?.activePane
            // A view is saved as itself, not as a query.
            let isSave = item.representedObject as? String == ActionID.saveQuery.rawValue
            if let query = pane as? QueryPane { return query.viewTab == nil || isSave }
            return (pane is any ReviewedPane || pane is MacroPane) && isSave
        case ActionID.goBack.rawValue: return !Self.isAtAnEnd(.goBack, of: activeController)
        case ActionID.goForward.rawValue: return !Self.isAtAnEnd(.goForward, of: activeController)
        case ActionID.checkForUpdates.rawValue:
            return Updater.shared.isRunning
        default:
            break
        }
        return true
    }
}
