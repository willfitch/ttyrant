import AppKit
import DatabaseDriver
import SwiftUI
import MySQLDriver
import PostgresDriver
import TTYrantKit

/// The databases this build can talk to.
enum Drivers {
    static let registry = DriverRegistry([PostgresDriver(), MySQLDriver()])
    /// What a new query tab uses, and one whose connection line is no
    /// other driver's URL.
    static let standard = "postgres"
}

/// A query tab: a connection, an editor above, results below. It runs what
/// is typed and shows what comes back; nothing in it changes a row by itself.
@MainActor
final class QueryPane: NSObject, Pane {
    /// How saved state names it.
    static let kind = "query"

    /// For a tab on no saved connection, they follow its connection line.
    private var driverID: String
    private var driver: (any DatabaseDriver)?
    /// The saved connection it runs on, by id, or nil when none is chosen yet
    /// or the connection line says where.
    private(set) var savedConnectionID: String?
    /// Whether it runs where its connection line says: only a tab saved with
    /// a URL. A new one runs on a saved connection.
    private var usesURL: Bool
    /// The database on that connection's server, when it is not the one
    /// the connection names.
    private(set) var database: String?
    /// The schema unqualified names land in first, or nil for wherever the
    /// server has them land.
    private(set) var schema: String?
    /// Where the session is, as last heard from the server: what the bar
    /// shows when nothing was chosen.
    private var sessionDatabase: String?
    private var sessionSchema: String?
    /// The names the bar's menus list, once asked for; nil until then.
    private var databaseNames: [String]?
    private var schemaNames: [String]?
    /// Why a menu could not be filled, until it can.
    private var databaseProblem: String?
    private var schemaProblem: String?
    /// Goes up when what the menus list is for somewhere else, so names that
    /// arrive late are dropped.
    private var listing = 0
    private var showsSystemSchemas = false
    private weak var connections: ConnectionStore?
    /// The database the store was told this tab is connected to, while it is.
    private var reportedDatabase: String??
    /// What the session changed in a transaction that is still open: the
    /// panel, on a connection of its own, cannot see it yet.
    private var uncommitted = CatalogChanges()
    /// The names this tab read itself, for a database the Connections panel
    /// has not read.
    private var ownNames: OwnNames?
    private var readingNames: (key: String, task: Task<Void, Never>)?
    /// Where they were last read for because the user typed, and the
    /// connection as it was: one that has been corrected is worth another try.
    private var readFor: (target: QueryTarget, connection: SavedConnection)?
    /// Closes the connection once it has sat unused long enough.
    private var idleClose: Task<Void, Never>?
    private var connection: (any DatabaseConnection)?
    /// What the connection line said when the connection was made.
    private var connectedTo: String?
    private var running: Task<Void, Never>?
    /// True while a query, not a connection, is under way: only that can be canceled.
    private var querying = false
    private var results: [QueryResult] = []
    private var elapsed: Duration = .zero
    /// The SQL whose results are shown, for an export to run again.
    private var shownSQL: String?
    /// The schema unqualified names landed in when it ran, if known.
    private var shownSchema: String?
    /// Where it ran, which the bar may since have left.
    private var shownTarget: QueryTarget?
    private var exportSheet: NSWindow?
    /// Rows shown when a query ends in no LIMIT, and at most, from the settings.
    private var rowLimit = Appearance.defaultDatabaseRowLimit
    private var maxRows = Appearance.defaultDatabaseMaxRows
    /// The row cap the shown results ran with.
    private var shownCap = RowCap(count: Appearance.defaultDatabaseRowLimit, reason: .query)

    /// The saved query it is, or nil for a tab never saved.
    private(set) var file: SavedQuery?
    /// The view whose query it holds, made or still to be made, or nil for
    /// a tab of any other query.
    private(set) var viewTab: ViewTab?
    private var viewSheet: DialogSheet?

    /// The text there is nothing to save of: what the file has, or what the
    /// app put in a new tab. Nil when the file is gone or the text is all the
    /// user's.
    private var unedited: String?
    /// The state the title was last told with.
    private var wasEdited = false

    /// Closing the tab would lose text: it differs from its file's, or was
    /// typed into a tab never saved.
    var isEdited: Bool {
        if file == nil, editor.string.allSatisfy(\.isWhitespace) { return false }
        return editor.string != unedited
    }

    /// What the tab runs on, its title until it has a file.
    private var source = "Query"
    /// The file's name, with a dot before it while there are changes to save.
    var title: String { (viewTab?.title ?? file?.name).map { (isEdited ? "• " : "") + $0 } ?? source }
    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?
    /// A run on a saved connection reached the database: the connection's
    /// id, the database, the names the SQL wrote before a dot, and the
    /// schema unqualified names land in, when known.
    var onRan: ((String, String?, [String], String?) -> Void)?

    /// The user types on a saved connection whose names nobody has read: the
    /// connection's id, the database, and the schema when known. The panel
    /// opens there and reads them. Without it the tab reads its own.
    var onNeedsNames: ((String, String?, String?) -> Void)?

    /// Asks before a session with something to lose is closed: the question,
    /// what would be lost, and the button. Tests answer.
    var confirm: @MainActor (String, String, String) -> Bool = { Confirm.ask($0, detail: $1, button: $2) }

    private let padded = PaddedView()
    let connectionPicker = TargetPicker(label: "Connection", icon: .plug, color: .systemGray)
    let databasePicker = TargetPicker(label: "Database", icon: .databaseFilled, color: .systemGreen)
    let schemaPicker = TargetPicker(label: "Schema", icon: .cube, color: CatalogIcon.schemaColor)
    private let connectionField = NSTextField()
    private let runButton = NSButton()
    /// Only in a view's tab: Save and what it is of, and reading it again.
    private let viewHead = NSHostingView(rootView: ViewToolbarHead())
    private let viewReload = NSHostingView(rootView: ViewToolbarReload())
    private var readingView: Task<Void, Never>?
    /// Asks before edits to a view are thrown away: the question.
    var confirmReload: @MainActor (String) -> Bool = {
        Confirm.ask($0, detail: "The changes you made here are lost. The database stays as it is.", button: "Discard")
    }
    /// Says that the text of a view's tab cannot be saved, and why.
    var refuseView: @MainActor (String) -> Void = { Confirm.tell("This cannot be saved as a view.", detail: $0) }
    private let sql = SQLEditing()
    private var editor: CodeTextView { sql.editor }
    /// Only in a view's tab: the start of the statement its text is the rest of.
    private let viewStatement = StatementHead()
    private let editorScroll = NSScrollView()
    private let grid = ResultGrid()
    private let resultPicker = NSPopUpButton()
    private let footer = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    /// Turns while a run has gone on longer than a second.
    private let spinner = NSProgressIndicator()
    /// What a run is waiting on, `Connecting…` or `Running…`, and since when.
    private var waiting: (label: String, since: ContinuousClock.Instant)?
    /// Counts the seconds of a run in the footer, once it has taken one.
    private var ticker: Task<Void, Never>?
    private let exportButton = ToolbarButton(icon: .export, help: "Export Results…")
    private var toolbar: ToolbarStrip?
    private let split = NSSplitView()
    private var hasPlacedDivider = false
    private var bar: RowView?
    private var bottomRow: RowView?
    private var resultsStack: StackedView?

    var view: NSView { padded }
    var keyView: NSView { editor }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    var currentDirectory: String? { nil }
    var isBusy: Bool { running != nil }
    var busyWith: String? { running != nil ? "a query" : nil }
    var savedKind: String? { Self.kind }

    /// Set in a tab's settings when its text needs no saving. One that says
    /// nothing, as those written before queries had files, is taken to.
    static let uneditedKey = "unedited"

    /// How a tab's settings name its file.
    static func settings(for file: SavedQuery) -> [String: String] {
        ["fileConnection": file.connection, "fileDatabase": file.database, "fileName": file.name]
    }

    private static func file(in settings: [String: String]) -> SavedQuery? {
        guard let connection = settings["fileConnection"], let database = settings["fileDatabase"],
            let name = settings["fileName"], SavedQuery.problem(withName: name) == nil
        else { return nil }
        return SavedQuery(connection: connection, database: database, name: name)
    }

    var savedSettings: [String: String]? {
        var settings = connectionToSave
        settings["text"] = editor.string
        if let file { settings.merge(Self.settings(for: file)) { $1 } }
        if unedited != nil, !isEdited { settings[Self.uneditedKey] = "true" }
        if let viewTab { settings.merge(viewTab.settings(unedited: unedited)) { $1 } }
        return settings
    }

    private var connectionToSave: [String: String] {
        var chosen: [String: String] = [:]
        if let database { chosen["database"] = database }
        if let schema { chosen["schema"] = schema }
        if let savedConnectionID {
            return chosen.merging(["driver": driverID, "connection": savedConnectionID]) { $1 }
        }
        var connection = ConnectionSettings()
        connection["url"] = connectionField.stringValue
        // The driver the line is for, which may not have run yet: its own
        // scrubbing knows where its URLs keep a password.
        let saving = lineDriver()
        let kept = saving?.savable(connection) ?? connection
        var settings = ["driver": saving?.id ?? driverID]
        if let url = kept["url"] { settings["url"] = url }
        return settings.merging(chosen) { $1 }
    }

    /// Where the next run goes. A URL keeps its password: this is for this
    /// app's own use, never for a file.
    private var target: QueryTarget {
        QueryTarget(
            connection: savedConnectionID,
            url: savedConnectionID == nil
                ? connectionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            database: database, schema: schema)
    }

    /// Settings for another tab that runs where this one does, or nil when
    /// this one says nowhere yet.
    var settingsForAnotherTab: [String: String]? {
        let target = target
        guard hasPlace else { return nil }
        var settings = ["driver": driverID]
        settings["connection"] = target.connection
        settings["url"] = target.url
        settings["database"] = target.database
        settings["schema"] = target.schema
        return settings
    }

    /// A tab from saved settings, or a blank one from none. With a
    /// `connection` it runs on that saved connection, which `connections`
    /// has; its driver is the saved connection's.
    init(settings: [String: String], appearance: Appearance, connections: ConnectionStore? = nil) {
        savedConnectionID = settings["connection"]
        usesURL = savedConnectionID == nil && settings["url"]?.isEmpty == false
        database = settings["database"]
        schema = settings["schema"]
        self.connections = connections
        defer { if savedConnectionID != nil { connections?.register(self) } }
        let saved = savedConnectionID.flatMap { connections?.saved.connection($0) }
        driverID = saved?.driver ?? settings["driver"] ?? Drivers.standard
        driver = (connections?.registry ?? Drivers.registry).driver(driverID)
        super.init()
        build()
        connectionField.stringValue = savedConnectionID == nil ? settings["url"] ?? "" : ""
        nameSource()
        editor.string = settings["text"] ?? ""
        file = Self.file(in: settings)
        let isUnedited = settings[Self.uneditedKey] != nil
        if let file {
            unedited = try? connections?.queries.text(of: file)
            // With nothing of its own to lose, it shows the file as it is now.
            if isUnedited, let unedited { editor.string = unedited }
        } else if isUnedited {
            unedited = editor.string
        }
        if let (tab, text) = ViewTab.read(settings) { (viewTab, unedited) = (tab, text) }
        wasEdited = isEdited
        showViewBar()
        editor.onEdit = { [weak self] in
            self?.editedStateMayHaveChanged()
            self?.readNamesToType()
        }
        followConnectionLine()
        sql.dialect = driver?.dialect
        apply(appearance)
        if let driver {
            sayStatus("Not connected")
            sayHint(driver)
        } else {
            sayStatus("Unavailable")
            say("This tab was made for “\(driverID)”, which this build of TTYrant has no driver for.")
        }
    }

    /// What to do first in a tab that has run nothing.
    private func sayHint(_ driver: any DatabaseDriver) {
        guard hasPlace else { return say(Self.choosing) }
        if viewTab != nil {
            return say("Write only the view's query. ⌘↩ runs it and shows its rows, and changes no view. ⌘S saves the view.")
        }
        say("⌘↩ runs the selection, or the statement at the cursor. ⌘. cancels. \(driver.name) results stop at \(rowLimit.formatted()) rows unless the query ends in a LIMIT.")
    }

    private static let choosing = "Choose a connection above to run queries on."
    /// Whether there is anywhere to run.
    private var hasPlace: Bool { savedConnectionID != nil || usesURL }

    // MARK: Pane

    func viewDidAttach() {
        guard !hasPlacedDivider, split.bounds.height > 0 else { return }
        hasPlacedDivider = true
        split.setPosition((split.bounds.height * 0.4).rounded(), ofDividerAt: 0)
    }

    func apply(_ appearance: Appearance) {
        rowLimit = appearance.databaseRowLimit
        maxRows = appearance.databaseMaxRows
        showsSystemSchemas = appearance.connectionsShowSystemSchemas
        for picker in pickers { picker.font = appearance.appFont }
        let assistance = EditorAssistance(appearance)
        if sql.assistance != assistance { sql.assistance = assistance }
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        let background = appearance.backgroundColor
        padded.edgeColor = background
        editor.apply(appearance)
        viewStatement.apply(font: appearance.font, text: text, background: editor.backgroundColor)
        grid.apply(font: GridCell.evenDigits(appearance.appFont), text: text, background: background)
        toolbar?.fill = grid.borderFill
        // The theme's text and font, not the system accent.
        exportButton.style(text: text)
        for label in [footer, statusLabel] {
            label.font = appearance.appFont
            label.textColor = text.withAlphaComponent(0.7)
        }
        connectionField.font = appearance.font
        showTarget()
    }

    func terminate() {
        running?.cancel()
        readingView?.cancel()
        readingNames?.task.cancel()
        connection?.cancel()
        dropConnection()
    }

    /// Closes the connection, if there is one, and tells the store.
    private func dropConnection() {
        idleClose?.cancel()
        idleClose = nil
        if let database = reportedDatabase, let savedConnectionID {
            connections?.sessionClosed(savedConnectionID, database: database)
        }
        reportedDatabase = nil
        // Closing rolls it back.
        uncommitted = CatalogChanges()
        guard let old = connection else { return }
        connection = nil
        connectedTo = nil
        Task { await old.close() }
    }

    /// After a run, or a connect: the connection closes once it has been
    /// unused for the store's idle time, unless closing would lose
    /// something: an open transaction, `SET` values, temporary tables.
    private func scheduleIdleClose() {
        idleClose?.cancel()
        // No store, as in a test: the default. A store with none: never.
        let timeout: Duration? = connections.map { $0.idleTimeout } ?? .seconds(Appearance.defaultDatabaseIdleMinutes * 60)
        guard connection != nil, let timeout else { return }
        idleClose = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, running == nil, let connection = self.connection else { return }
            if let reason = await connection.reasonToStayOpen() {
                guard !Task.isCancelled else { return }
                sayStatus("\(connection.summary) · \(reason), kept open")
                scheduleIdleClose()
                return
            }
            guard !Task.isCancelled, running == nil, self.connection != nil else { return }
            dropConnection()
            sayStatus("Disconnected after \(Self.describe(timeout)) unused; the next run connects again")
        }
    }

    static func describe(_ duration: Duration) -> String {
        let minutes = Int(duration.components.seconds / 60)
        return minutes == 1 ? "a minute" : minutes > 0 ? "\(minutes) minutes" : "\(duration.components.seconds) seconds"
    }

    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }

    // MARK: Running

    @objc private func runOrCancel() {
        if running != nil { cancel() } else { run() }
    }

    /// Runs the selection, or the statement at the cursor when there is none.
    func run() { run(all: false) }

    /// Runs the whole text, whatever is selected in it.
    func runAll() { run(all: true) }

    private func run(all: Bool) {
        guard running == nil else { return NSSound.beep() }
        guard hasPlace else {
            say(Self.choosing)
            return NSSound.beep()
        }
        followConnectionLine()
        guard let driver else { return NSSound.beep() }
        let (text, selection) = (editor.string, editor.selectedRange())
        let sql: String
        let offset: Int
        var flashed: NSRange?
        if all || selection.length > 0 {
            guard let found = QueryText.toRun(text, selection: all ? NSRange() : selection) else { return NSSound.beep() }
            (sql, offset) = found
        } else {
            switch QueryText.atCursor(selection.location, in: text, dialect: driver.dialect) {
            case .statement(let found, let start, let range): (sql, offset, flashed) = (found, start, range)
            case .unclear:
                say("Nothing ran: where the routine at or above the cursor ends is not clear. Select what to run.")
                return NSSound.beep()
            case nil: return NSSound.beep()
            }
        }
        // The last run's error says nothing about this one.
        clearErrorMark()
        if let flashed { editor.flash(flashed) }
        let before = (text as NSString).substring(to: offset)
        ranVersion = editor.version
        running = Task { [weak self] in
            await self?.run(sql, after: before, on: driver)
        }
        showRunning(true)
    }

    /// `before` is what the editor has before `sql`, for pointing at an error.
    private func run(_ sql: String, after before: String, on driver: any DatabaseDriver) async {
        idleClose?.cancel()
        defer {
            running = nil
            querying = false
            showRunning(false)
            scheduleIdleClose()
        }
        let connection: any DatabaseConnection
        do {
            connection = try await connected(driver)
        } catch {
            show(error, sql: sql, after: before)
            return
        }
        guard !Task.isCancelled else { return }
        querying = true
        wait(for: "Running…")
        let clock = ContinuousClock()
        let start = clock.now
        let cap = QueryText.rowCap(for: sql, dialect: driver.dialect, rowLimit: rowLimit, maxRows: maxRows)
        shownCap = cap
        var isDone = false
        let changes = CatalogChanges(
            sql: sql, database: driver.databaseField == nil ? ConnectionStore.onlyDatabase : sessionDatabase, driver: driver)
        do {
            let results = try await connection.run(sql, rowLimit: cap.count)
            isDone = true
            uncommitted.merge(changes)
            shownSQL = sql
            show(results, elapsed: clock.now - start)
        } catch {
            elapsed = clock.now - start
            shownSQL = sql
            // Some of a script may have run before the statement that failed.
            if (error as? DatabaseError)?.resultsBefore.isEmpty == false { uncommitted.merge(changes) }
            show(error, sql: sql, after: before)
        }
        let schema = await connection.currentSchema()
        shownSchema = schema
        follow(database: await connection.currentDatabase(), schema: schema, driver)
        shownTarget = target
        await tellOfChanges(connection, driver)
        if isDone, self.connection != nil, let key = connectedTo { readNames(driver, key: key) }
        if let savedConnectionID {
            onRan?(savedConnectionID, reportedDatabase ?? nil, QueryText.qualifiers(in: sql, dialect: driver.dialect), schema)
        }
    }

    /// Has the panel read again what the session changed, once that is
    /// committed. After a rollback it reads what it had, which does no harm.
    private func tellOfChanges(_ connection: any DatabaseConnection, _ driver: any DatabaseDriver) async {
        guard !uncommitted.isEmpty else { return }
        // Where DDL is not transactional, it is committed as it runs.
        if driver.capabilities.hasTransactionalDDL, await connection.isInTransaction() { return }
        if let savedConnectionID { connections?.reread(savedConnectionID, uncommitted) }
        uncommitted = CatalogChanges()
        // One being read may have missed it.
        ownNames?.isStale = true
        readingNames?.task.cancel()
        readingNames = nil
    }

    private struct OwnNames {
        /// What they were read with, as `connectedTo` has it.
        var key: String
        /// Where that is, to ask as the user types.
        var target: QueryTarget
        var catalog: [CatalogNode]
        /// The tab has changed something since. They do until read again.
        var isStale = false
    }

    /// Where the names to complete from are.
    private var namesTarget: QueryTarget {
        var target = target
        target.database = knownDatabase
        target.schema = nil
        return target
    }

    /// What the panel has of the database this tab runs on.
    private var panelCatalog: ConnectionStore.Catalog? {
        guard let driver, let savedConnectionID else { return nil }
        return connections?.catalog(savedConnectionID, database: driver.databaseField == nil ? nil : knownDatabase)
    }

    /// The user types in a tab that has no names yet, as after a restart: the
    /// Connections panel opens on its database and reads them, once for each
    /// place it runs on. A run tries again. Only on a saved connection: a URL
    /// may be half typed.
    private func readNamesToType() {
        guard sql.assistance.usesNames, running == nil, let driver,
            let saved = savedConnectionID.flatMap({ connections?.saved.connection($0) })
        else { return }
        let place = namesTarget
        guard ownNames?.target != place, readFor.map({ $0.target != place || $0.connection != saved }) ?? true else { return }
        switch panelCatalog {
        case .loading, .loaded: return
        case .failed, nil: break
        }
        readFor = (place, saved)
        // One the panel failed to read is left as it shows.
        if let onNeedsNames, panelCatalog == nil {
            // Which database it lands on is known once connected; the next
            // key then finds another place, and opens that.
            if driver.databaseField != nil, place.database == nil {
                connections?.connect(saved.id)
            } else {
                onNeedsNames(saved.id, place.database, schema)
            }
            return
        }
        guard let key = try? connectionKey(driver, target) else { return }
        readNames(driver, key: key)
    }

    /// Reads the names to complete from, unless the panel or this tab has
    /// them or is reading them. On a connection of its own, as the tab's may
    /// be in a transaction or run again meanwhile. A failure says nothing:
    /// the next run tries again.
    private func readNames(_ driver: any DatabaseDriver, key: String) {
        switch panelCatalog {
        case .loading, .loaded: return
        case .failed, nil: break
        }
        guard sql.assistance.usesNames, readingNames?.key != key else { return }
        if let ownNames, ownNames.key == key, ownNames.target == namesTarget, !ownNames.isStale { return }
        let place = self.target
        let target = namesTarget
        readingNames?.task.cancel()
        readingNames = (key, Task { [weak self] in
            var catalog: [CatalogNode]?
            if let settings = try? await self?.connectionSettings(driver, place), !Task.isCancelled,
                let opened = try? await driver.open(settings)
            { catalog = try? await ConnectionStore.readCatalog(opened) }
            guard !Task.isCancelled, let self else { return }
            readingNames = nil
            if let catalog {
                ownNames = OwnNames(key: key, target: target, catalog: catalog)
                sql.namesArrived()
            }
        })
    }

    /// After a run: where the session is now, when the SQL moved it, is what
    /// the tab runs on from then on. Nil is not known, and changes nothing.
    private func follow(database now: String?, schema current: String?, _ driver: any DatabaseDriver) {
        if driver.databaseField != nil, let now, now != sessionDatabase {
            sessionDatabase = now
            database = now
            forgetNames()
            // The open connection is the one these settings now ask for.
            if connection != nil {
                connectedTo = try? connectionKey(driver, target)
                if let old = reportedDatabase, let savedConnectionID {
                    connections?.sessionClosed(savedConnectionID, database: old)
                    connections?.sessionOpened(savedConnectionID, database: now)
                    reportedDatabase = .some(now)
                }
            }
            nameSource()
            onTitleChange?()
        }
        if let current, current != sessionSchema {
            sessionSchema = current
            schema = current
        }
        showTarget()
    }

    private static let isRemoved = DatabaseError(
        kind: .connection, message: "This tab's saved connection has been removed.")

    /// What the tab connects with. The schema is not in it: that is set on a
    /// connection that is open.
    private func connectionSettings(
        _ driver: any DatabaseDriver, _ target: QueryTarget
    ) async throws -> ConnectionSettings {
        var settings = ConnectionSettings()
        settings["url"] = target.url
        if let id = target.connection {
            guard let saved = try await connections?.settings(for: id) else { throw Self.isRemoved }
            settings = saved
        }
        if let database = target.database, let field = driver.databaseField { settings[field] = database }
        return settings
    }

    /// Changes when what the tab connects with does, as when its saved
    /// connection is edited. Reads no secrets.
    private func connectionKey(_ driver: any DatabaseDriver, _ target: QueryTarget) throws -> String {
        var settings = ConnectionSettings()
        settings["url"] = target.url
        var revision = 0
        if let id = target.connection {
            guard let connections, let saved = connections.saved.connection(id) else { throw Self.isRemoved }
            settings = ConnectionSettings(saved.values)
            revision = connections.secretRevision(id)
        }
        if let database = target.database, let field = driver.databaseField { settings[field] = database }
        return "\(target.connection ?? "") \(revision) \(settings.values.sorted { $0.key < $1.key })"
    }

    /// A new connection, with the target's schema set on it.
    private static func open(
        _ driver: any DatabaseDriver, _ settings: ConnectionSettings, schema: String?
    ) async throws -> any DatabaseConnection {
        let opened = try await driver.open(settings)
        guard let schema, driver.hasSchemas else { return opened }
        do {
            try await opened.setSchema(schema)
            return opened
        } catch {
            // Not left open in some other schema for the next run to land in.
            await opened.close()
            throw error
        }
    }

    /// Puts up the export wizard for the query whose results are shown.
    private func showExportWizard() {
        guard exportSheet == nil, let window = view.window, let shownSQL else { return NSSound.beep() }
        let target = shownTarget ?? target
        // The driver of where it ran, which the bar may have left for another.
        let savedDriver = target.connection.flatMap { connections?.saved.connection($0) }.flatMap { connections?.driver(of: $0) }
        let urlDriver = target.url.flatMap { (connections?.registry ?? Drivers.registry).driver(forURL: $0) }
        guard let driver = savedDriver ?? urlDriver ?? driver else { return NSSound.beep() }
        let model = ExportWizardModel(
            query: QueryText.exportQuery(shownSQL, dialect: driver.dialect),
            source: connection?.summary ?? title,
            name: QueryText.exportFileName(
                database: target.database ?? connection?.database, schema: shownSchema, sql: shownSQL,
                dialect: driver.dialect),
            driver: driver,
            insertTable: QueryText.firstTable(in: shownSQL, dialect: driver.dialect)
                .map { QueryText.qualified($0.table, schema: $0.schema, in: driver.dialect) } ?? "results",
            connect: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await Self.open(driver, try await connectionSettings(driver, target), schema: target.schema)
            })
        let sheet = ExportWizard.window(model)
        exportSheet = sheet
        model.onClose = { [weak self, weak window] in
            guard let self, let sheet = exportSheet else { return }
            window?.endSheet(sheet)
            exportSheet = nil
        }
        window.beginSheet(sheet)
    }

    func cancel() {
        guard querying else { return NSSound.beep() }
        connection?.cancel()
    }

    /// The open connection, or a new one when there is none or the
    /// connection line has changed since.
    private func connected(_ driver: any DatabaseDriver) async throws -> any DatabaseConnection {
        let target = target
        let key = try connectionKey(driver, target)
        if let connection, connectedTo == key { return connection }
        dropConnection()
        sayStatus("Connecting…")
        wait(for: "Connecting…")
        do {
            let settings = try await connectionSettings(driver, target)
            // The tab may have been closed while macOS asked for the password.
            try Task.checkCancellation()
            let opened = try await Self.open(driver, settings, schema: schema)
            sessionDatabase = opened.database
            sessionSchema = await opened.currentSchema()
            connection = opened
            connectedTo = key
            showTarget()
            if let savedConnectionID {
                reportedDatabase = .some(opened.database)
                connections?.sessionOpened(savedConnectionID, database: opened.database)
            }
            sayStatus(opened.summary)
            // `user@host:port/database, PostgreSQL 18`: the part before the comma names the tab.
            // A tab on a saved connection keeps that connection's name.
            if savedConnectionID == nil {
                source = opened.summary.split(separator: ",").first.map(String.init) ?? "Query"
                onTitleChange?()
            }
            return opened
        } catch {
            sayStatus("Not connected")
            throw error
        }
    }

    private func show(_ results: [QueryResult], elapsed: Duration) {
        self.results = results
        self.elapsed = elapsed
        resultPicker.removeAllItems()
        for (number, result) in results.enumerated() {
            let count = result.rows.count
            let what = result.columns.isEmpty ? result.status : "\(count.formatted()) \(count == 1 ? "row" : "rows")"
            resultPicker.addItem(withTitle: "\(number + 1). \(what)")
        }
        resultPicker.isHidden = results.count < 2
        relayoutBottom()
        // The last result that has rows, as a script usually ends on what it is for.
        let index = results.lastIndex { !$0.columns.isEmpty } ?? results.count - 1
        if index >= 0 { resultPicker.selectItem(at: index) }
        showPickedResult()
    }

    @objc private func showPickedResult() {
        let index = resultPicker.indexOfSelectedItem
        guard results.indices.contains(index) else {
            grid.show(nil)
            say("Nothing came back · \(QueryText.time(elapsed))")
            return
        }
        let result = results[index]
        grid.show(result.columns.isEmpty ? nil : result)
        say(QueryText.footer(result, cap: shownCap, elapsed: elapsed))
    }

    private func show(_ error: any Error, sql: String, after before: String) {
        guard let error = error as? DatabaseError else {
            say(String(describing: error))
            return
        }
        // What ran before the statement that failed still has its results.
        if !error.resultsBefore.isEmpty {
            show(error.resultsBefore, elapsed: elapsed)
        } else {
            results = []
            resultPicker.isHidden = true
            relayoutBottom()
            grid.show(nil)
        }
        say(QueryText.describe(error, in: sql, after: before))
        if error.kind == .connection, connection != nil {
            // Gone or never there: the next run connects afresh.
            dropConnection()
            sayStatus("Not connected")
        }
        // Marked, not selected: a selection would move the cursor, and the
        // next Command-Return would run only what was selected. Not in a
        // text that was edited since it ran: where the error is in that one
        // is not known.
        if let position = error.position, editor.version == ranVersion,
            let range = QueryText.errorRange(position: position, in: sql, offset: before.utf16.count) {
            let mark = QueryText.errorMark(range, in: editor.string)
            editor.setProblems([CodeProblem(range: mark, message: error.message, version: ranVersion)], from: Self.running)
            editor.scrollRangeToVisible(mark)
        }
    }

    /// Whose problems in the editor are the ones a run came back with.
    private static let running = "run"
    /// The version of the text that last ran.
    private var ranVersion = 0

    /// Takes the mark of the last run's error off the text.
    private func clearErrorMark() { editor.setProblems([], from: Self.running) }

    /// The line under the grid.
    private func say(_ text: String) {
        footer.stringValue = text
        relayoutBottom()
    }

    /// Where the tab is connected, at the right of that line.
    private func sayStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.toolTip = text
        relayoutBottom()
    }

    /// The bottom row's height follows what it says.
    private func relayoutBottom() {
        bottomRow?.needsLayout = true
        bottomRow?.superview?.needsLayout = true
        resultsStack?.needsLayout = true
    }

    private func showRunButton(isRunning: Bool) {
        runButton.title = isRunning ? "Cancel" : "Run"
        runButton.image = (isRunning ? Icon.stop : .play).image(size: 14, color: isRunning ? .systemRed : .systemBlue)
    }

    private func showRunning(_ isRunning: Bool) {
        showRunButton(isRunning: isRunning)
        runButton.keyEquivalent = ""
        connectionField.isEnabled = !isRunning
        for picker in pickers { picker.isEnabled = !isRunning }
        showViewBar()
        ticker?.cancel()
        ticker = nil
        if isRunning {
            // Nothing turns for a run that is over within the second.
            ticker = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                while !Task.isCancelled {
                    self?.tick()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        } else {
            waiting = nil
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            relayoutBottom()
        }
    }

    /// Says what the run waits on now, counted from now.
    private func wait(for label: String) {
        waiting = (label, ContinuousClock.now)
        say(label)
        if !spinner.isHidden { tick() }
    }

    private func tick() {
        guard let waiting else { return }
        if spinner.isHidden {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        }
        let elapsed = ContinuousClock.now - waiting.since
        say(elapsed < .seconds(1) ? waiting.label : "\(waiting.label) \(QueryText.waited(elapsed))")
    }

    // MARK: Where it runs

    private var pickers: [TargetPicker] { [connectionPicker, databasePicker, schemaPicker] }

    /// The database the next run is on, as far as is known.
    private var knownDatabase: String? {
        if let name = database ?? sessionDatabase { return name }
        return savedConnectionID.flatMap { connections?.ownDatabase(of: $0) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The title of a tab on a saved connection; one on a URL is named by
    /// what it connects to.
    private func nameSource() {
        guard let savedConnectionID else { return }
        let saved = connections?.saved.connection(savedConnectionID)
        source = saved.map { [$0.name, database].compactMap { $0 }.joined(separator: " · ") } ?? "Query"
    }

    /// The names the editor can offer: those the Connections panel has read
    /// of the database this tab runs on, else those the tab read after a run.
    /// Typing itself never reads any.
    private var completionNames: SQLCompletion.Names {
        guard let driver else { return .init() }
        var names = SQLCompletion.Names(
            hasSchemas: driver.hasSchemas, schema: schema ?? sessionSchema, database: knownDatabase,
            isSystemSchema: driver.isSystemSchema)
        if case .loaded(let nodes)? = panelCatalog {
            names.catalog = nodes
        } else if let ownNames, ownNames.target == namesTarget {
            names.catalog = ownNames.catalog
        }
        return names
    }

    private func forgetNames() {
        listing += 1
        databaseNames = nil
        schemaNames = nil
        databaseProblem = nil
        schemaProblem = nil
    }

    /// Puts what the tab runs on in the bar, with what its menus offer.
    private func showTarget() {
        let saved = connections?.saved.connections ?? []
        let isGone = savedConnectionID.map { id in !saved.contains { $0.id == id } } ?? false
        connectionPicker.show(
            isGone ? nil : savedConnectionID,
            placeholder: isGone ? "A saved connection that is gone" : "Choose a connection",
            choices: saved.map {
                .init(id: $0.id, title: $0.name, icon: .driver($0.driver), color: Icon.driverColor($0.driver))
            },
            note: saved.isEmpty ? "Add one in the Connections panel" : nil)

        // A URL's are not known until it has connected.
        let isKnown = savedConnectionID != nil || database != nil || schema != nil || sessionDatabase != nil
        let isFixed = viewTab?.name != nil
        connectionPicker.isHidden = isFixed
        databasePicker.isHidden = isFixed || !isKnown || driver?.databaseField == nil
        schemaPicker.isHidden = isFixed || !isKnown || driver?.hasSchemas != true
        connectionField.isHidden = !usesURL

        var databases = databaseNames
        if databases == nil, let savedConnectionID, case .connected(_, let listed, _)? = connections?.state(savedConnectionID) {
            databases = listed
        }
        databasePicker.show(
            knownDatabase, placeholder: "Default database", choices: (databases ?? []).map(databasePicker.choice),
            note: databaseProblem ?? (databases == nil ? "Reading…" : nil))

        var schemas = schemaNames
        if schemas == nil, let savedConnectionID, driver?.hasSchemas == true,
            case .loaded(let nodes)? = connections?.catalog(savedConnectionID, database: knownDatabase)
        {
            schemas = nodes.map(\.name)
        }
        let listed = schemas?.filter { showsSystemSchemas || driver?.isSystemSchema($0) != true }
        schemaPicker.show(
            schema ?? sessionSchema, placeholder: "Default schema", choices: (listed ?? []).map(schemaPicker.choice),
            note: schemaProblem ?? (schemas == nil ? "Reading…" : nil))

        bar?.needsLayout = true
        bar?.superview?.needsLayout = true
    }

    /// Asks the server for the databases, on a connection of its own: the
    /// tab's may be in a transaction that has failed, or not open.
    private func readDatabases() {
        showTarget()
        guard let driver, driver.databaseField != nil else { return }
        let listing = listing
        var target = target
        // The connection's own, which is there when the chosen one is not.
        target.database = nil
        Task { [weak self, target] in
            do {
                guard let settings = try await self?.connectionSettings(driver, target) else { return }
                let opened = try await ConnectionStore.connectToBrowse(driver, settings)
                let names = try? await opened.databases()
                await opened.close()
                guard let self, self.listing == listing else { return }
                // Not allowed to list them: the one it is on is still there.
                databaseNames = names ?? [opened.database].compactMap { $0 }
                databaseProblem = nil
            } catch {
                guard let self, self.listing == listing else { return }
                databaseProblem = ConnectionStore.describe(error)
            }
            self?.showTarget()
        }
    }

    /// The same for the database's schemas, and which one the server has
    /// names land in when none was chosen.
    private func readSchemas() {
        showTarget()
        guard let driver, driver.hasSchemas else { return }
        let listing = listing
        let target = target
        Task { [weak self] in
            do {
                guard let settings = try await self?.connectionSettings(driver, target) else { return }
                let opened = try await driver.open(settings)
                do {
                    let current = await opened.currentSchema()
                    let names = try await opened.schemas()
                    await opened.close()
                    guard let self, self.listing == listing else { return }
                    schemaNames = names
                    schemaProblem = nil
                    if connection == nil, schema == nil { sessionSchema = current }
                } catch {
                    await opened.close()
                    throw error
                }
            } catch {
                guard let self, self.listing == listing else { return }
                schemaProblem = ConnectionStore.describe(error)
            }
            self?.showTarget()
        }
    }

    /// Whether the open session may be closed: it has nothing to lose, or the
    /// user says so.
    private func mayLeaveSession() async -> Bool {
        guard let reason = await connection?.reasonToStayOpen() else { return true }
        return confirm(
            "Close this tab's session?",
            "It \(reason.hasPrefix("in ") ? "is " : "")\(reason). Changing where the tab runs closes the session, and that is lost.",
            "Close Session")
    }

    /// Runs a change the bar asked for, with the bar and Run off meanwhile.
    private func change(_ body: @escaping @MainActor (QueryPane) async -> Void) {
        // The menu shows its choice already; the bar shows what is so.
        showTarget()
        guard running == nil else { return NSSound.beep() }
        idleClose?.cancel()
        running = Task { [weak self] in
            guard let self else { return }
            await body(self)
            running = nil
            showRunning(false)
            showTarget()
            scheduleIdleClose()
        }
        showRunning(true)
    }

    /// Another saved connection. It starts on that one's own database and
    /// schema.
    func choose(connection id: String) {
        guard id != savedConnectionID, let saved = connections?.saved.connection(id) else { return showTarget() }
        change { pane in
            guard await pane.mayLeaveSession() else { return }
            pane.dropConnection()
            let isFirst = !pane.hasPlace
            pane.clearErrorMark()
            pane.savedConnectionID = id
            pane.usesURL = false
            pane.connectionField.stringValue = ""
            pane.clearChoices()
            pane.driverID = saved.driver
            pane.driver = pane.connections?.driver(of: saved)
            pane.connections?.register(pane)
            pane.nameSource()
            if isFirst, let driver = pane.driver { pane.sayHint(driver) }
            pane.sql.dialect = pane.driver?.dialect
            pane.sayStatus(pane.driver == nil ? "Unavailable" : "Not connected")
            pane.onTitleChange?()
        }
    }

    /// Another database on the same server, which takes a new connection. It
    /// starts in the schema that database has names land in.
    func choose(database name: String) {
        guard name != knownDatabase else { return showTarget() }
        change { pane in
            guard await pane.mayLeaveSession() else { return }
            pane.dropConnection()
            pane.clearChoices()
            pane.clearErrorMark()
            pane.database = name
            pane.nameSource()
            pane.sayStatus("Not connected")
            pane.onTitleChange?()
            pane.readSchemas()
        }
    }

    /// Another schema, on the connection that is open.
    func choose(schema name: String) {
        guard name != schema else { return showTarget() }
        change { pane in
            if let connection = pane.connection {
                do {
                    try await connection.setSchema(name)
                } catch {
                    pane.say((error as? DatabaseError).map { QueryText.describe($0, in: "") } ?? String(describing: error))
                    return
                }
            }
            pane.clearErrorMark()
            pane.schema = name
            pane.sessionSchema = name
        }
    }

    /// Nothing chosen, and nothing known, of wherever it runs now.
    private func clearChoices() {
        database = nil
        schema = nil
        sessionDatabase = nil
        sessionSchema = nil
        forgetNames()
    }

    // MARK: Disconnecting

    /// Whether its next run is on a saved connection, and on that database of
    /// it when one is given.
    func runs(on connection: String, database: String?) -> Bool {
        savedConnectionID == connection && (database == nil || knownDatabase == database)
    }

    var isExporting: Bool { exportSheet != nil }

    /// What is lost when it closes now, as a sentence; text aside. A server
    /// that does not answer in time is taken to hold nothing.
    func whatClosingLoses() async -> String? {
        if isBusy { return "“\(title)” is running a query." }
        guard let connection else { return nil }
        let answers = AsyncStream<String?> { answers in
            Task {
                answers.yield(await connection.reasonToStayOpen())
                answers.finish()
            }
            Task {
                try? await Task.sleep(for: .seconds(2))
                answers.finish()
            }
        }
        var reason: String?
        for await answer in answers { reason = answer }
        return reason.map { "“\(title)” \($0.hasPrefix("in ") ? "is " : "")\($0)." }
    }

    /// Its file has another name now.
    func fileWasRenamed(to query: SavedQuery) {
        file = query
        onTitleChange?()
    }

    /// Its file is gone for good: the text is the tab's own again.
    func forgetFile() {
        file = nil
        unedited = nil
        wasEdited = isEdited
        onTitleChange?()
    }

    // MARK: Saving

    private func editedStateMayHaveChanged() {
        showViewBar()
        guard isEdited != wasEdited else { return }
        wasEdited = isEdited
        if file != nil || viewTab != nil { onTitleChange?() }
    }

    /// Saves to the tab's file, or asks for one when it has none. False when
    /// it was not saved.
    @discardableResult
    func save(_ prompts: QueryPrompts) -> Bool {
        guard let file, let queries = connections?.queries else { return saveAs(prompts) }
        // Something else wrote the file since this tab read it.
        if queries.exists(file), (try? queries.text(of: file)) != unedited || unedited == nil {
            guard prompts.replace(
                "“\(file.name)” has changed since this tab read it.",
                "Saving replaces what is in the file with what is in this tab.")
            else { return false }
        }
        return write(to: file, prompts)
    }

    /// Asks for a name and saves there; the tab is that query from then on.
    @discardableResult
    func saveAs(_ prompts: QueryPrompts) -> Bool {
        guard let connections else { return false }
        let chosen = prompts.saveAs(destination(connections), connections, view.window) { query in
            !connections.queries.exists(query)
                || prompts.replace(
                    "Replace “\(query.name)”?", "A query with that name is already saved there. Its text would be lost.")
        }
        guard let chosen else { return false }
        return write(to: chosen, prompts)
    }

    /// Before the tab closes: asks what to do with unsaved changes. False
    /// when it should stay open, a save called off or failed among them.
    func offerToSave(_ prompts: QueryPrompts) -> Bool {
        guard isEdited else { return true }
        if let viewTab { return prompts.discardDesign(viewTab.title) }
        return switch prompts.closing(file?.name ?? title, file != nil) {
        case .save: save(prompts)
        case .saveAs: saveAs(prompts)
        case .dontSave: true
        case .cancel: false
        }
    }

    var isSavingView: Bool { viewSheet != nil }

    /// Asks for a new view's name, or shows what changed in one there is, and
    /// saves it once the user says so.
    func saveView() {
        guard let viewTab, let savedConnectionID, let connections, let driver, let window = view.window,
            window.attachedSheet == nil, isEdited, readingView == nil
        else { return NSSound.beep() }
        let query: String
        do {
            query = try QueryText.viewQuery(editor.string, dialect: driver.dialect)
        } catch {
            return refuseView(ConnectionStore.describe(error))
        }
        // A new one goes where the tab runs; one there is stays where it is.
        let isNew = viewTab.name == nil
        let model = ViewSaveModel(
            tab: viewTab, connection: savedConnectionID,
            database: isNew ? (driver.databaseField == nil ? nil : knownDatabase) : viewTab.database,
            schema: isNew ? schema ?? sessionSchema : viewTab.schema, query: query, text: editor.string,
            savedText: unedited ?? "", driver: driver, store: connections)
        viewSheet = DialogSheet.show(
            ViewSaveSheet(model: model), titled: isNew ? "New View" : "Save View", on: window)
        model.onClose = { [weak self] in
            self?.viewSheet?.close()
            self?.viewSheet = nil
        }
        model.onSaved = { [weak self] in self?.viewWasSaved($0) }
        model.readIfNeeded()
    }

    private func viewWasSaved(_ tab: ViewTab) {
        let (name, isNew) = (tab.name ?? "", viewTab?.name == nil)
        unedited = editor.string
        wasEdited = false
        viewTab = tab
        say(isNew ? "The view “\(name)” was created. ⌘S now saves changes to it." : "The view “\(name)” was saved.")
        showViewBar()
        showTarget()
        onTitleChange?()
    }

    /// Reads the view again, or empties the tab of a new one.
    func reloadView() {
        guard let viewTab, readingView == nil, running == nil, viewSheet == nil else { return NSSound.beep() }
        if isEdited, !confirmReload("Discard the changes to “\(viewTab.title)”?") { return }
        guard let name = viewTab.name else { return editor.rewrite(as: "") }
        guard let savedConnectionID, let connections, let driver else { return NSSound.beep() }
        let view = CatalogObject(
            kind: viewTab.isMaterialized ? .materializedView : .view, schema: viewTab.schema, name: name)
        let before = editor.string
        say("Reading the view…")
        readingView = Task { [weak self] in
            let read = await Result { try await connections.withConnection(savedConnectionID, database: viewTab.database) {
                try await $0.viewDefinition(of: view)
            } }
            guard let self, !Task.isCancelled else { return }
            readingView = nil
            defer { showViewBar() }
            switch read {
            case .failure(let error): say(ConnectionStore.describe(error))
            // Typed in meanwhile: that is not to be lost unasked.
            case .success where editor.string != before: say("You changed the query meanwhile, so it was left as it is.")
            case .success(let definition):
                let text = SQLFormatter.format(definition.query, dialect: driver.dialect)
                self.viewTab?.definition = definition
                unedited = text
                editor.rewrite(as: text)
                editedStateMayHaveChanged()
                say("This is the view as it is now.")
            }
        }
        showViewBar()
    }

    /// The bar as the other editors have it. A view there is stays where it
    /// is, so its place is said and not chosen.
    private func showViewBar() {
        viewHead.isHidden = viewTab == nil
        viewReload.isHidden = viewTab == nil
        viewStatement.isHidden = viewTab == nil
        viewStatement.text = viewTab?.head ?? ""
        viewStatement.numbers = editor.lineNumbers
        viewStatement.needsLayout = true
        viewStatement.superview?.needsLayout = true
        editor.placeholder = viewTab == nil ? nil : "SELECT …  (only the view's query)"
        if let viewTab {
            let place = connections.map {
                ViewTab.sentence(database: viewTab.database, schema: viewTab.schema, connection: savedConnectionID, in: $0)
            }
            viewHead.rootView = ViewToolbarHead(
                name: viewTab.name, place: place ?? "", canSave: isEdited && readingView == nil,
                save: { [weak self] in self?.saveView() })
            viewReload.rootView = ViewToolbarReload(
                isNew: viewTab.name == nil,
                canReload: readingView == nil && running == nil && (viewTab.name != nil || isEdited),
                reload: { [weak self] in self?.reloadView() })
        }
        bar?.needsLayout = true
    }

    /// Where Save As starts: beside the tab's file, else with the database it
    /// runs on, as far as that is known.
    private func destination(_ connections: ConnectionStore) -> QueryPrompts.Destination {
        if let file { return .init(connection: file.connection, database: file.database, name: file.name) }
        guard let id = savedConnectionID, connections.saved.connection(id) != nil else {
            return .init(connection: nil, database: nil, name: "")
        }
        return .init(connection: id, database: database ?? connectedDatabase ?? connections.ownDatabase(of: id), name: "")
    }

    private func write(to query: SavedQuery, _ prompts: QueryPrompts) -> Bool {
        let text = editor.string
        do {
            guard let queries = connections?.queries else { throw SavedQueryStore.NoFolder() }
            // The schema of somewhere else would mean nothing there.
            let isHere = query.connection == savedConnectionID && query.database == (knownDatabase ?? ConnectionStore.onlyDatabase)
            try queries.save(text, as: query, schema: isHere ? schema ?? sessionSchema : queries.schema(of: query))
        } catch {
            prompts.failed("“\(query.name)” could not be saved.", error.localizedDescription)
            return false
        }
        file = query
        unedited = text
        wasEdited = false
        onTitleChange?()
        return true
    }

    // MARK: Building

    private func build() {
        connectionField.placeholderString =
            "postgresql://user@host/database, mysql://user@host/database, or blank for PG* and ~/.pgpass"
        connectionField.isBordered = false
        connectionField.isBezeled = true
        connectionField.bezelStyle = .roundedBezel
        connectionField.focusRingType = .none
        connectionField.lineBreakMode = .byTruncatingTail
        connectionField.cell?.isScrollable = true
        connectionField.target = self
        connectionField.action = #selector(connectionEntered)
        connectionField.delegate = self
        connectionPicker.onOpen = { [weak self] in self?.showTarget() }
        connectionPicker.onChoose = { [weak self] in self?.choose(connection: $0) }
        databasePicker.onOpen = { [weak self] in self?.readDatabases() }
        databasePicker.onChoose = { [weak self] in self?.choose(database: $0) }
        schemaPicker.onOpen = { [weak self] in self?.readSchemas() }
        schemaPicker.onChoose = { [weak self] in self?.choose(schema: $0) }

        showRunButton(isRunning: false)
        runButton.imagePosition = .imageLeading
        runButton.bezelStyle = .rounded
        runButton.target = self
        runButton.action = #selector(runOrCancel)
        runButton.setContentHuggingPriority(.required, for: .horizontal)

        let bar = RowView(leading: [viewHead] + pickers, flexible: connectionField, trailing: [runButton, viewReload], spacing: 8)
        self.bar = bar

        editor.onRun = { [weak self] in self?.run() }
        editor.onCancel = { [weak self] in self?.cancel() }
        sql.names = { [weak self] in self?.completionNames ?? .init() }
        editor.fill(editorScroll)
        editor.textContainerInset = NSSize(width: PaddedView.padding + 2, height: 4)

        resultPicker.isHidden = true
        resultPicker.controlSize = .small
        resultPicker.target = self
        resultPicker.action = #selector(showPickedResult)
        resultPicker.setContentHuggingPriority(.required, for: .horizontal)
        footer.maximumNumberOfLines = 6
        footer.isSelectable = true
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.alignment = .right
        statusLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        exportButton.target = grid
        exportButton.action = #selector(ResultGrid.exportResults)
        exportButton.isEnabled = false
        exportButton.setContentHuggingPriority(.required, for: .horizontal)
        grid.onExport = { [weak self] in self?.showExportWizard() }
        grid.onResultChange = { [weak self] hasRows in self?.exportButton.isEnabled = hasRows }

        // Above the grid: what can be done with the results shown.
        let toolbar = ToolbarStrip(
            RowView(leading: [], flexible: NSView(), trailing: [exportButton], spacing: 6), padding: NSSize(width: 8, height: 2))
        toolbar.fill = grid.borderFill
        self.toolbar = toolbar
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.sizeToFit()
        let bottom = RowView(leading: [resultPicker, spinner], flexible: footer, trailing: [statusLabel], spacing: 10)

        let table = StackedView(top: toolbar, bottom: nil, gap: 0, rest: grid.scrollView)
        // The grid runs to the pane's edges; the rows around it keep the padding.
        let results = StackedView(top: table, bottom: ToolbarStrip(bottom, padding: NSSize(width: PaddedView.padding, height: 6)), gap: 0)
        bottomRow = bottom
        resultsStack = results
        split.isVertical = false
        split.dividerStyle = .thin
        split.addSubview(StackedView(top: viewStatement, bottom: nil, gap: 0, rest: editorScroll))
        split.addSubview(results)
        split.autosaveName = nil
        // As the designer's and the function editor's: 26 is their icon buttons' height.
        let barStrip = ToolbarStrip(bar, padding: NSSize(width: 8, height: 6), rowHeight: 26, hasLine: true)
        let content = StackedView(
            top: barStrip, bottom: nil, gap: 0,
            rest: split)
        padded.contentInset = 0
        padded.content = content
    }

    /// Return in the connection line: connect now, to see that it works.
    /// The driver for what the connection line says: the one whose URL it
    /// is, `mysql://` being MySQL's, or for text that is no driver's URL
    /// (blank, a `key=value` string), the tab's own.
    private func lineDriver() -> (any DatabaseDriver)? {
        guard savedConnectionID == nil else { return driver }
        return (connections?.registry ?? Drivers.registry).driver(forURL: connectionField.stringValue) ?? driver
    }

    /// A tab on no saved connection talks to whichever database its
    /// connection line is for.
    private func followConnectionLine() {
        guard let chosen = lineDriver(), chosen.id != driverID else { return }
        dropConnection()
        driverID = chosen.id
        driver = chosen
        sql.dialect = chosen.dialect
        showTarget()
    }

    @objc private func connectionEntered() {
        guard running == nil else { return }
        followConnectionLine()
        guard let driver else { return }
        running = Task { [weak self] in
            guard let self else { return }
            defer {
                running = nil
                scheduleIdleClose()
                showRunning(false)
            }
            do {
                _ = try await connected(driver)
                say("Connected.")
            } catch {
                say((error as? DatabaseError).map { QueryText.describe($0, in: "") }
                    ?? String(describing: error))
            }
            editor.window?.makeFirstResponder(editor)
        }
        showRunning(true)
    }
}

extension QueryPane: NSTextFieldDelegate {
    /// What was chosen was on the server the URL named before.
    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === connectionField else { return }
        clearChoices()
        showTarget()
    }
}

/// Where a query tab runs.
struct QueryTarget: Equatable {
    /// A saved connection's id, or nil when the URL says where.
    var connection: String?
    var url: String?
    var database: String?
    var schema: String?
}

/// One of the menus in a query tab's bar. It shows what is so, and its choices
/// are asked for as it opens.
final class TargetPicker: NSPopUpButton, NSMenuDelegate {
    struct Choice: Equatable {
        var id: String
        var title: String
        var icon: Icon
        var color: NSColor
    }

    private static let widest: CGFloat = 240
    private static let iconSize: CGFloat = 16
    /// What stands for a choice that has no icon of its own.
    private let icon: Icon
    private let color: NSColor

    var onOpen: (() -> Void)?
    var onChoose: ((String) -> Void)?
    private var shown: (current: Choice, choices: [Choice], note: String?)?

    init(label: String, icon: Icon, color: NSColor) {
        self.icon = icon
        self.color = color
        super.init(frame: .zero, pullsDown: false)
        autoenablesItems = false
        menu?.delegate = self
        target = self
        action = #selector(chosen)
        toolTip = label
        setAccessibilityLabel(label)
        (cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingTail
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A choice that is its own name, with the menu's icon.
    func choice(_ name: String) -> Choice { Choice(id: name, title: name, icon: icon, color: color) }

    /// Shows a choice by its id, listed or not, or the placeholder for none.
    /// The note is a line that cannot be chosen, such as why there are no more.
    func show(_ id: String?, placeholder: String, choices: [Choice], note: String? = nil) {
        let current =
            id.map { id in choices.first { $0.id == id } ?? choice(id) }
            ?? Choice(id: "", title: placeholder, icon: icon, color: color)
        if let shown, shown.current == current, shown.choices == choices, shown.note == note {
            // A choice just made may have been turned down.
            select(itemArray.first { $0.representedObject as? String == current.id })
            return
        }
        shown = (current, choices, note)
        removeAllItems()
        // Items and not titles: adding a title twice moves the first.
        func add(_ choice: Choice) {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = choice.id
            item.image = choice.icon.image(size: Self.iconSize, color: choice.color)
            menu?.addItem(item)
            if choice == current { select(item) }
        }
        if !choices.contains(current) {
            add(current)
            if id == nil { lastItem?.isEnabled = false }
        }
        choices.forEach(add)
        if let note {
            menu?.addItem(.separator())
            let item = NSMenuItem(title: note, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu?.addItem(item)
        }
        toolTip = "\(accessibilityLabel() ?? ""): \(current.title)"
        invalidateIntrinsicContentSize()
    }

    /// As wide as what it shows, not as its longest choice.
    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        let title = (titleOfSelectedItem ?? "") as NSString
        let text = title.size(withAttributes: [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize)]).width
        size.width = min(text.rounded(.up) + 40 + Self.iconSize + 6, Self.widest)
        return size
    }

    override var fittingSize: NSSize { intrinsicContentSize }

    func menuNeedsUpdate(_ menu: NSMenu) { onOpen?() }

    @objc private func chosen() {
        guard let id = selectedItem?.representedObject as? String else { return }
        onChoose?(id)
    }
}

/// Lays out by frame, top to bottom: a view at its fitting height, then
/// `rest` filling what is left, or `top` filling it above `bottom` at its
/// fitting height.
final class StackedView: NSView {
    private let top: NSView
    private let bottom: NSView?
    private let rest: NSView?
    private let gap: CGFloat

    init(top: NSView, bottom: NSView?, gap: CGFloat, rest: NSView? = nil) {
        self.top = top
        self.bottom = bottom
        self.rest = rest
        self.gap = gap
        super.init(frame: .zero)
        for view in [top, bottom, rest].compactMap({ $0 }) { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = bounds.width
        if let rest {
            let height = Self.height(of: top, width: width)
            top.frame = NSRect(x: 0, y: 0, width: width, height: height)
            rest.frame = NSRect(x: 0, y: height + gap, width: width, height: max(bounds.height - height - gap, 0))
        } else if let bottom {
            let height = min(Self.height(of: bottom, width: width), bounds.height)
            bottom.frame = NSRect(x: 0, y: bounds.height - height, width: width, height: height)
            top.frame = NSRect(x: 0, y: 0, width: width, height: max(bounds.height - height - gap, 0))
        }
    }
}

extension StackedView {
    fileprivate static func height(of view: NSView, width: CGFloat) -> CGFloat {
        view.isHidden ? 0 : (view as? RowView)?.height(forWidth: width) ?? view.fittingSize.height
    }
}

/// The start of a statement, over the editor that has the rest of it: in line
/// with its text, dimmed, and not to be edited.
final class StatementHead: NSView {
    private static let top: CGFloat = 6
    private let label = NSTextField(labelWithString: "")
    /// Those beside the editor, which move its text aside.
    weak var numbers: LineNumbers?

    var text: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            label.toolTip = newValue
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        // A long one still shows its name's end and the AS.
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        label.font = font
        label.textColor = text.withAlphaComponent(0.5)
        layer?.backgroundColor = background.cgColor
        superview?.needsLayout = true
    }

    override var fittingSize: NSSize { NSSize(width: 0, height: label.fittingSize.height + Self.top) }

    override func layout() {
        super.layout()
        // Where the editor's text starts, less what a label adds to its own.
        let right = PaddedView.padding + 2 + 5 - 2
        let left = right + (numbers?.ruleThickness ?? 0)
        label.frame = NSRect(x: left, y: 0, width: max(bounds.width - left - right, 0), height: bounds.height - Self.top)
    }
}

/// Lays out by frame, left to right: views at their fitting size, one in
/// the middle taking the width left and wrapping in it, then more at their
/// fitting size, the last of them given at most half the row.
final class RowView: NSView {
    private let leading: [NSView]
    private let flexible: NSView
    private let trailing: [NSView]
    private let spacing: CGFloat

    init(leading: [NSView], flexible: NSView, trailing: [NSView], spacing: CGFloat) {
        self.leading = leading
        self.flexible = flexible
        self.trailing = trailing
        self.spacing = spacing
        super.init(frame: .zero)
        for view in leading + [flexible] + trailing { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    private struct Placement {
        var view: NSView
        var x: CGFloat
        var size: NSSize
    }

    /// The width to cut views down to so that they fit: the widest give way
    /// first, and a short one keeps its room. No limit when they all fit.
    static func widest(_ widths: [CGFloat], in room: CGFloat) -> CGFloat {
        var left = room
        for (index, width) in widths.sorted().enumerated() {
            let share = left / CGFloat(widths.count - index)
            if width > share { return share.rounded(.down) }
            left -= width
        }
        return .greatestFiniteMagnitude
    }

    private func place(width: CGFloat) -> [Placement] {
        var placements: [Placement] = []
        var right = width
        for view in trailing.reversed() where !view.isHidden {
            var size = view.fittingSize
            size.width = min(size.width, width / 2)
            right -= size.width
            placements.append(Placement(view: view, x: right, size: size))
            right -= spacing
        }
        var x: CGFloat = 0
        let shown = leading.filter { !$0.isHidden }
        let room = max(right - spacing * CGFloat(max(shown.count - 1, 0)), 0)
        let widest = Self.widest(shown.map(\.fittingSize.width), in: room)
        for view in shown {
            var size = view.fittingSize
            size.width = min(size.width, widest)
            placements.append(Placement(view: view, x: x, size: size))
            x += size.width + spacing
        }
        let flexibleWidth = max(right - x, 0)
        var size = flexible.fittingSize
        if let field = flexible as? NSTextField {
            size = field.sizeThatFits(NSSize(width: flexibleWidth, height: .greatestFiniteMagnitude))
        }
        size.width = flexibleWidth
        placements.append(Placement(view: flexible, x: x, size: size))
        return placements
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        place(width: width).map(\.size.height).max() ?? 0
    }

    override func layout() {
        super.layout()
        let placements = place(width: bounds.width)
        let height = placements.map(\.size.height).max() ?? 0
        for placement in placements {
            // Centered on the row when one line high, else from the top.
            let y = placement.size.height < height && height < 40 ? ((height - placement.size.height) / 2).rounded() : 0
            placement.view.frame = NSRect(origin: NSPoint(x: placement.x, y: y), size: placement.size)
        }
    }
}

/// The rows of one result, in a table that builds only the rows on screen.
@MainActor
final class ResultGrid: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let scrollView = NSScrollView()
    /// Export Results was asked for.
    var onExport: (() -> Void)?
    /// The grid now shows rows, or no longer does.
    var onResultChange: ((Bool) -> Void)?
    /// The lines between cells, as one solid color.
    private(set) var borderFill = NSColor.separatorColor
    private var hasRows: Bool { !(result?.rows.isEmpty ?? true) }
    private var popover: NSPopover?
    private let table = ResultTableView()
    private var result: QueryResult?
    private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var textColor = NSColor.textColor
    private var rowColor = NSColor.clear
    private var stripeColor = NSColor.clear
    private var borderColor = NSColor.separatorColor
    private static let cellID = NSUserInterfaceItemIdentifier("cell")
    private static let rowID = NSUserInterfaceItemIdentifier("row")

    override init() {
        super.init()
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.style = .plain
        table.rows = { [weak self] indexes in
            guard let rows = self?.result?.rows else { return [] }
            return indexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
        }
        table.target = self
        table.doubleAction = #selector(viewClickedValue)
        table.menu = NSMenu()
        table.menu?.delegate = self
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        self.font = font
        textColor = text
        table.backgroundColor = background
        borderColor = text.withAlphaComponent(0.08)
        borderFill = background.blended(withFraction: 0.11, of: text) ?? background
        rowColor = background.blended(withFraction: 0.03, of: text) ?? background
        stripeColor = background.blended(withFraction: 0.06, of: text) ?? background
        scrollView.backgroundColor = background
        table.rowHeight = GridCell.rowHeight(for: font)
        show(result)
    }

    /// Shows a result's rows, or an empty grid for nil.
    func show(_ result: QueryResult?) {
        self.result = result
        for column in table.tableColumns { table.removeTableColumn(column) }
        let sample = result?.rows.prefix(200) ?? []
        let headerFont = GridHeaderCell.font(for: font)
        let width = { (text: String, font: NSFont) in (text as NSString).size(withAttributes: [.font: font]).width }
        for (index, column) in (result?.columns ?? []).enumerated() {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(index)"))
            let header = GridHeaderCell(textCell: column.name)
            header.font = headerFont
            header.textColor = textColor
            item.headerCell = header
            item.headerToolTip = column.typeName
            let widest = sample.reduce(width(column.name, headerFont)) { max($0, width(QueryText.cell($1[index] ?? "NULL"), font)) }
            item.width = min(max((widest + GridCell.padding.width * 2 + 2).rounded(.up), 48), 360)
            item.minWidth = 24
            table.addTableColumn(item)
        }
        table.reloadData()
        table.scrollRowToVisible(0)
        popover?.close()
        onResultChange?(hasRows)
    }

    // MARK: Viewing a value

    @objc private func viewClickedValue() {
        viewValue(row: table.clickedRow, column: table.clickedColumn)
    }

    /// Shows a cell's whole value, JSON laid out, in a popover by the cell.
    func viewValue(row: Int, column: Int) {
        guard let result, result.rows.indices.contains(row), result.columns.indices.contains(column),
            result.rows[row].indices.contains(column)
        else { return }
        let info = result.columns[column]
        let value = result.rows[row][column]
        var text = value ?? "NULL"
        if value != nil, CatalogIcon.valueKind(info.typeName) == .document { text = QueryText.prettyJSON(text) }

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.font = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
        textView.textColor = value == nil ? .secondaryLabelColor : .labelColor
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let characters = value.map { "\($0.count) characters" } ?? "NULL"
        let heading = NSTextField(labelWithString: "\(info.name) · \(info.typeName) · \(characters)")
        heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        heading.textColor = .secondaryLabelColor
        heading.lineBreakMode = .byTruncatingMiddle
        let stack = StackedView(top: heading, bottom: nil, gap: 6, rest: scroll)
        let box = InsetView(stack, by: 10)
        let controller = NSViewController()
        controller.view = box
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let height = min(max(CGFloat(lines) * GridCell.lineHeight(for: textView.font!) + 60, 120), 420)
        controller.preferredContentSize = NSSize(width: 520, height: height)

        popover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        self.popover = popover
        table.scrollColumnToVisible(column)
        popover.show(relativeTo: table.frameOfCell(atColumn: column, row: row), of: table, preferredEdge: .maxY)
        box.window?.makeFirstResponder(textView)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow, column = table.clickedColumn
        if row >= 0, column >= 0 {
            menu.addItem(item("View Value", #selector(viewClickedValue)))
            menu.addItem(item("Copy Value", #selector(copyClickedValue)))
            menu.addItem(.separator())
        }
        if hasRows {
            menu.addItem(item("Export Results…", #selector(exportResults)))
        }
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func copyClickedValue() {
        let row = table.clickedRow, column = table.clickedColumn
        guard let rows = result?.rows, rows.indices.contains(row), rows[row].indices.contains(column) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rows[row][column] ?? "", forType: .string)
    }

    // MARK: Export

    /// Opens the export wizard, which the pane puts up.
    @objc func exportResults() {
        guard hasRows, let onExport else { return NSSound.beep() }
        onExport()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { result?.rows.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue), let rows = result?.rows,
            rows.indices.contains(row), rows[row].indices.contains(column)
        else { return nil }
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? GridCell ?? GridCell()
        cell.identifier = Self.cellID
        if let value = rows[row][column] {
            cell.show(QueryText.cell(value), font: font, color: textColor)
        } else {
            cell.show("NULL", font: font, color: textColor.withAlphaComponent(0.4))
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: Self.rowID, owner: nil) as? GridRowView ?? GridRowView()
        view.identifier = Self.rowID
        view.fill = row % 2 == 1 ? stripeColor : rowColor
        view.border = borderColor
        view.needsDisplay = true
        return view
    }
}

/// A row padded inside its own edges, on a solid color or none: the
/// strip of buttons above the result grid, and the pane's other rows.
final class ToolbarStrip: NSView {
    private let row: RowView
    private let padding: NSSize
    /// The least height of its row, to match a bar with taller buttons.
    private let rowHeight: CGFloat
    var fill = NSColor.clear { didSet { needsDisplay = true } }
    /// A line under it, as `Divider` draws one, to set it apart from what is below.
    private let hasLine: Bool
    private var lineHeight: CGFloat { hasLine ? 1 : 0 }

    init(
        _ row: RowView, padding: NSSize = NSSize(width: 8, height: 5), rowHeight: CGFloat = 0, hasLine: Bool = false
    ) {
        self.row = row
        self.padding = padding
        self.rowHeight = rowHeight
        self.hasLine = hasLine
        super.init(frame: .zero)
        addSubview(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let inner = row.height(forWidth: max(bounds.width - padding.width * 2, 0))
        return NSSize(width: bounds.width, height: max(inner, rowHeight) + padding.height * 2 + lineHeight)
    }

    override func layout() {
        super.layout()
        row.frame = bounds.insetBy(dx: padding.width, dy: padding.height)
        row.frame.size.height -= lineHeight
        // A shorter row goes in the middle.
        let inner = row.height(forWidth: row.frame.width)
        if inner < rowHeight { row.frame = row.frame.insetBy(dx: 0, dy: ((row.frame.height - inner) / 2).rounded(.down)) }
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
        guard hasLine else { return }
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
}

/// One view kept a fixed distance inside its own edges.
private final class InsetView: NSView {
    private let inset: CGFloat
    init(_ content: NSView, by inset: CGFloat) {
        self.inset = inset
        super.init(frame: .zero)
        addSubview(content)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        subviews.first?.frame = bounds.insetBy(dx: inset, dy: inset)
    }
}

/// One cell of the result grid: a single line of text, inset evenly on every side.
final class GridCell: NSView {
    static let padding = NSSize(width: 6, height: 12)
    private var text = NSAttributedString()
    private var lineHeight: CGFloat = 0

    /// A line of the font, the padding above and below it, and the border under the row.
    static func rowHeight(for font: NSFont) -> CGFloat {
        lineHeight(for: font) + padding.height * 2 + 1
    }

    private static var lineHeights: [NSFont: CGFloat] = [:]

    static func lineHeight(for font: NSFont) -> CGFloat {
        if let known = lineHeights[font] { return known }
        let height = NSLayoutManager().defaultLineHeight(for: font).rounded(.up)
        lineHeights[font] = height
        return height
    }

    /// The font with digits of one width, so numbers line up down a column.
    static func evenDigits(_ font: NSFont) -> NSFont {
        let even = font.fontDescriptor.addingAttributes([
            .featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]
        ])
        return NSFont(descriptor: even, size: font.pointSize) ?? font
    }

    override var isFlipped: Bool { true }

    func show(_ string: String, font: NSFont, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        lineHeight = Self.lineHeight(for: font)
        setAccessibilityLabel(string)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = NSRect(x: Self.padding.width, y: Self.padding.height,
                          width: max(bounds.width - Self.padding.width * 2, 0), height: lineHeight)
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
}

/// A column header of the result grid: its title inset like the cells below it, in the grid's font.
/// It keeps its font and color in the cell's own `font` and `textColor`, never in Swift stored
/// properties: AppKit copies cells with `NSCopyObject`, which does not retain those, and a
/// copy drawn later (the header redraws when the app goes to the background) crashed.
final class GridHeaderCell: NSTableHeaderCell {
    static func font(for font: NSFont) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let titleFont = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let title = NSAttributedString(
            string: stringValue,
            attributes: [.font: titleFont, .foregroundColor: textColor ?? .headerTextColor, .paragraphStyle: style])
        let lineHeight = GridCell.lineHeight(for: titleFont)
        let rect = NSRect(x: cellFrame.minX + GridCell.padding.width, y: (cellFrame.midY - lineHeight / 2).rounded(),
                          width: max(cellFrame.width - GridCell.padding.width * 2, 0), height: lineHeight)
        title.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// A row of the result grid: its stripe, and a border under it and after each column.
final class GridRowView: NSTableRowView {
    var fill = NSColor.clear
    var border = NSColor.separatorColor

    override func drawBackground(in dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
        border.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill()
        guard let table = superview as? NSTableView else { return }
        for index in table.tableColumns.indices {
            let edge = table.rect(ofColumn: index).maxX
            NSRect(x: edge - 1, y: 0, width: 1, height: bounds.height).fill()
        }
    }
}

/// Command-C copies the selected rows, whole, as tab-separated text.
final class ResultTableView: NSTableView {
    var rows: ((IndexSet) -> [[String?]])?

    @objc func copy(_ sender: Any?) {
        guard let rows = rows?(selectedRowIndexes), !rows.isEmpty else { return NSSound.beep() }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(QueryText.tabSeparated(rows), forType: .string)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
        return super.validateUserInterfaceItem(item)
    }
}

extension QueryPane: SavedConnectionUser {
    var connectedDatabase: String? { reportedDatabase ?? nil }

    /// Turned off in the Connections panel: stop, and close.
    func letGoOfConnection() {
        guard connection != nil else { return }
        connection?.cancel()
        running?.cancel()
        dropConnection()
        sayStatus("Disconnected from the Connections panel; the next run connects again")
    }
}
