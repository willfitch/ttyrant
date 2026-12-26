import AppKit
import DatabaseDriver
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// Two databases of two tables, a view and two functions, with schemas or
/// without. Counts its connections, and can be told what a reread finds.
private struct TreeDriver: DatabaseDriver {
    final class Server: Sendable {
        struct State {
            var connects = 0
            var ran = 0
            var extra: [String] = []
            var others: [CatalogNode] = []
            var delay = Duration.zero
            var fails = false
        }
        let state = OSAllocatedUnfairLock(initialState: State())
    }
    var hasSchemas = true
    var capabilities = DriverCapabilities()
    let server = Server()
    var id: String { hasSchemas ? "tree" : "flat" }
    let name = "Tree"
    let dialect = SQLDialect(keywords: ["order"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        server.state.withLock { $0.connects += 1 }
        return Connection(driver: self, database: settings["db"] ?? "app")
    }

    func template(creating kind: CatalogObject.Kind, named name: String) -> String? {
        [.table, .view, .function].contains(kind) ? "create \(kind.rawValue) \(name)" : nil
    }

    func call(_ routine: CatalogNode, named name: String) -> String? {
        routine.signature == "a text" ? nil : "call \(name)"
    }

    struct Connection: DatabaseConnection {
        let driver: TreeDriver
        let summary = "Tree"
        let database: String?
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            driver.server.state.withLock { $0.ran += 1 }
            return []
        }
        func cancel() {}
        func databases() async throws -> [String] { ["app", "other"] }
        func catalog() async throws -> [CatalogNode] {
            let now = driver.server.state.withLock { $0 }
            try? await Task.sleep(for: now.delay)
            if now.fails { throw DatabaseError(kind: .query, message: "no") }
            let nodes =
                [
                    CatalogNode(name: "order", kind: "table", children: [
                        CatalogNode(name: "id", kind: "column", detail: "integer"),
                        CatalogNode(name: "Total", kind: "column", detail: "numeric"),
                    ]),
                    CatalogNode(name: "orders", kind: "table"),
                    CatalogNode(name: "late", kind: "view"),
                    CatalogNode(name: "sum", kind: "function", signature: "a integer"),
                    CatalogNode(name: "sum", kind: "function", signature: "a text"),
                    CatalogNode(name: "crypt", kind: "function", signature: "text, text", isFromExtension: true),
                ] + now.extra.map { CatalogNode(name: $0, kind: "table") } + now.others
            return driver.hasSchemas ? [CatalogNode(name: "shop", kind: "schema", children: nodes)] : nodes
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

@MainActor
private func waitFor(_ condition: () -> Bool) async {
    await waitUntil(condition)
    #expect(condition())
}

@MainActor
@Suite struct ConnectionsTreeTests {
    private func model(_ driver: TreeDriver = TreeDriver(), fileURL: URL? = nil) -> ConnectionsPanelModel {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: fileURL)
        store.save(SavedConnection(id: "a", name: "Alpha", driver: driver.id, values: ["db": "app"]))
        store.save(SavedConnection(id: "b", name: "Beta", driver: driver.id, values: ["db": "app"]))
        return ConnectionsPanelModel(store: store)
    }

    /// With `app` read and everything in it open down to the tables.
    private func openModel(_ driver: TreeDriver = TreeDriver(), fileURL: URL? = nil) async -> ConnectionsPanelModel {
        let model = model(driver, fileURL: fileURL)
        model.connect("a")
        await waitFor { if case .connected = model.store.state("a") { true } else { false } }
        model.openDatabase("a", "app")
        await waitFor { isLoaded(model) }
        let path = driver.hasSchemas ? "a/app/shop" : "a/app"
        model.expanded.formUnion([path, path + "/Tables", path + "/Tables/order"])
        return model
    }

    private func isLoaded(_ model: ConnectionsPanelModel) -> Bool {
        if case .loaded? = model.store.catalog("a", database: "app") { true } else { false }
    }

    @Test func theRowsAreInTheOrderTheyShow() async {
        let model = await openModel()
        #expect(model.rows.map(\.id) == [
            "a", "a/app", "a/app/shop", "a/app/shop/Tables", "a/app/shop/Tables/order", "a/app/shop/Tables/order/id",
            "a/app/shop/Tables/order/Total", "a/app/shop/Tables/orders", "a/app/shop/Views", "a/app/shop/Functions",
            "a/app//Queries", "a/other", "b",
        ])
        #expect(model.rows.map(\.depth) == [0, 1, 2, 3, 4, 5, 5, 4, 3, 3, 2, 1, 0])
        model.expanded.insert("a/app/shop/Functions")
        #expect(Set(model.rows.map(\.id)).count == model.rows.count)
    }

    // MARK: History

    private static let tables = "a/app/shop/Tables"

    /// The model in a window of its own, with rows already gone to.
    private func window(
        _ model: ConnectionsPanelModel, showing docks: [DockEdge: Dock] = TerminalWindowController.defaultDocks
    ) -> (AppDelegate, TerminalWindowController) {
        let app = AppDelegate(connections: model.store, panels: PanelStore())
        let controller = TerminalWindowController(app: app, docks: docks)
        controller.connectionsModel.expanded = model.expanded
        return (app, controller)
    }

    @Test func backAndForwardSelectRowsAndRunNothing() async throws {
        let driver = TreeDriver()
        let (app, controller) = window(await openModel(driver))
        defer { controller.window?.close() }
        _ = app
        let tree = controller.connectionsModel
        let before = driver.server.state.withLock { ($0.connects, $0.ran) }
        let tabs = controller.layout.tabs.count
        for row in ["a", "a/app", Self.tables + "/order", Self.tables + "/orders"] { tree.visit(row) }
        // Passed on the way, and not gone to.
        tree.press(.down)
        // What the row is under was closed since.
        tree.expanded = []
        controller.goBack()
        #expect(tree.selected == Self.tables + "/order")
        #expect(tree.selectedRow != nil)
        #expect(controller.layout.isShowing(TerminalWindowController.connectionsPanel))
        controller.goBack()
        controller.goBack()
        #expect(tree.selected == "a")
        #expect(!controller.tabBar.backButton.isEnabled && controller.tabBar.forwardButton.isEnabled)
        controller.goBack()
        #expect(tree.selected == "a")
        controller.tabBar.forwardButton.performClick(nil)
        #expect(tree.selected == "a/app")
        #expect(driver.server.state.withLock { ($0.connects, $0.ran) } == before)
        #expect(controller.layout.tabs.count == tabs)
    }

    @Test func backPassesOverRowsThatAreGone() async throws {
        let (app, controller) = window(await openModel())
        defer { controller.window?.close() }
        let tree = controller.connectionsModel
        for row in ["b", Self.tables + "/gone", Self.tables + "/order", "a/other"] { tree.visit(row) }
        controller.goBack()
        #expect(tree.selected == Self.tables + "/order")
        controller.goBack()
        #expect(tree.selected == "b")
        controller.goForward()
        #expect(tree.selected == Self.tables + "/order")
        // Off, the connection has no rows below it, and it is not turned on again.
        tree.visit("b")
        app.connections.disconnect("a")
        controller.goBack()
        #expect(tree.selected == "b")
        #expect(app.connections.state("a") == .disconnected)
    }

    @Test func backLeavesAPanelThatIsTurnedOff() async throws {
        let (app, controller) = window(await openModel())
        defer { controller.window?.close() }
        let tree = controller.connectionsModel
        tree.visit("a")
        tree.visit("b")
        app.panels.set(TerminalWindowController.connectionsPanel, on: false)
        controller.goBack()
        #expect(tree.selected == "b")
        #expect(!app.panels.isOn(TerminalWindowController.connectionsPanel))
    }

    @Test func backAndForwardDimAtTheEndsOfTheHistory() async {
        let (app, controller) = window(await openModel())
        defer { controller.window?.close() }
        _ = app
        func ends() -> [Bool] { [ActionID.goBack, .goForward].map { AppDelegate.isAtAnEnd($0, of: controller) } }
        #expect(ends() == [true, true])
        controller.connectionsModel.visit("a")
        controller.connectionsModel.visit("b")
        #expect(ends() == [false, true])
        controller.goBack()
        #expect(ends() == [true, false])
        #expect(AppDelegate.isAtAnEnd(.goBack, of: nil))
        #expect(!AppDelegate.isAtAnEnd(.focusNextPane, of: controller))
    }

    @Test func aRowFoundIsNoMoveInAPanelThatIsGone() async {
        let model = await openModel()
        let panels = PanelStore(panels: PanelStore.builtIn.map { panel in
            var panel = panel
            if panel.id == TerminalWindowController.connectionsPanel { panel.isAvailable = { false } }
            return panel
        })
        let app = AppDelegate(connections: model.store, panels: panels)
        let controller = TerminalWindowController(app: app, docks: TerminalWindowController.defaultDocks)
        defer { controller.window?.close() }
        controller.connectionsModel.visit("a")
        controller.reveal(connectionsRow: "b", under: [])
        #expect(!controller.history.canGoBack)
        #expect(controller.connectionsModel.selected == "a")
    }

    @Test func openingARowIsAMoveAndPassingOneIsNot() async {
        let model = await openModel()
        var visited: [String] = []
        model.onVisit = { visited.append($0.path) }
        model.selected = "a/app/shop"
        model.press(.down)
        model.press(.down)
        #expect(visited.isEmpty)
        model.press(.enter)
        #expect(visited == [Self.tables + "/order"])
    }

    @Test func anExtensionsFunctionsAreNotListed() async {
        let model = await openModel()
        let folder = "a/app/shop/Functions"
        model.expanded.insert(folder)
        #expect(model.rows.filter { $0.parent == folder }.map(\.id) == [
            "\(folder)/function sum(a integer)", "\(folder)/function sum(a text)",
        ])
    }

    @Test func aDriverWithoutSchemasHasItsFoldersUnderTheDatabase() async {
        let model = await openModel(TreeDriver(hasSchemas: false))
        #expect(model.rows.map(\.id) == [
            "a", "a/app", "a/app/Tables", "a/app/Tables/order", "a/app/Tables/order/id", "a/app/Tables/order/Total",
            "a/app/Tables/orders", "a/app/Views", "a/app/Functions", "a/app//Queries", "a/other", "b",
        ])
    }

    /// Down to the last row and back up, landing on each once.
    @Test(arguments: [true, false]) func upAndDownReachEveryRowAndConnectNothing(hasSchemas: Bool) async {
        let driver = TreeDriver(hasSchemas: hasSchemas)
        let model = await openModel(driver)
        let connects = driver.server.state.withLock(\.connects)
        let ids = model.rows.map(\.id)
        model.selected = nil
        var seen: [String] = []
        for _ in ids {
            model.press(.down)
            seen.append(model.selected ?? "")
        }
        #expect(seen == ids)
        model.press(.down)
        #expect(model.selected == ids.last)
        for id in ids.reversed().dropFirst() {
            model.press(.up)
            #expect(model.selected == id)
        }
        model.press(.end)
        #expect(model.selected == ids.last)
        model.press(.home)
        #expect(model.selected == ids.first)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(driver.server.state.withLock { ($0.connects, $0.ran) } == (connects, 0))
        #expect(model.store.state("b") == .disconnected)
    }

    @Test(arguments: [true, false]) func rightOpensAndLeftClosesAllTheWay(hasSchemas: Bool) async {
        let model = model(TreeDriver(hasSchemas: hasSchemas))
        model.press(.down)
        #expect(model.store.state("a") == .disconnected)
        model.press(.right)
        await waitFor { if case .connected = model.store.state("a") { true } else { false } }
        model.press(.right)
        #expect(model.selected == "a/app")
        model.press(.right)
        // Its rows are still being read: there is nowhere to go yet.
        await waitFor { isLoaded(model) }
        let path = hasSchemas ? ["a/app/shop", "a/app/shop/Tables"] : ["a/app/Tables"]
        for row in path + [path.last! + "/order"] {
            model.press(.right)
            #expect(model.selected == row)
            model.press(.right)
            #expect(model.selected == row)
            #expect(model.expanded.contains(row))
        }
        model.press(.right)
        #expect(model.selected == path.last! + "/order/id")
        // A column has nothing to open.
        model.press(.right)
        #expect(model.selected == path.last! + "/order/id")

        model.press(.left)
        for row in ([path.last! + "/order"] + path.reversed()) + ["a/app"] {
            #expect(model.selected == row)
            model.press(.left)
            #expect(model.selected == row)
            #expect(!model.expanded.contains(row))
            model.press(.left)
        }
        // A connection is not turned off by a key.
        #expect(model.selected == "a")
        model.press(.left)
        #expect(model.selected == "a")
        #expect(model.store.state("a") != .disconnected)
    }

    /// What stands in for rows is stepped over, and a hidden selection goes
    /// on from the parent that shows.
    @Test func keysSkipNotesAndStartFromAParentOfAHiddenRow() async {
        let driver = TreeDriver()
        let model = await openModel(driver)
        model.selected = "a/app/shop/Tables/order/id"
        model.expanded.remove("a/app/shop")
        #expect(model.selectedRow == nil)
        #expect(!model.press(.enter))
        model.press(.left)
        #expect(model.selected == "a/app/shop")
        model.selected = "a/app/shop/Tables/order/id"
        model.press(.down)
        #expect(model.selected == "a/app//Queries")

        driver.server.state.withLock { $0.fails = true }
        model.openDatabase("a", "other")
        await waitFor { if case .failed? = model.store.catalog("a", database: "other") { true } else { false } }
        #expect(model.rows.contains { if case .readingFailed = $0.content { true } else { false } })
        model.press(.down)
        #expect(model.selected == "a/other//Queries")
    }

    @Test func typingFindsTheNextRowThatStartsWithIt() async {
        let model = await openModel()
        let start = Date.now
        model.selected = "a"
        model.press(.text("o"), at: start)
        #expect(model.selected == "a/app/shop/Tables/order")
        model.press(.text("rders"), at: start.addingTimeInterval(0.3))
        #expect(model.selected == "a/app/shop/Tables/orders")
        // After a pause it starts over, from the next row and around the end.
        model.press(.text("O"), at: start.addingTimeInterval(5))
        #expect(model.selected == "a/other")
        model.press(.text("o"), at: start.addingTimeInterval(5.2))
        #expect(model.selected == "a/app/shop/Tables/order")
        model.press(.text("total"), at: start.addingTimeInterval(9))
        #expect(model.selected == "a/app/shop/Tables/order/Total")
        model.press(.text("zzz"), at: start.addingTimeInterval(12))
        #expect(model.selected == "a/app/shop/Tables/order/Total")
    }

    @Test func returnDoesWhatADoubleClickDoes() async {
        let model = await openModel()
        var opened: [String] = []
        model.onOpenTable = { opened.append([$0, $1 ?? "", $2 ?? "", $3].joined(separator: "/")) }
        model.selected = "a/app/shop/Tables/orders"
        model.press(.enter)
        #expect(opened == ["a/app/shop/orders"])
        model.expanded.insert("a/app/shop/Functions")
        model.selected = "a/app/shop/Functions/function sum(a text)"
        #expect(model.selectedRow != nil)
        model.press(.enter)
        #expect(opened.count == 1)
        // It opens, and never closes.
        model.selected = "a/app/shop"
        model.press(.enter)
        #expect(model.expanded.contains("a/app/shop"))
        model.selected = "b"
        model.press(.enter)
        #expect(model.store.state("b") == .connecting)
    }

    /// Every row says where a query tab opened on it runs, however deep it is.
    @Test func everyRowKnowsItsPlace() async {
        let model = await openModel()
        for row in model.rows where row.name != nil {
            model.selected = row.id
            let place = model.selectedPlace
            #expect(place?.connection == row.connection && place?.database == row.database && place?.schema == row.schema)
        }
    }

    @Test(arguments: [true, false]) func qualifiedNamesAreWrittenAsSQL(hasSchemas: Bool) async throws {
        let model = await openModel(TreeDriver(hasSchemas: hasSchemas))
        model.expanded.formUnion(["a/app/shop/Functions", "a/app/Functions"])
        let place = hasSchemas ? "shop" : "app"
        let names = model.rows.compactMap(model.qualifiedName)
        #expect(names == [
            "\(place).\"order\"", "\(place).\"order\".id", "\(place).\"order\".\"Total\"", "\(place).orders",
            "\(place).sum", "\(place).sum",
        ])
        #expect(model.creatable(inSchema: "shop", on: "a") == [.table, .view, .function])
    }

    // MARK: Refresh

    @Test func aRereadKeepsTheTreeUntilItIsDone() async {
        let driver = TreeDriver()
        let model = await openModel(driver)
        let before = model.rows.map(\.id)
        driver.server.state.withLock { ($0.extra, $0.delay) = (["new"], .milliseconds(80)) }
        model.store.reread("a", database: "app")
        try? await Task.sleep(for: .milliseconds(20))
        #expect(model.rows.map(\.id) == before)
        await waitFor { model.rows.contains { $0.id == "a/app/shop/Tables/new" } }
        #expect(model.rows.count == before.count + 1)
    }

    /// The slow first reread must not put back what the second replaced.
    @Test func theLatestRereadWins() async {
        let driver = TreeDriver()
        let model = await openModel(driver)
        driver.server.state.withLock { ($0.extra, $0.delay) = (["old"], .milliseconds(150)) }
        let connects = driver.server.state.withLock(\.connects)
        model.store.reread("a", database: "app")
        await waitFor { driver.server.state.withLock(\.connects) == connects + 1 }
        try? await Task.sleep(for: .milliseconds(30))
        driver.server.state.withLock { ($0.extra, $0.delay) = (["new"], .zero) }
        model.store.reread("a", database: "app")
        await waitFor { model.rows.contains { $0.id == "a/app/shop/Tables/new" } }
        try? await Task.sleep(for: .milliseconds(250))
        #expect(model.rows.contains { $0.id == "a/app/shop/Tables/new" })
        #expect(!model.rows.contains { $0.id == "a/app/shop/Tables/old" })
    }

    // MARK: Context menus

    /// A menu as text: a line for each group, a submenu's items in brackets.
    private func menu(_ id: String, in model: ConnectionsPanelModel) throws -> [String] {
        func text(_ item: ConnectionsMenuItem) -> String {
            let key = item.shortcut.map { " ⌘\($0.rawValue.uppercased())" } ?? ""
            guard case .submenu(let items) = item.action else { return item.title + key + (item.isEnabled ? "" : " (off)") }
            return "\(item.title) [\(items.map(text).joined(separator: ", "))]"
        }
        let row = try #require(model.rows.first { $0.id == id })
        return model.menu(for: row).map { $0.map(text).joined(separator: ", ") }
    }

    private static let designing = DriverCapabilities(canDesignTables: true, canEditRoutines: true, duplicateParts: [])

    @Test func everyKindOfRowHasItsMenu() async throws {
        let model = await openModel(TreeDriver(capabilities: Self.designing))
        let place = "a/app/shop"
        model.expanded.formUnion([place + "/Views", place + "/Functions"])
        #expect(try menu("a", in: model) == [
            "New Query", "Edit Connection… ⌘E, Duplicate Connection", "Copy Name", "Disconnect, Refresh ⌘R",
            "Remove Connection…",
        ])
        #expect(try menu("b", in: model)[3] == "Connect, Refresh ⌘R (off)")
        #expect(try menu("a/app", in: model) == ["New Query", "Copy Name", "Disconnect, Refresh ⌘R"])
        #expect(try menu("a/other", in: model) == ["New Query", "Copy Name", "Connect, Refresh ⌘R (off)"])
        #expect(try menu(place, in: model) == [
            "New Query", "New Table…, New View…, New Function…", "Copy Name", "Refresh ⌘R",
        ])
        #expect(try menu(place + "/Tables", in: model) == ["New Table…, New Query", "Refresh ⌘R"])
        #expect(try menu(place + "/Tables/order", in: model) == [
            "Open Table, Design Table… ⌘E, New Table…, New Query", "Rename", "Truncate Table…, Drop Table…",
            "Duplicate Table…, Export Table [Structure Only…, Structure and Data…, Data Only…]",
            "Copy [Name, Qualified Name, DDL], View DDL", "Refresh ⌘R",
        ])
        #expect(try menu(place + "/Tables/order/id", in: model) == ["Copy [Name, Qualified Name]", "Refresh ⌘R"])
        #expect(try menu(place + "/Views/late", in: model) == [
            "Open View, New View…, New Query", "Drop View…", "Export View…", "Copy [Name, Qualified Name, DDL], View DDL", "Refresh ⌘R",
        ])
        #expect(try menu(place + "/Functions/function sum(a text)", in: model) == [
            "Edit Function… ⌘E, New Function…, New Query", "Drop Function…", "Copy [Name, Qualified Name, DDL], View DDL",
            "Refresh ⌘R",
        ])
        #expect(try menu(place + "/Functions/function sum(a integer)", in: model)[0]
            == "Edit Function… ⌘E, New Function…, Execute…, New Query")
        #expect(try menu("a/app//Queries", in: model) == ["New Query", "Refresh ⌘R"])
    }

    @Test func aTableIsMaintainedFromItsMenu() async throws {
        let driver = TreeDriver(capabilities: DriverCapabilities(maintenance: [
            .init("Analyze", statement: "ANALYZE", takesForeignTables: true),
            .init("Vacuum", variant: "Plain", statement: "VACUUM"),
            .init("Vacuum", variant: "Full", statement: "VACUUM FULL", warning: "It waits."),
            .init("Reindex", statement: "REINDEX TABLE", warning: "It waits."),
        ]))
        let model = await openModel(driver)
        let id = "a/app/shop/Tables/orders"
        #expect(try menu(id, in: model).contains {
            $0.hasSuffix("Maintenance [Analyze Table, Vacuum Table [Plain, Full…], Reindex Table…]")
        })
        var done: [String] = []
        model.onMaintainTable = { done.append("\($1 ?? "") \($2.schema ?? "") \($2.name) \($3.statement)") }
        func run(_ items: [ConnectionsMenuItem]) {
            for item in items {
                switch item.action {
                case .submenu(let items): run(items)
                case .perform(let perform): perform()
                }
            }
        }
        let row = try #require(model.rows.first { $0.id == id })
        let maintain = model.menu(for: row).joined().filter { $0.title == "Maintenance" }
        run(maintain)
        #expect(done == [
            "app shop orders ANALYZE", "app shop orders VACUUM", "app shop orders VACUUM FULL", "app shop orders REINDEX TABLE",
        ])
        #expect(model.maintenance(of: CatalogObject(kind: .foreignTable, name: "far"), on: "a").map(\.name) == ["Analyze"])
    }

    @Test func aSavedQueryHasItsMenu() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = await openModel(TreeDriver(), fileURL: folder.appendingPathComponent("connections.json"))
        let query = SavedQuery(connection: "a", database: "app", name: "late")
        try model.store.queries.save("select 1", as: query)
        model.select(query)
        #expect(model.selectedRow?.name == "late")
        #expect(try menu("a/app//Queries/late", in: model) == [
            "Open Query, Run Query, New Query", "Rename, Duplicate", "Delete…", "Copy Name, Show in Finder", "Refresh ⌘R",
        ])
    }

    /// Only a materialized view has data to refresh.
    @Test func viewsAreEditedAndAMaterializedOneRefreshed() async throws {
        let driver = TreeDriver(capabilities: DriverCapabilities(replaceableKinds: [.view, .materializedView]))
        driver.server.state.withLock { $0.others = [CatalogNode(name: "sums", kind: "materialized view")] }
        let model = await openModel(driver)
        model.expanded.insert("a/app/shop/Views")
        #expect(try menu("a/app/shop/Views/late", in: model).prefix(2) == [
            "Open View, Edit View… ⌘E, New View…, New Query", "Drop View…",
        ])
        #expect(try menu("a/app/shop/Views/sums", in: model).prefix(2) == [
            "Open View, Edit Materialized View… ⌘E, New View…, New Query", "Refresh Data…, Drop View…",
        ])
        var edited: [String] = []
        model.onEditView = { edited.append("\($1 ?? "") \($2.schema ?? "") \($2.name)") }
        model.selected = "a/app/shop/Views/late"
        #expect(model.press(.edit))
        model.selected = "a/app/shop/Views/sums"
        #expect(model.press(.edit))
        #expect(edited == ["app shop late", "app shop sums"])
    }

    @Test func aDatabaseWithoutSchemasMakesTablesItself() async throws {
        let model = await openModel(TreeDriver(hasSchemas: false, capabilities: Self.designing))
        #expect(try menu("a/app", in: model)[0] == "New Query, New Table…")
    }

    /// What it did before, under other names.
    @Test func aMenuActsOnItsOwnRowNotTheSelectedOne() async throws {
        let model = await openModel(TreeDriver(capabilities: Self.designing))
        var done: [String] = []
        model.onCreate = { done.append("create \($1 ?? "") \($2 ?? "") \($3.rawValue)") }
        model.onChangeTable = { done.append("\($3.rawValue) \($1 ?? "") \($2.schema ?? "") \($2.name)") }
        model.onCopyDDL = { done.append("ddl \($1 ?? "") \($2.schema ?? "") \($2.name)") }
        model.onExport = { done.append("export \($1 ?? "") \($2.schema ?? "") \($2.name) \($3.rawValue)") }
        model.onDuplicateTable = { done.append("duplicate \($1 ?? "") \($2.schema ?? "") \($2.name)") }
        model.selected = "b"
        let row = try #require(model.rows.first { $0.id == "a/app/shop/Tables/orders" })
        let acting = ["Duplicate Table…", "New Table…", "Drop Table…", "Data Only…", "DDL"]
        func run(_ items: [ConnectionsMenuItem]) {
            for item in items {
                switch item.action {
                case .submenu(let items): run(items)
                case .perform(let perform): if acting.contains(item.title) { perform() }
                }
            }
        }
        run(Array(model.menu(for: row).joined()))
        #expect(done == ["create app shop table", "Drop app shop orders", "duplicate app shop orders", "export app shop orders Data Only", "ddl app shop orders"])
    }

    @Test func aFunctionIsEditedExecutedAndDropped() async throws {
        let model = await openModel(TreeDriver(capabilities: Self.designing))
        model.expanded.insert("a/app/shop/Functions")
        var done: [String] = []
        model.onEditRoutine = { done.append("edit \($1 ?? "") \($2.schema ?? "") \($2.name)(\($2.signature ?? ""))") }
        model.onExecute = { done.append("execute \($1 ?? "") \($2 ?? "") \($3)") }
        model.onChangeTable = { done.append("\($3.rawValue) \($2.kind.rawValue) \($2.name)(\($2.signature ?? ""))") }
        let row = try #require(model.rows.first { $0.id == "a/app/shop/Functions/function sum(a integer)" })
        model.selected = row.id
        #expect(model.press(.enter) && model.press(.edit))
        for item in model.menu(for: row).joined() where ["Execute…", "Drop Function…"].contains(item.title) {
            if case .perform(let perform) = item.action { perform() }
        }
        #expect(done == [
            "edit app shop sum(a integer)", "edit app shop sum(a integer)", "execute app shop call shop.sum",
            "Drop function sum(a integer)",
        ])

        // A driver that cannot edit them: Return does nothing.
        let plain = await openModel(TreeDriver())
        plain.expanded.insert("a/app/shop/Functions")
        plain.onEditRoutine = { _, _, _ in done.append("no") }
        plain.selected = row.id
        #expect(plain.press(.enter) && !plain.press(.edit) && done.count == 4)
    }

    // MARK: Key events

    /// Command-E and Command-R are the tree's only while it has the keyboard,
    /// and only on a row whose menu has them.
    @Test func shortcutsWorkOnlyWhileTheTreeHasTheKeyboard() async throws {
        let driver = TreeDriver(capabilities: Self.designing)
        let model = await openModel(driver)
        let view = ConnectionsPanelView.hosted(model)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 500)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        defer { window.close() }
        // Drawn, so that a shortcut SwiftUI had registered would be there.
        try? await Task.sleep(for: .milliseconds(200))

        var done: [String] = []
        model.onEdit = { done.append("edit \($0)") }
        model.onDesignTable = { done.append("design \($2.name)") }
        func press(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) throws -> Bool {
            window.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
        }
        func connects() -> Int { driver.server.state.withLock(\.connects) }
        let before = connects()

        model.selected = "a"
        window.makeFirstResponder(nil)
        #expect(try !press("e", 14))
        #expect(try !press("r", 15))
        #expect(done.isEmpty)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(connects() == before)

        model.onTakeKeyboard()
        #expect(try press("e", 14))
        model.selected = "a/app/shop/Tables/orders"
        #expect(try press("e", 14))
        #expect(done == ["edit a", "design orders"])
        // No Edit there, and not the same key.
        model.selected = "a/app/shop"
        #expect(try !press("e", 14))
        #expect(try !press("e", 14, [.command, .shift]))
        #expect(try !press("d", 2))
        #expect(done.count == 2)

        driver.server.state.withLock { $0.extra = ["new"] }
        #expect(try press("r", 15))
        await waitFor { model.rows.contains { $0.id == "a/app/shop/Tables/new" } }
        model.selected = nil
        #expect(try !press("r", 15))
    }

    @Test func theViewTakesKeysAndScrollsToTheRow() async throws {
        let driver = TreeDriver()
        driver.server.state.withLock { $0.extra = (0..<200).map { "t\($0)" } }
        let model = await openModel(driver)
        let view = ConnectionsPanelView.hosted(model)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        defer { window.close() }
        func scrollView(in view: NSView) -> NSScrollView? {
            view as? NSScrollView ?? view.subviews.lazy.compactMap(scrollView).first
        }
        await waitFor { scrollView(in: view) != nil }
        let scroll = try #require(scrollView(in: view))
        // Drawn once, as it is before anybody can type in it.
        await waitFor { scroll.documentView.map { $0.frame.height > 1000 } ?? false }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!view.hasKeyboard)
        model.onTakeKeyboard()
        #expect(view.hasKeyboard)

        func press(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) {
            window.sendEvent(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: code)!)
        }
        model.selected = nil
        let arrow: NSEvent.ModifierFlags = [.function, .numericPad]
        press(125, "\u{F701}", arrow)
        #expect(model.selected == "a")
        press(17, "t")
        #expect(model.selected == "a/app/shop/Tables")
        press(119, "\u{F72B}", .function)
        #expect(model.selected == "b")
        await waitFor { scroll.contentView.bounds.maxY >= (scroll.documentView?.frame.height ?? .infinity) - 30 }
        press(115, "\u{F729}", .function)
        await waitFor { scroll.contentView.bounds.minY <= 1 }

        // Page Down is no name to look for, and Command-O is not the letter.
        press(121, "\u{F72D}", .function)
        #expect(!view.handle(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "o", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31))))
        #expect(model.selected == "a")

        #expect(view.responds(to: #selector(NSText.copy(_:))))
        var returned = 0
        model.onReturnKeyboard = { returned += 1 }
        press(53, "\u{1b}")
        #expect(returned == 1)
    }
}

/// Which panel "Next in Side Panel" steps through, in a real window.
@MainActor
@Suite struct PanelSteppingTests {
    private typealias Controller = TerminalWindowController
    private let app = AppDelegate()

    private func makeWindow(_ shown: [(String, DockPlace)]) -> Controller {
        for (id, name) in [("a", "Alpha"), ("b", "Beta"), ("c", "Gamma")] {
            app.connections.save(SavedConnection(id: id, name: name, driver: "postgres", values: [:]))
        }
        let controller = Controller(app: app, docks: [.left: Dock()])
        controller.newTab(directory: nil)
        controller.newTab(directory: nil)
        for (panel, place) in shown {
            controller.movePanel(panel, to: place, at: 0)
            controller.togglePanel(panel, byClick: true)
        }
        return controller
    }

    private func hasKeyboard(_ controller: Controller, _ panel: String) -> Bool {
        controller.keyboardPanels[panel]?.hasKeyboard == true
    }

    @Test func aStepGivesTheTreeTheKeyboardAndConnectsNothing() {
        let controller = makeWindow([(Controller.connectionsPanel, DockPlace(.left))])
        defer { controller.window?.close() }
        let workspace = controller.layout.selectedWorkspace
        controller.stepThroughPanel(offset: 1)
        #expect(controller.connectionsModel.selected == "a")
        #expect(hasKeyboard(controller, Controller.connectionsPanel))
        controller.stepThroughPanel(offset: 1)
        controller.stepThroughPanel(offset: 1)
        controller.stepThroughPanel(offset: -1)
        #expect(controller.connectionsModel.selected == "b")
        #expect(controller.layout.selectedWorkspace == workspace)
        #expect(["a", "b", "c"].allSatisfy { app.connections.state($0) == .disconnected })
        controller.connectionsModel.press(.escape)
        #expect(controller.paneWithKeyboard != nil)
    }

    @Test func thePanelWithTheKeyboardIsSteppedThrough() throws {
        let controller = makeWindow([
            (Controller.workspacesPanel, DockPlace(.left)), (Controller.connectionsPanel, DockPlace(.left, .lower)),
        ])
        defer { controller.window?.close() }
        #expect(controller.paneWithKeyboard != nil)
        let tab = try #require(controller.layout.selectedTab)
        // Nobody has it: the first in dock order, and the pane keeps it.
        controller.stepThroughPanel(offset: -1)
        #expect(controller.layout.selectedTab != tab)
        #expect(controller.connectionsModel.selected == nil)
        #expect(controller.paneWithKeyboard != nil)

        controller.togglePanel(Controller.connectionsPanel)
        #expect(hasKeyboard(controller, Controller.connectionsPanel))
        let kept = controller.layout.selectedTab
        controller.stepThroughPanel(offset: 1)
        #expect(controller.connectionsModel.selected == "a")
        #expect(controller.layout.selectedTab == kept)

        // The other one is reached by its shortcut, and keeps the keyboard.
        controller.togglePanel(Controller.workspacesPanel)
        #expect(hasKeyboard(controller, Controller.workspacesPanel))
        controller.stepThroughPanel(offset: 1)
        #expect(controller.layout.selectedTab == tab)
        #expect(hasKeyboard(controller, Controller.workspacesPanel))
        #expect(controller.connectionsModel.selected == "a")
        controller.togglePanel(Controller.workspacesPanel)
        #expect(!controller.layout.isShowing(Controller.workspacesPanel))
        #expect(controller.paneWithKeyboard != nil)
    }

    /// A tab opened from the tree has no agent: a step in the Agents panel
    /// goes back to the agent the user left, and only the next one moves on.
    @Test(arguments: [1, -1])
    func aStepFromAnotherTabGoesBackToTheAgentLeft(offset: Int) throws {
        let controller = makeWindow([
            (Controller.agentsPanel, DockPlace(.left)), (Controller.connectionsPanel, DockPlace(.left, .lower)),
        ])
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        controller.newTab(directory: nil)
        let agents = controller.layout.panes.map(\.rawValue.uuidString)
        try #require(agents.count == 4)
        for pane in agents { app.agents.apply(AgentEvent(paneID: pane, name: "SessionStart")) }
        #expect(controller.reveal(pane: agents[1]))

        controller.togglePanel(Controller.connectionsPanel)
        controller.newQueryTab(connection: "a")
        #expect(controller.activePane is QueryPane)
        controller.togglePanel(Controller.agentsPanel)
        #expect(hasKeyboard(controller, Controller.agentsPanel))

        #expect(controller.agentsModel.neighbor(offset: offset)?.paneID == agents[1])
        #expect(controller.reveal(pane: agents[1]))
        #expect(controller.agentsModel.neighbor(offset: offset)?.paneID == agents[1 + offset])
    }

    /// Closing it goes back to the agent too, not to the one below.
    @Test func closingATabOpenedFromTheTreeGoesBackToTheAgent() throws {
        let controller = makeWindow([
            (Controller.agentsPanel, DockPlace(.left)), (Controller.connectionsPanel, DockPlace(.left, .lower)),
        ])
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        let agents = controller.layout.panes.map(\.rawValue.uuidString)
        try #require(agents.count == 3)
        for pane in agents { app.agents.apply(AgentEvent(paneID: pane, name: "SessionStart")) }
        #expect(controller.reveal(pane: agents[1]))
        controller.togglePanel(Controller.connectionsPanel)
        controller.newQueryTab(connection: "a")
        controller.closeActivePane()
        #expect(controller.activePaneName == agents[1])
        controller.togglePanel(Controller.agentsPanel)
        #expect(hasKeyboard(controller, Controller.agentsPanel))
        #expect(controller.agentsModel.activePane == agents[1])
    }

    /// The panel with the keyboard says so, wherever it lives.
    @Test(arguments: [DockPlace(.left, .lower), DockPlace(.bottom)])
    func thePanelWithTheKeyboardIsOutlined(place: DockPlace) async {
        let controller = makeWindow([
            (Controller.workspacesPanel, DockPlace(.left)), (Controller.connectionsPanel, place),
        ])
        defer { controller.window?.close() }
        func isOutlined(_ panel: String) -> Bool {
            var view = controller.keyboardPanels[panel]?.superview
            while let at = view, !(at is DockAreaView) {
                if at.layer?.borderWidth ?? 0 > 0 { return true }
                view = at.superview
            }
            return false
        }
        #expect(!isOutlined(Controller.connectionsPanel))
        controller.togglePanel(Controller.connectionsPanel)
        await waitFor { isOutlined(Controller.connectionsPanel) }
        #expect(!isOutlined(Controller.workspacesPanel))
        controller.connectionsModel.press(.escape)
        await waitFor { !isOutlined(Controller.connectionsPanel) }
    }

    /// With no other panel to choose from, one press still hides it; so does
    /// a click on its button.
    @Test func aPanelAloneIsHiddenByOnePress() {
        let controller = makeWindow([(Controller.workspacesPanel, DockPlace(.left))])
        defer { controller.window?.close() }
        controller.togglePanel(Controller.workspacesPanel)
        #expect(!controller.layout.isShowing(Controller.workspacesPanel))
        controller.togglePanel(Controller.connectionsPanel, byClick: true)
        #expect(controller.paneWithKeyboard != nil)
        controller.togglePanel(Controller.connectionsPanel, byClick: true)
        #expect(!controller.layout.isShowing(Controller.connectionsPanel))
    }

    @Test func newQueryTabGoesOnTheSelectedRowWhileTheTreeHasTheKeyboard() throws {
        let controller = makeWindow([(Controller.connectionsPanel, DockPlace(.left))])
        defer { controller.window?.close() }
        controller.newQueryTab(connection: "a")
        controller.stepThroughPanel(offset: 1)
        controller.stepThroughPanel(offset: 1)
        #expect(controller.connectionsModel.selected == "b")
        controller.newQueryTabHere()
        #expect((controller.activePane as? QueryPane)?.savedSettings?["connection"] == "b")
        // The new tab has the keyboard now, not the tree.
        #expect(controller.paneWithKeyboard is QueryPane)
        // So a row selected since does not count: the tab's own place does.
        controller.connectionsModel.selected = "c"
        #expect(controller.newQueryTabHere().savedConnectionID == "b")
    }

    @Test func whatAFunctionReturnsIsSaidOnlyWhereItIsCalledThat() {
        let audit = CatalogNode(name: "audit", kind: "function", detail: "trigger", signature: "")
        #expect(audit.note == nil && audit.help == "audit()\nReturns trigger")
        let email = CatalogNode(name: "email", kind: "column", detail: "text")
        #expect(email.note == "text" && email.help == "email: text")
        #expect(CatalogNode(name: "tidy", kind: "procedure", signature: "").help == "procedure tidy()")
    }
}
