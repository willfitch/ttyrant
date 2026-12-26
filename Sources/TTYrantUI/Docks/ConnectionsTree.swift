import AppKit
import DatabaseDriver
import SwiftUI
import TTYrantKit

/// One line of the Connections panel's tree. The tree is drawn from a flat
/// list of these, and the keys move through the same list.
struct ConnectionsRow: Identifiable {
    enum Content {
        case connection(SavedConnection)
        case database(String)
        case schema(CatalogNode)
        /// With what it holds, of all its schema does.
        case folder(CatalogFolder, [CatalogNode])
        /// A table, a view or a function.
        case object(CatalogNode)
        /// With the name of the table or view it is in.
        case column(CatalogNode, of: String)
        case queries([SavedQuery])
        case query(SavedQuery)
        // What stands where rows would be. The keys pass over these.
        case connecting
        case connectionFailed(String)
        case reading
        case readingFailed(String)
        case nothing
    }

    /// Its path: a connection's id, then the names of the rows down to it.
    let id: String
    var parent: String?
    let depth: Int
    /// The id of the connection it is under.
    let connection: String
    var database: String?
    var schema: String?
    let content: Content
    /// Whether there is something to open.
    var canOpen = false
    var isOpen = false

    /// What it is called, for typing to find and Copy Name to copy; nil for
    /// a row that cannot be selected.
    var name: String? {
        switch content {
        case .connection(let connection): connection.name
        case .database(let name): name
        case .schema(let node), .object(let node), .column(let node, _): node.name
        case .folder(let folder, _): folder.rawValue
        case .queries: "Queries"
        case .query(let query): query.name
        case .connecting, .connectionFailed, .reading, .readingFailed, .nothing: nil
        }
    }
}

extension ConnectionsPanelModel {
    // MARK: Rows

    /// Every row on show, top to bottom.
    var rows: [ConnectionsRow] { rows(open: expanded) }

    /// The rows there would be with these open.
    private func rows(open: Set<String>) -> [ConnectionsRow] {
        var rows: [ConnectionsRow] = []
        for connection in store.saved.connections {
            let id = connection.id
            let state = store.state(id)
            rows.append(ConnectionsRow(
                id: id, depth: 0, connection: id, content: .connection(connection),
                canOpen: store.driver(of: connection) != nil, isOpen: state != .disconnected))
            func note(_ content: ConnectionsRow.Content) {
                rows.append(ConnectionsRow(id: "\(id)//note", parent: id, depth: 1, connection: id, content: content))
            }
            switch state {
            case .disconnected: break
            case .connecting: note(.connecting)
            case .failed(let message): note(.connectionFailed(message))
            case .connected(_, nil, _):
                addContents(to: &rows, of: id, database: nil, parent: id, depth: 1, open: open)
            case .connected(_, let databases?, _):
                for database in databases {
                    let path = "\(id)/\(database)"
                    let isOpen = open.contains(path)
                    rows.append(ConnectionsRow(
                        id: path, parent: id, depth: 1, connection: id, database: database, content: .database(database),
                        canOpen: true, isOpen: isOpen))
                    if isOpen { addContents(to: &rows, of: id, database: database, parent: path, depth: 2, open: open) }
                }
            }
        }
        return rows
    }

    /// A database's schemas, or where reading them has got to, then its queries.
    private func addContents(
        to rows: inout [ConnectionsRow], of id: String, database: String?, parent: String, depth: Int,
        open: Set<String>
    ) {
        let path = "\(id)/\(database ?? "")"
        func row(
            _ rowID: String, in parent: String, _ depth: Int, schema: String? = nil, _ content: ConnectionsRow.Content,
            canOpen: Bool = false
        ) -> ConnectionsRow {
            ConnectionsRow(
                id: rowID, parent: parent, depth: depth, connection: id, database: database, schema: schema,
                content: content, canOpen: canOpen, isOpen: canOpen && open.contains(rowID))
        }
        func addFolders(_ nodes: [CatalogNode], schema: String?, path: String, parent: String, depth: Int) {
            for folder in folders(nodes, schema: schema, on: id) {
                let contents = folder.contents(of: nodes)
                let shown = row(
                    folder.path(under: path), in: parent, depth, schema: schema, .folder(folder, contents),
                    canOpen: !contents.isEmpty)
                rows.append(shown)
                guard shown.isOpen else { continue }
                for node in contents {
                    let object = row(
                        "\(shown.id)/\(node.rowName)", in: shown.id, depth + 1, schema: schema, .object(node),
                        canOpen: !node.children.isEmpty)
                    rows.append(object)
                    guard object.isOpen else { continue }
                    for column in node.children {
                        rows.append(row(
                            "\(object.id)/\(column.name)", in: object.id, depth + 2, schema: schema,
                            .column(column, of: node.name)))
                    }
                }
            }
        }

        switch store.catalog(id, database: database) {
        case nil, .loading?:
            rows.append(row("\(path)//note", in: parent, depth, .reading))
        case .failed(let message)?:
            rows.append(row("\(path)//note", in: parent, depth, .readingFailed(message)))
        case .loaded(let all)?:
            let catalog = listed(all, on: id)
            if !hasSchemas(id) {
                addFolders(catalog, schema: nil, path: path, parent: parent, depth: depth)
            } else if catalog.isEmpty {
                rows.append(row("\(path)//note", in: parent, depth, .nothing))
            } else {
                for node in catalog {
                    let schema = row(
                        "\(path)/\(node.name)", in: parent, depth, schema: node.name, .schema(node), canOpen: true)
                    rows.append(schema)
                    if schema.isOpen {
                        addFolders(node.children, schema: node.name, path: schema.id, parent: schema.id, depth: depth + 1)
                    }
                }
            }
        }

        // After the schemas, whether or not those could be read: the queries
        // are files of the user's own. The empty part of the path keeps the
        // folder apart from a schema named Queries.
        let saved = store.queries.queries(connection: id, database: database)
        let folder = row("\(path)//Queries", in: parent, depth, .queries(saved), canOpen: !saved.isEmpty)
        rows.append(folder)
        guard folder.isOpen else { return }
        for query in saved { rows.append(row("\(folder.id)/\(query.name)", in: folder.id, depth + 1, .query(query))) }
    }

    /// Selects a saved query's row, opening its folder.
    func select(_ query: SavedQuery) {
        let database = "\(query.connection)/\(query.database)"
        show(Self.path(of: query), under: [database, "\(database)//Queries"])
    }

    static func path(of query: SavedQuery) -> String {
        "\(query.connection)/\(query.database)//Queries/\(query.name)"
    }

    /// Turns the name in a saved query's row into a field.
    func beginRenaming(_ query: SavedQuery) {
        select(query)
        beginRenaming(Self.path(of: query), named: query.name) { self.onRenameSavedQuery(query, $0) }
    }

    /// The same for a table. The field is gone while the server is asked, and
    /// the row has its old name until that is done.
    func beginRenaming(_ row: ConnectionsRow, _ table: CatalogObject) {
        guard case .object(let node) = row.content, let parent = row.parent else { return }
        selected = row.id
        beginRenaming(row.id, named: table.name) { name in
            Task {
                guard await self.onRenameTable(row.connection, row.database, table, name) else { return }
                self.follow(row.id, to: "\(parent)/\(name)", columns: node.children.map(\.name))
            }
            return true
        }
    }

    private func beginRenaming(_ path: String, named name: String, rename: @escaping @MainActor (String) -> Bool) {
        renamings += 1
        renaming = Renaming(id: renamings, path: path, oldName: name, name: name, rename: rename)
    }

    /// A table's row has another path now: it stays open, and selected.
    private func follow(_ old: String, to new: String, columns: [String]) {
        if expanded.remove(old) != nil { expanded.insert(new) }
        if selected == old {
            selected = new
        } else if let column = columns.first(where: { selected == "\(old)/\($0)" }) {
            selected = "\(new)/\(column)"
        }
    }

    /// How the field was left.
    enum RenameEnd { case `return`, escape, leaving }

    func finishRenaming(_ id: Int, _ end: RenameEnd) {
        guard let typed = renaming, typed.id == id else { return }
        // First: what follows can take the keyboard from the field, which ends here too.
        renaming = nil
        let name = typed.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDone = end == .escape || name.isEmpty || name == typed.oldName || typed.rename(name)
        if end == .leaving { return }
        // Return on a name it cannot have goes back to typing.
        if isDone { onTakeKeyboard() } else { renaming = typed }
    }

    /// The selected row, while it is on show.
    var selectedRow: ConnectionsRow? { rows.first { $0.id == selected && $0.name != nil } }

    // MARK: History

    /// A row gone to, with those above it, which have to be open to show it.
    struct Place: Hashable {
        let path: String
        let parents: [String]

        static func == (one: Place, other: Place) -> Bool { one.path == other.path }
        func hash(into hasher: inout Hasher) { hasher.combine(path) }
    }

    /// Selects a row the user went to: one clicked or opened, and not one
    /// passed with the arrow keys.
    func visit(_ path: String) {
        selected = path
        let rows = rows
        var parents: [String] = []
        var above = rows.first { $0.id == path }?.parent
        while let id = above {
            parents.append(id)
            above = rows.first { $0.id == id }?.parent
        }
        onVisit(Place(path: path, parents: parents))
    }

    func isAt(_ place: AnyHashable) -> Bool {
        (place.base as? Place).map { $0.path == selected && selectedRow != nil } ?? false
    }

    func go(to place: AnyHashable) -> Bool {
        guard let place = place.base as? Place,
            let row = rows(open: expanded.union(place.parents)).first(where: { $0.id == place.path }), row.name != nil
        else { return false }
        // Queries are listed under a database that is closed too, but opening
        // it would say that it is being read.
        if row.depth > 0, store.catalog(row.connection, database: row.database) == nil {
            guard case .database = row.content else { return false }
        }
        show(place.path, under: place.parents)
        return true
    }

    // MARK: What a row does

    /// Opens a row, as its chevron does. A connection has none: it is turned on.
    func open(_ row: ConnectionsRow) {
        guard row.canOpen else { return }
        switch row.content {
        case .connection:
            connect(row.connection)
        case .database(let name):
            expanded.insert(row.id)
            // Also reads again what could not be read before.
            store.loadCatalog(row.connection, database: name)
        default:
            expanded.insert(row.id)
        }
    }

    /// What a chevron does. It asks what is open now: a second quick click
    /// comes with the row as it was drawn before the first.
    func toggle(_ row: ConnectionsRow) {
        if expanded.contains(row.id) { expanded.remove(row.id) } else { open(row) }
    }

    /// What a double click or Return does.
    func activate(_ row: ConnectionsRow) {
        visit(row.id)
        switch row.content {
        case .connection:
            open(row)
        case .database(let name):
            openDatabase(row.connection, name)
        case .schema, .folder, .queries:
            open(row)
        case .object(let node):
            guard let object = CatalogObject(node, schema: row.schema) else { return }
            guard !object.kind.isRoutine else {
                if canEdit(object, database: row.database, on: row.connection) {
                    onEditRoutine(row.connection, row.database, object)
                }
                return
            }
            onOpenTable(row.connection, row.database, row.schema, node.name)
        case .query(let query):
            onOpenSavedQuery(query)
        case .column, .connecting, .connectionFailed, .reading, .readingFailed, .nothing:
            break
        }
    }

    /// A table's, a view's, a function's or a column's name with what it is
    /// in before it, as SQL writes them. Without schemas that is the database.
    func qualifiedName(of row: ConnectionsRow) -> String? {
        guard let driver = store.saved.connection(row.connection).flatMap(store.driver) else { return nil }
        let place = driver.hasSchemas ? row.schema : row.database
        switch row.content {
        case .object(let node): return QueryText.qualified([place, node.name], in: driver.dialect)
        case .column(let node, let table): return QueryText.qualified([place, table, node.name], in: driver.dialect)
        default: return nil
        }
    }

    /// Every kind that can be made in a schema.
    func creatable(inSchema schema: String, on id: String) -> [CatalogObject.Kind] {
        CatalogFolder.allCases.flatMap { creatable(in: $0, schema: schema, on: id) }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Keys

    enum Key: Equatable {
        case up, down, left, right, home, end, enter, escape
        case text(String)
    }

    /// A key pressed while the tree has the keyboard. False for one it does
    /// nothing with.
    @discardableResult
    func press(_ key: Key, at time: Date = .now) -> Bool {
        switch key {
        case .up: move(by: -1)
        case .down: move(by: 1)
        case .home: land(on: rows.first { $0.name != nil })
        case .end: land(on: rows.last { $0.name != nil })
        case .left, .right:
            let rows = rows.filter { $0.name != nil }
            guard let at = cursor(in: rows) else { return true }
            let row = rows[at]
            // The selected row is gone: first show which one is meant.
            guard row.id == selected else {
                land(on: row)
                return true
            }
            if key == .right {
                if row.canOpen, !row.isOpen { open(row) } else { land(on: rows.first { $0.parent == row.id }) }
            } else if row.isOpen, row.parent != nil {
                expanded.remove(row.id)
            } else {
                land(on: rows.first { $0.id == row.parent })
            }
        case .enter:
            guard let row = selectedRow else { return false }
            activate(row)
        case .escape:
            onReturnKeyboard()
        case .text(let text):
            find(text, at: time)
        }
        return true
    }

    /// Selects the row above or below, stopping at the ends. It opens nothing.
    func move(by offset: Int) {
        let rows = rows.filter { $0.name != nil }
        guard !rows.isEmpty else { return }
        guard let at = cursor(in: rows) else { return land(on: offset > 0 ? rows.first : rows.last) }
        land(on: rows[min(max(at + offset, 0), rows.count - 1)])
    }

    /// The selected row's place, or its nearest parent's when it is not on show.
    private func cursor(in rows: [ConnectionsRow]) -> Int? {
        guard let selected else { return nil }
        return rows.firstIndex { $0.id == selected } ?? rows.lastIndex { selected.hasPrefix($0.id + "/") }
    }

    private func land(on row: ConnectionsRow?) {
        guard let row else { return }
        selected = row.id
        keyMoves += 1
    }

    /// Letters typed close together make one name to look for. The first
    /// letter looks past the selected row, so that typing it again later goes
    /// on to the next; so does the same letter typed over and over.
    private func find(_ text: String, at time: Date) {
        let goesOn = time.timeIntervalSince(typedAt) < 1
        typed = goesOn ? typed + text : text
        typedAt = time
        let rows = rows.filter { $0.name != nil }
        let at = cursor(in: rows)
        func next(_ prefix: String, from start: Int) -> ConnectionsRow? {
            rows.indices.lazy.map { rows[(start + $0) % rows.count] }.first {
                $0.name?.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        let after = at.map { $0 + 1 } ?? 0
        var found = next(typed, from: typed.count > 1 ? at ?? 0 : after)
        if found == nil, let letter = typed.lowercased().first, typed.lowercased().allSatisfy({ $0 == letter }) {
            found = next(String(letter), from: after)
        }
        land(on: found)
    }
}

/// The Connections panel's view in AppKit, which takes the tree's keys.
final class ConnectionsPanelHostingView: PanelHostingView<ConnectionsPanelView> {
    private let model: ConnectionsPanelModel

    init(model: ConnectionsPanelModel) {
        self.model = model
        super.init(rootView: ConnectionsPanelView(model: model))
    }

    @available(*, unavailable)
    required init(rootView: ConnectionsPanelView) { fatalError("init(rootView:) is not used") }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var acceptsFirstResponder: Bool { true }

    override func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty else { return false }
        let key: ConnectionsPanelModel.Key
        switch event.keyCode {
        case 126: key = .up
        case 125: key = .down
        case 123: key = .left
        case 124: key = .right
        case 115: key = .home
        case 119: key = .end
        case 36, 76: key = .enter
        case 53: key = .escape
        default:
            // Function keys come as characters of the private use area.
            guard let text = event.characters, !text.isEmpty,
                text.unicodeScalars.allSatisfy({
                    !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
                })
            else { return false }
            key = .text(text)
        }
        return model.press(key)
    }

    /// The shortcuts of the selected row's menu. Another command may have the
    /// same key, and the menu bar would take it first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, let chord = KeyChord(event: event), chord.modifiers == .command,
            let shortcut = chord.key.first.flatMap(ConnectionsMenuItem.Shortcut.init), chord.key.count == 1,
            model.press(shortcut)
        {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Edit > Copy, whatever its shortcut is.
    @objc func copy(_ sender: Any?) {
        guard let name = model.selectedRow?.name else { return NSSound.beep() }
        ConnectionsPanelModel.copy(name)
    }
}
