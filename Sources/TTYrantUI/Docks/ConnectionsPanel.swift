import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// What a window's Connections panel shows and asks for. The saved
/// connections and what is open come from the app's store; the window
/// controller does the rest.
@MainActor
@Observable
final class ConnectionsPanelModel: HistoryPanel {
    let store: ConnectionStore
    var font = NSFont.systemFont(ofSize: 13)
    var selected: String?
    /// Open rows, by path: a connection's id, then the names of the rows below
    /// it, folders among them, joined by `/`.
    var expanded: Set<String> = []
    /// Whether a database's system schemas are listed.
    var showsSystemSchemas = false
    /// Whether turning a connection on opens the database it is on.
    var opensCurrentDatabase = false
    /// Connections turned on from the panel whose own database is still to
    /// be opened, once it is listed.
    @ObservationIgnored private var toOpen: Set<String> = []
    /// The row whose name is being typed in it, and the text so far.
    var renaming: Renaming?
    @ObservationIgnored var renamings = 0
    struct Renaming {
        /// Tells one renaming from the next, of the same row too.
        let id: Int
        /// The row's.
        let path: String
        let oldName: String
        var name: String
        /// Takes the name typed. False when it cannot have that one, once the
        /// user has been told why.
        let rename: @MainActor (String) -> Bool
    }
    /// Bumped when a key or the search selects a row, for the tree to scroll to it.
    var keyMoves = 0
    /// The `keyMoves` the tree last scrolled for: behind when a row was
    /// selected while the panel was not on show.
    @ObservationIgnored fileprivate var followedMoves = 0
    /// What was typed to find a row, and when its last letter was.
    @ObservationIgnored var typed = ""
    @ObservationIgnored var typedAt = Date.distantPast

    /// What of a catalog is listed: all of it, or what is not the server's own.
    func listed(_ catalog: [CatalogNode], on id: String) -> [CatalogNode] {
        guard !showsSystemSchemas, let driver = driver(of: id) else { return catalog }
        return catalog.filter { !driver.isSystemSchema($0.name) }
    }

    /// The folders a schema has, or a database without schemas. An empty one
    /// shows too, but for the functions of a system schema: those are not
    /// read, so an empty folder would say there are none.
    func folders(_ nodes: [CatalogNode], schema: String?, on id: String) -> [CatalogFolder] {
        guard let schema, driver(of: id)?.isSystemSchema(schema) == true else { return CatalogFolder.allCases }
        return CatalogFolder.allCases.filter { $0 != .functions || !$0.contents(of: nodes).isEmpty }
    }

    /// What New offers in a folder: tables where the driver can design
    /// them, else what it has a statement for, and nothing in a system schema.
    func creatable(
        in folder: CatalogFolder, database: String? = nil, schema: String?, on id: String
    ) -> [CatalogObject.Kind] {
        guard let driver = driver(of: id), schema.map(driver.isSystemSchema) != true else { return [] }
        return folder.kinds.filter {
            if $0 == .table, driver.capabilities.canDesignTables { return database.map(driver.isSystemDatabase) != true }
            return driver.template(creating: $0, named: "x") != nil
        }
    }

    /// Whether a table can be opened in the designer.
    func canDesign(_ table: CatalogObject, database: String?, on id: String) -> Bool {
        table.kind == .table && driver(of: id)?.capabilities.canDesignTables == true
            && canChangeTables(database: database, schema: table.schema, on: id)
    }

    /// Whether a view, a function or a procedure can be opened in an editor.
    func canEdit(_ object: CatalogObject, database: String?, on id: String) -> Bool {
        guard let capabilities = driver(of: id)?.capabilities else { return false }
        return (object.kind.isRoutine ? capabilities.canEditRoutines : capabilities.replaceableKinds.contains(object.kind))
            && canChangeTables(database: database, schema: object.schema, on: id)
    }

    func edit(_ object: CatalogObject, database: String?, on id: String) {
        object.kind.isRoutine ? onEditRoutine(id, database, object) : onEditView(id, database, object)
    }

    /// A call of a function or a procedure to fill in; nil where it has none.
    func call(_ node: CatalogNode, schema: String?, on id: String) -> String? {
        guard let driver = driver(of: id), CatalogObject(node)?.kind.isRoutine == true else { return nil }
        return driver.call(node, named: QueryText.qualified(node.name, schema: schema, in: driver.dialect))
    }

    /// What can be done to keep a table in shape.
    func maintenance(of table: CatalogObject, on id: String) -> [TableMaintenance] {
        (driver(of: id)?.capabilities.maintenance ?? []).filter { table.kind != .foreignTable || $0.takesForeignTables }
    }

    /// Not a foreign table: a copy would be a table here, not one there.
    func canDuplicate(_ table: CatalogObject, database: String?, on id: String) -> Bool {
        table.kind == .table && driver(of: id)?.capabilities.duplicateParts != nil
            && canChangeTables(database: database, schema: table.schema, on: id)
    }

    /// Whether Truncate, Drop and Refresh Data are offered, on functions too: not in a schema or a database
    /// that is the server's own.
    func canChangeTables(database: String?, schema: String?, on id: String) -> Bool {
        guard let driver = driver(of: id) else { return false }
        return database.map(driver.isSystemDatabase) != true && schema.map(driver.isSystemSchema) != true
    }

    func hasSchemas(_ id: String) -> Bool { driver(of: id)?.hasSchemas ?? true }

    /// What the selected row is on: its connection, and its database and
    /// schema as far as it is in one. Names can hold the `/` that joins them,
    /// so the longest that fits is taken.
    var selectedPlace: (connection: String, database: String?, schema: String?)? {
        guard let selected else { return nil }
        func longest(_ names: [String], under root: String) -> String? {
            names.filter { selected == root + $0 || selected.hasPrefix(root + $0 + "/") }.max { $0.count < $1.count }
        }
        guard let id = longest(store.saved.connections.map(\.id), under: "") else { return nil }
        var database: String?
        if case .connected(_, let databases?, _) = store.state(id) {
            database = longest(databases, under: id + "/")
            if database == nil { return (id, nil, nil) }
        }
        guard hasSchemas(id), case .loaded(let nodes)? = store.catalog(id, database: database) else {
            return (id, database, nil)
        }
        return (id, database, longest(nodes.map(\.name), under: "\(id)/\(database ?? "")/"))
    }

    private func driver(of id: String) -> (any DatabaseDriver)? {
        store.saved.connection(id).flatMap(store.driver)
    }

    /// The connection's own database has been listed: opened if the
    /// settings ask for it, once per turning on.
    func listedCurrent(_ id: String, _ database: String) {
        guard toOpen.remove(id) != nil, opensCurrentDatabase else { return }
        openDatabase(id, database)
    }

    @ObservationIgnored var onNew: () -> Void = {}
    @ObservationIgnored var onEdit: (String) -> Void = { _ in }
    @ObservationIgnored var onRemove: (String) -> Void = { _ in }
    /// Disconnect was chosen on a connection, or on one of its databases. The
    /// tabs on it are asked about before it is turned off.
    @ObservationIgnored var onDisconnect: (String, String?) -> Void = { _, _ in }
    /// A connection's id, the database when it is not the connection's own,
    /// and the schema when the row is one or in one.
    @ObservationIgnored var onOpenQuery: (String, String?, String?) -> Void = { _, _, _ in }
    @ObservationIgnored var onOpenSavedQuery: (SavedQuery) -> Void = { _ in }
    @ObservationIgnored var onRunSavedQuery: (SavedQuery) -> Void = { _ in }
    /// The query and the name typed for it. False when it cannot have that
    /// one, once the user has been told why.
    @ObservationIgnored var onRenameSavedQuery: (SavedQuery, String) -> Bool = { _, _ in true }
    @ObservationIgnored var onDuplicateSavedQuery: (SavedQuery) -> Void = { _ in }
    @ObservationIgnored var onDeleteSavedQuery: (SavedQuery) -> Void = { _ in }
    /// A connection's id, its database, the schema if the table has one, and the table.
    @ObservationIgnored var onOpenTable: (String, String?, String?, String) -> Void = { _, _, _, _ in }
    /// A connection's id, its database, and the object whose DDL to show.
    @ObservationIgnored var onViewDDL: (String, String?, CatalogObject) -> Void = { _, _, _ in }
    /// The same, to copy it.
    @ObservationIgnored var onCopyDDL: (String, String?, CatalogObject) -> Void = { _, _, _ in }
    /// A connection's id, its database, the table or view, and what of it to export.
    @ObservationIgnored var onExport: (String, String?, CatalogObject, TableExport) -> Void = { _, _, _, _ in }
    /// A connection's id, its database, the table, view or function, and what to do to it once the user has confirmed.
    @ObservationIgnored var onChangeTable: (String, String?, CatalogObject, TableChange) -> Void = { _, _, _, _ in }
    /// A connection's id, its database, the table and the new name for it.
    /// False when it kept the old one, once the user has been told why.
    @ObservationIgnored var onRenameTable: (String, String?, CatalogObject, String) async -> Bool = { _, _, _, _ in true }
    /// A connection's id, its database, the table to copy, and whether with its rows.
    @ObservationIgnored var onDuplicateTable: (String, String?, CatalogObject) -> Void = { _, _, _ in }
    /// A connection's id, its database, the table, and what to do to keep it in shape.
    @ObservationIgnored var onMaintainTable: (String, String?, CatalogObject, TableMaintenance) -> Void = { _, _, _, _ in }
    /// A connection's id, its database, and the table to open in the designer.
    @ObservationIgnored var onDesignTable: (String, String?, CatalogObject) -> Void = { _, _, _ in }
    /// The same, of the view to edit.
    @ObservationIgnored var onEditView: (String, String?, CatalogObject) -> Void = { _, _, _ in }
    /// The same, of the function or procedure to edit.
    @ObservationIgnored var onEditRoutine: (String, String?, CatalogObject) -> Void = { _, _, _ in }
    /// A connection's id, its database, the schema if it has them, and the
    /// call to put in a query tab.
    @ObservationIgnored var onExecute: (String, String?, String?, String) -> Void = { _, _, _, _ in }
    /// A connection's id, its database, the schema if it has them, and what to create.
    @ObservationIgnored var onCreate: (String, String?, String?, CatalogObject.Kind) -> Void = { _, _, _, _ in }
    @ObservationIgnored var onHide: () -> Void = {}
    /// Called with each row the user goes to, for the window's history.
    @ObservationIgnored var onVisit: (Place) -> Void = { _ in }
    /// Called when a row is clicked, to give the tree the keyboard.
    @ObservationIgnored var onTakeKeyboard: () -> Void = {}
    /// Called on Escape, to give the keyboard back to the active pane.
    @ObservationIgnored var onReturnKeyboard: () -> Void = {}

    init(store: ConnectionStore) {
        self.store = store
    }

    /// Turns a connection on. One that is on shows its databases; there is
    /// nothing to fold.
    func connect(_ id: String) {
        selected = id
        switch store.state(id) {
        case .disconnected, .failed:
            toOpen.insert(id)
            store.connect(id)
        case .connecting, .connected:
            break
        }
    }

    func disconnect(_ id: String) {
        store.disconnect(id)
        collapse(under: id)
    }

    /// Turns a database on: reads its schemas and shows them.
    func openDatabase(_ id: String, _ database: String) {
        let path = "\(id)/\(database)"
        selected = path
        store.loadCatalog(id, database: database)
        expanded.insert(path)
    }

    func closeDatabase(_ id: String, _ database: String) {
        store.closeDatabase(id, database)
        collapse(under: "\(id)/\(database)")
    }

    /// A query ran there: the connection and its database are turned on
    /// and opened, whatever was off before, and so are the schemas it
    /// named (`named`: every name written before a dot, of which only the
    /// schemas count), or the `current` one when it named none. The folders
    /// below stay as the user left them, and so does the selection. The
    /// catalog is read either way: completion takes its names from it.
    func reveal(_ id: String, database: String?, named: [String], current: String?) {
        guard store.saved.connection(id) != nil else { return }
        switch store.state(id) {
        case .disconnected, .failed:
            store.connect(id)
        case .connecting, .connected:
            break
        }
        if let database { expanded.insert("\(id)/\(database)") }
        whenRead(id, database) { [weak self] catalog in
            guard let self, hasSchemas(id) else { return }
            let root = "\(id)/\(database ?? "")"
            let schemas = Set(catalog.map(\.name))
            let opened = named.filter(schemas.contains)
            for schema in opened.isEmpty ? [current].compactMap({ $0 }) : opened {
                expanded.insert("\(root)/\(schema)")
            }
        }
    }

    /// Selects a row, opening those above it. It connects and reads nothing.
    func show(_ path: String, under parents: [String]) {
        expanded.formUnion(parents)
        selected = path
        keyMoves += 1
    }

    /// Selects a table's row, if the tree has its database open.
    func showTable(_ name: String, _ id: String, database: String?, schema: String?) {
        guard case .loaded? = store.catalog(id, database: database) else { return }
        let root = "\(id)/\(database ?? "")"
        let parent = schema.map { "\(root)/\($0)" } ?? root
        let folder = CatalogFolder.tables.path(under: parent)
        show("\(folder)/\(name)", under: [id, root, parent, folder])
    }

    /// Runs `then` with a database's catalog once it is read, reading it
    /// when the connection is on and nobody has asked yet, even with the
    /// panel hidden. Given up when it fails or the connection goes off.
    private func whenRead(_ id: String, _ database: String?, then: @escaping @MainActor ([CatalogNode]) -> Void) {
        @MainActor final class Waiting { var isOver = false }
        let waiting = Waiting()
        let seen = withObservationTracking {
            (store.state(id), store.catalog(id, database: database))
        } onChange: {
            Task { @MainActor [weak self] in
                guard !waiting.isOver else { return }
                waiting.isOver = true
                self?.whenRead(id, database, then: then)
            }
        }
        switch seen {
        case (_, .loaded(let nodes)?):
            waiting.isOver = true
            then(nodes)
        case (.connected, nil):
            store.loadCatalog(id, database: database)
        case (.disconnected, _), (.failed, _), (_, .failed?):
            waiting.isOver = true
        default:
            break
        }
    }

    private func collapse(under path: String) {
        expanded = expanded.filter { $0 != path && !$0.hasPrefix(path + "/") }
    }
}

/// What a schema's contents are grouped in, or those of a database without
/// schemas. The raw value is what the row says.
enum CatalogFolder: String, CaseIterable {
    case tables = "Tables"
    case views = "Views"
    case functions = "Functions"

    /// What goes in it, in the order New offers them.
    var kinds: [CatalogObject.Kind] {
        switch self {
        case .tables: [.table, .foreignTable]
        case .views: [.view, .materializedView]
        case .functions: [.function, .procedure]
        }
    }

    /// Drawn as the first of its kinds is.
    var style: CatalogIcon.Style { CatalogIcon.style(CatalogNode(name: rawValue, kind: kinds[0].rawValue)) }

    /// Not what an extension brought: dozens of functions, among which the
    /// user's own few are lost.
    func contents(of nodes: [CatalogNode]) -> [CatalogNode] {
        nodes.filter { node in
            !node.isFromExtension && CatalogObject.Kind(rawValue: node.kind).map(kinds.contains) == true
        }
    }

    func path(under parent: String) -> String { "\(parent)/\(rawValue)" }
}

extension CatalogNode {
    /// Tells it from the others in its folder: functions can share a name, and
    /// so can a function and a procedure.
    var rowName: String { signature.map { "\(kind) \(name)(\($0))" } ?? name }

    /// Its name as it reads: a function's or procedure's with its arguments.
    var title: String { name + (signature.map { "(\($0))" } ?? "") }

    /// What is beside the title. Not what a function returns: on its own,
    /// `trigger` reads as what the function is.
    var note: String? { kind == "function" ? nil : detail }

    /// What the pointer resting on it says.
    var help: String {
        guard let detail else { return "\(kind) \(title)" }
        return kind == "function" ? "\(title)\nReturns \(detail)" : "\(title): \(detail)"
    }
}

/// The arrow that folds a row, and the only thing a click folds it by. A row
/// without one keeps its room, so the icons line up.
private struct Chevron: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow

    var body: some View {
        Button {
            model.onTakeKeyboard()
            model.toggle(row)
        } label: {
            FoldArrow(isOpen: row.isOpen)
                .frame(width: 12, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(row.canOpen ? 1 : 0)
        .disabled(!row.canOpen)
        .help(row.isOpen ? "Collapse" : "Expand")
        .accessibilityLabel("Contents")
        .foldState(isOpen: row.isOpen)
        .accessibilityHidden(!row.canOpen)
    }
}

private extension View {
    /// The part of a row that a double click opens: all of it but its buttons.
    /// A double click on the row itself would hold each button's click until
    /// a second one could be ruled out. The first click gives the tree the
    /// keyboard; the second does not, as what it opened may have it by then.
    func opens(_ row: ConnectionsRow, in model: ConnectionsPanelModel, minHeight: CGFloat = 22) -> some View {
        frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { model.activate(row) }
            .simultaneousGesture(TapGesture().onEnded {
                let event = NSApplication.shared.currentEvent
                let isSecond = event.map { [.leftMouseDown, .leftMouseUp].contains($0.type) && $0.clickCount > 1 } ?? false
                if !isSecond { model.onTakeKeyboard() }
            })
    }
}

/// A row's fill: selected, under the pointer, or nothing.
@MainActor private func rowFill(selected: Bool, hovered: Bool) -> Color {
    selected ? Color.part(.selectedRow) : (hovered ? Color.part(.rowHover) : .clear)
}

struct ConnectionsPanelView: View {
    let model: ConnectionsPanelModel

    @MainActor
    static func hosted(_ model: ConnectionsPanelModel) -> ConnectionsPanelHostingView {
        let view = ConnectionsPanelHostingView(model: model)
        view.sizingOptions = []
        model.onTakeKeyboard = { [weak view] in view?.takeKeyboard() }
        return view
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Connections")
                    .font(Font(model.font as CTFont).weight(.semibold))
                    .foregroundStyle(Color.part(.text))
                Spacer()
                IconButton(icon: .add, help: "New Connection", action: model.onNew)
                IconButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if model.store.saved.connections.isEmpty {
                VStack(spacing: 10) {
                    Text("No saved connections")
                        .foregroundStyle(Color.part(.secondaryText))
                    Button("New Connection…", action: model.onNew)
                }
                .font(Font(model.font as CTFont))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            TreeRows(model: model)
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                    }
                    .background(KeyFollower(model: model) { proxy.scrollTo($0) })
                }
            }
        }
        .font(Font(model.font as CTFont))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }
}

/// Scrolls to the row a key or the search selected. A view of its own, so that a key
/// draws only what it changes.
private struct KeyFollower: View {
    let model: ConnectionsPanelModel
    let scroll: (String) -> Void

    var body: some View {
        Color.clear
            .onChange(of: model.keyMoves, follow)
            .onAppear(perform: follow)
    }

    private func follow() {
        guard model.followedMoves != model.keyMoves else { return }
        model.followedMoves = model.keyMoves
        if let selected = model.selected { scroll(selected) }
    }
}

private struct TreeRows: View {
    let model: ConnectionsPanelModel

    var body: some View {
        ForEach(model.rows) { TreeRowView(model: model, row: $0) }
    }
}

private struct TreeRowView: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow

    var body: some View {
        switch row.content {
        case .connection(let connection):
            ConnectionRow(model: model, row: row, connection: connection)
        case .database(let database):
            DatabaseRow(model: model, row: row, connection: row.connection, database: database)
                .onAppear {
                    if case .connected(_, _, let current) = model.store.state(row.connection), database == current {
                        model.listedCurrent(row.connection, database)
                    }
                }
        case .schema(let node):
            SchemaRow(model: model, row: row, node: node)
        case .folder(let folder, let contents):
            FolderRow(model: model, row: row, folder: folder, contents: contents)
        case .object(let node), .column(let node, _):
            CatalogRow(model: model, row: row, node: node)
        case .queries(let queries):
            QueriesFolder(model: model, row: row, queries: queries)
                .onAppear { model.store.queries.load(connection: row.connection, database: row.database) }
        case .query(let query):
            SavedQueryRow(model: model, row: row, query: query)
        case .connecting:
            LoadingRow(depth: row.depth, text: "Connecting…")
        case .connectionFailed(let message):
            FailureRow(depth: row.depth, message: message) {
                Button("Retry") { model.store.connect(row.connection) }
                Button("Edit…") { model.onEdit(row.connection) }
            }
        case .reading:
            LoadingRow(depth: row.depth, text: "Reading…")
                .onAppear { model.store.loadCatalog(row.connection, database: row.database) }
        case .readingFailed(let message):
            FailureRow(depth: row.depth, message: message) {
                Button("Retry") { model.store.loadCatalog(row.connection, database: row.database) }
            }
        case .nothing:
            Text("Nothing here")
                .foregroundStyle(Color.part(.faintText))
                .padding(.leading, indent(row.depth))
                .frame(minHeight: 22)
        }
    }
}

/// The indent of one level of the tree.
private let indentStep: CGFloat = 14

private struct ConnectionRow: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow
    let connection: SavedConnection
    @State private var isHovered = false

    private var state: ConnectionStore.State { model.store.state(connection.id) }
    private var driver: (any DatabaseDriver)? { model.store.driver(of: connection) }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                LampIcon(icon: .driver(connection.driver), lamp: driver == nil ? .unavailable : lamp)
                    .help("\(driver?.name ?? connection.driver), \((driver == nil ? .unavailable : lamp).meaning)")
                Text(connection.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if driver == nil {
                    Text("unavailable")
                        .foregroundStyle(Color.part(.faintText))
                        .help("This build of TTYrant has no driver for “\(connection.driver)”.")
                }
            }
            .opens(row, in: model, minHeight: 26)
            if driver != nil, isHovered {
                Button {
                    model.onOpenQuery(connection.id, nil, nil)
                } label: {
                    IconView(.compose)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.text))
                .help("New Query Tab")
            }
        }
        .foregroundStyle(Color.part(.text))
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(rowFill(selected: model.selected == connection.id, hovered: isHovered)))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .simultaneousGesture(TapGesture().onEnded { model.visit(connection.id) })
        .contextMenu { ConnectionsRowMenu(model: model, row: row) }
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(model.selected == connection.id ? [.isButton, .isSelected] : .isButton)
    }

    /// On while the panel shows what it read, or a query tab is connected.
    private var lamp: Lamp {
        let tabs = model.store.isLive(connection.id)
        switch state {
        case .connected: return .on
        case .connecting: return .busy
        case .failed: return tabs ? .on : .failed
        case .disconnected: return tabs ? .on : .off
        }
    }

    private var helpText: String {
        switch state {
        case .connected(let summary, _, _): summary
        case .failed(let message): message
        default: connection.name
        }
    }
}

/// The indent of a row's contents at a depth of the tree.
private func indent(_ depth: Int) -> CGFloat { 6 + CGFloat(depth) * indentStep + 10 }

/// One database on a server.
private struct DatabaseRow: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow
    let connection: String
    let database: String
    @State private var isHovered = false

    private var path: String { row.id }

    /// Lit while its schemas are read, whether or not they show.
    private var lamp: Lamp {
        switch model.store.catalog(connection, database: database) {
        case .loaded?: .on
        case .failed?: .failed
        case .loading?: .busy
        case nil: model.store.isLive(connection, database: database) ? .on : .off
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Chevron(model: model, row: row)
            HStack(spacing: 4) {
                LampIcon(icon: .databaseFilled, lamp: lamp)
                    .help("Database, \(lamp.meaning)")
                Text(database)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(Color.part(.text))
                Spacer(minLength: 4)
            }
            .opens(row, in: model)
            if isHovered {
                Button {
                    model.onOpenQuery(connection, database, nil)
                } label: {
                    IconView(.compose)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.text))
                .help("New Query Tab on \(database)")
            }
        }
        .padding(.leading, 2 + indentStep)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 5).fill(rowFill(selected: model.selected == path, hovered: isHovered)))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .simultaneousGesture(TapGesture().onEnded { model.visit(path) })
        .contextMenu { ConnectionsRowMenu(model: model, row: row) }
        .accessibilityAddTraits(model.selected == path ? .isSelected : [])
    }
}

private struct LoadingRow: View {
    let depth: Int
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(text).foregroundStyle(Color.part(.secondaryText))
        }
        .padding(.leading, indent(depth))
        .frame(minHeight: 22)
    }
}

/// Why there is nothing to show, and what to do about it.
private struct FailureRow<Buttons: View>: View {
    let depth: Int
    let message: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message)
                .foregroundStyle(Color.part(.failure))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack { buttons }
                .controlSize(.small)
        }
        .padding(.leading, indent(depth))
        .padding(.vertical, 4)
    }
}

/// What a row of a database's tree is drawn on: its indent, its fill, and a
/// click that selects it.
private struct TreeRow: ViewModifier {
    let model: ConnectionsPanelModel
    let path: String
    let depth: Int
    /// What the button shown under the pointer does, for a row that has it.
    var onNewQuery: (() -> Void)?
    @State private var isHovered = false

    func body(content: Content) -> some View {
        HStack(spacing: 4) {
            content
            if let onNewQuery, isHovered {
                Button(action: onNewQuery) { IconView(.compose) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.part(.text))
                    .help("New Query Tab")
            }
        }
            .padding(.leading, 2 + CGFloat(depth) * indentStep)
            .padding(.trailing, 6)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(rowFill(selected: model.selected == path, hovered: isHovered)))
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .simultaneousGesture(TapGesture().onEnded { model.visit(path) })
            .accessibilityAddTraits(model.selected == path ? .isSelected : [])
    }
}

private struct RowTitle: View {
    let text: String
    let isSelected: Bool

    var body: some View {
        Text(text)
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(Color.part(.text))
    }
}

private struct SchemaRow: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow
    let node: CatalogNode

    var body: some View {
        HStack(spacing: 4) {
            Chevron(model: model, row: row)
            HStack(spacing: 4) {
                // Always in its own color: gray would say it is not connected.
                IconView(.cube)
                    .frame(width: 18)
                    .foregroundStyle(Color(nsColor: CatalogIcon.schemaColor))
                    .help(CatalogIcon.meaning(node))
                RowTitle(text: node.name, isSelected: model.selected == row.id)
                Spacer(minLength: 0)
            }
            // A double click opens it; only the chevron folds.
            .opens(row, in: model)
        }
        .modifier(TreeRow(model: model, path: row.id, depth: row.depth) {
            model.onOpenQuery(row.connection, row.database, row.schema)
        })
        .contextMenu { ConnectionsRowMenu(model: model, row: row) }
        .help("\(node.kind) \(node.name)")
    }
}

/// A folder of a schema, or of a database without schemas.
private struct FolderRow: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow
    let folder: CatalogFolder
    let contents: [CatalogNode]

    var body: some View {
        HStack(spacing: 4) {
            Chevron(model: model, row: row)
            HStack(spacing: 4) {
                IconView(folder.style.icon)
                    .foregroundStyle(Color(nsColor: folder.style.color))
                RowTitle(text: folder.rawValue, isSelected: model.selected == row.id)
                Spacer(minLength: 0)
            }
            .opens(row, in: model)
        }
        .modifier(TreeRow(model: model, path: row.id, depth: row.depth))
        .contextMenu { ConnectionsRowMenu(model: model, row: row) }
        .help(contents.isEmpty ? "No \(folder.rawValue.lowercased())" : folder.rawValue)
    }
}

/// The folder of the queries saved with a database.
private struct QueriesFolder: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow
    let queries: [SavedQuery]

    var body: some View {
        HStack(spacing: 4) {
            Chevron(model: model, row: row)
            HStack(spacing: 4) {
                IconView(.document)
                    .foregroundStyle(Color(nsColor: CatalogIcon.queryColor))
                RowTitle(text: "Queries", isSelected: model.selected == row.id)
                Spacer(minLength: 0)
            }
            .opens(row, in: model)
        }
        .modifier(TreeRow(model: model, path: row.id, depth: row.depth))
        .contextMenu { ConnectionsRowMenu(model: model, row: row) }
        .help(queries.isEmpty ? "No saved queries" : "Saved queries")
    }
}

private struct SavedQueryRow: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow
    let query: SavedQuery

    var body: some View {
        HStack(spacing: 4) {
            Chevron(model: model, row: row)
            HStack(spacing: 4) {
                IconView(.document)
                    .foregroundStyle(Color(nsColor: CatalogIcon.queryColor))
                if let renaming = model.renaming, renaming.path == row.id {
                    RenameBox(model: model, renaming: renaming)
                } else {
                    HStack(spacing: 0) {
                        RowTitle(text: query.name, isSelected: model.selected == row.id)
                        Spacer(minLength: 0)
                    }
                    .opens(row, in: model)
                }
            }
        }
        .modifier(TreeRow(model: model, path: row.id, depth: row.depth))
        .contextMenu { ConnectionsRowMenu(model: model, row: row) }
        .help("Saved query \(query.name)")
    }
}

/// The field a row's name turns into, with its frame.
private struct RenameBox: View {
    let model: ConnectionsPanelModel
    let renaming: ConnectionsPanelModel.Renaming

    var body: some View {
        RenameField(model: model, renaming: renaming)
            .id(renaming.id)
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.part(.accent)))
    }
}

/// A row's name while it is changed, all of it selected at first.
/// Return and a click elsewhere take what was typed; Escape leaves the name as
/// it was. AppKit's own field: SwiftUI's does not hear of the tree taking the
/// keyboard from it.
private struct RenameField: NSViewRepresentable {
    let model: ConnectionsPanelModel
    let renaming: ConnectionsPanelModel.Renaming

    func makeNSView(context: Context) -> Field {
        let field = Field(string: renaming.name)
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = false
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel("Name")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.font = model.font
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model, id: renaming.id) }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Not while the row is being laid out.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, currentEditor() == nil else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        private let model: ConnectionsPanelModel
        private let id: Int

        init(model: ConnectionsPanelModel, id: Int) {
            self.model = model
            self.id = id
        }

        func controlTextDidChange(_ note: Notification) {
            guard model.renaming?.id == id, let field = note.object as? NSTextField else { return }
            model.renaming?.name = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline): model.finishRenaming(id, .return)
            case #selector(NSResponder.cancelOperation): model.finishRenaming(id, .escape)
            default: return false
            }
            return true
        }

        func controlTextDidEndEditing(_ note: Notification) {
            // Later: it may put up an alert, and the window is changing its first responder.
            Task { [model, id] in model.finishRenaming(id, .leaving) }
        }
    }
}

/// A table, a view or a function, or a column of one.
private struct CatalogRow: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow
    let node: CatalogNode

    var body: some View {
        HStack(spacing: 4) {
            Chevron(model: model, row: row)
            if let renaming = model.renaming, renaming.path == row.id {
                HStack(spacing: 4) {
                    icon
                    RenameBox(model: model, renaming: renaming)
                }
            } else {
                HStack(spacing: 4) {
                    icon
                    RowTitle(text: node.title, isSelected: model.selected == row.id)
                    if let note = node.note {
                        Text(note)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(Color.part(.faintText))
                    }
                    Spacer(minLength: 0)
                }
                // A double click opens a table in a query tab; only the chevron folds.
                .opens(row, in: model)
            }
        }
        .modifier(TreeRow(model: model, path: row.id, depth: row.depth))
        .contextMenu { ConnectionsRowMenu(model: model, row: row) }
        .help(node.help)
    }

    private var icon: some View {
        let style = CatalogIcon.style(node)
        return IconView(style.icon)
            .foregroundStyle(Color(nsColor: style.color))
            .help(CatalogIcon.meaning(node))
    }
}

/// Whether a connection, a database or a schema is open, as its icon's color.
enum Lamp: Equatable {
    case off, busy, on, failed
    /// No driver for it in this build.
    case unavailable

    /// What it says, for the icon's tooltip.
    var meaning: String {
        switch self {
        case .off: "not connected"
        case .busy: "connecting"
        case .on: "connected"
        case .failed: "could not connect"
        case .unavailable: "no driver in this build"
        }
    }

    @MainActor var color: NSColor {
        switch self {
        case .off: NSColor.part(.faintText)
        case .busy: .part(.warning)
        case .on: .part(.success)
        case .failed: .part(.failure)
        case .unavailable: NSColor.part(.faintText)
        }
    }
}

/// A filled icon lit by a lamp. It stands where a chevron would, so the
/// row opens and closes by its click.
struct LampIcon: View {
    let icon: Icon
    let lamp: Lamp

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // A busy lamp breathes, unless motion is to be kept down: then it is steady.
        if lamp == .busy, !reduceMotion {
            // The icon itself, unseen, keeps its size and its baseline.
            glyph.hidden().overlay { PulsingMark(shape: .icon(icon), color: lamp.color).allowsHitTesting(false) }
        } else {
            glyph
        }
    }

    private var glyph: some View {
        IconView(icon)
            .frame(width: 18)
            .foregroundStyle(Color(nsColor: lamp.color))
            .animation(.easeOut(duration: 0.2), value: lamp)
    }
}

/// How a table, a view, a function or a column is drawn: an icon and a color that say
/// what it is, and for a column what kind of value it holds.
enum CatalogIcon {
    struct Style: Equatable {
        let icon: Icon
        let color: NSColor
    }

    enum ValueKind: Equatable {
        case number, text, time, boolean, document, identifier, binary, list, other
    }

    static let schemaColor = NSColor.systemTeal
    static let queryColor = NSColor.systemGray
    /// A quiet violet: the system's purple outshines the rest of the tree.
    static let viewColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.72, green: 0.62, blue: 0.86, alpha: 1)
            : NSColor(srgbRed: 0.48, green: 0.36, blue: 0.66, alpha: 1)
    }

    static func style(_ node: CatalogNode) -> Style {
        switch node.kind {
        case "schema": Style(icon: .cube, color: schemaColor)
        case "table": Style(icon: .table, color: .systemBlue)
        case "view": Style(icon: .pictureInPicture, color: viewColor)
        case "materialized view": Style(icon: .layers, color: .systemIndigo)
        case "foreign table": Style(icon: .link, color: .systemOrange)
        case "function": Style(icon: .function, color: .systemMint)
        case "procedure": Style(icon: .procedure, color: .systemBrown)
        case "column": style(valueKind(node.detail ?? ""))
        default: Style(icon: .circle, color: .systemGray)
        }
    }

    /// What the icon says, for its tooltip: `Table`, or `Number column`.
    static func meaning(_ node: CatalogNode) -> String {
        guard node.kind == "column" else { return node.kind.prefix(1).uppercased() + node.kind.dropFirst() }
        return switch valueKind(node.detail ?? "") {
        case .number: "Number column"
        case .text: "Text column"
        case .time: "Date or time column"
        case .boolean: "Boolean column"
        case .document: "Document column"
        case .identifier: "Identifier column"
        case .binary: "Binary column"
        case .list: "Array column"
        case .other: "Column"
        }
    }

    static func style(_ kind: ValueKind) -> Style {
        switch kind {
        case .number: Style(icon: .number, color: .systemTeal)
        case .text: Style(icon: .text, color: .systemOrange)
        case .time: Style(icon: .clock, color: .systemBlue)
        case .boolean: Style(icon: .toggle, color: .systemGreen)
        case .document: Style(icon: .braces, color: .systemYellow)
        case .identifier: Style(icon: .fingerprint, color: .systemMint)
        case .binary: Style(icon: .binary, color: .systemBrown)
        case .list: Style(icon: .list, color: .systemCyan)
        case .other: Style(icon: .circle, color: .systemGray)
        }
    }

    /// What a column holds, from its type's name as the database writes it.
    /// Words common to SQL databases, not one database's list; whole words,
    /// so `point` is not taken for an `int`.
    static func valueKind(_ typeName: String) -> ValueKind {
        let type = typeName.lowercased()
        if type.hasSuffix("[]") || type.hasPrefix("array") { return .list }
        let words = type.split { !$0.isLetter && !$0.isNumber }.map { String($0).trimmingCharacters(in: .decimalDigits) }
        func any(_ test: (String) -> Bool) -> Bool { words.contains(where: test) }
        if any({ ["timestamp", "timestamptz", "date", "datetime", "time", "timetz", "interval", "year"].contains($0) }) {
            return .time
        }
        if any({ ["bool", "boolean", "bit"].contains($0) }) { return .boolean }
        if any({ ["json", "jsonb", "xml"].contains($0) }) { return .document }
        if any({ ["uuid", "guid", "uniqueidentifier"].contains($0) }) { return .identifier }
        if any({ $0 == "bytea" || $0.hasSuffix("blob") || $0.hasSuffix("binary") }) { return .binary }
        let numbers = [
            "int", "integer", "bigint", "smallint", "tinyint", "mediumint", "serial", "bigserial", "smallserial",
            "numeric", "decimal", "real", "double", "float", "money", "number",
        ]
        if any({ numbers.contains($0) }) { return .number }
        if any({ $0.hasSuffix("char") || $0.hasSuffix("text") || ["character", "string", "name", "clob"].contains($0) }) {
            return .text
        }
        return .other
    }
}
