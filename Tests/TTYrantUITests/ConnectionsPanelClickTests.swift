import AppKit
import DatabaseDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// A server with one database, holding one schema with one table.
private struct OneTableDriver: DatabaseDriver {
    let id = "one"
    let name = "One"
    let dialect = SQLDialect(keywords: [])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection { Connection() }

    struct Connection: DatabaseConnection {
        let summary = "One"
        let database: String? = "app"
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] { [] }
        func cancel() {}
        func databases() async throws -> [String] { ["app"] }
        func catalog() async throws -> [CatalogNode] {
            let table = CatalogNode(
                name: "orders", kind: "table", children: [CatalogNode(name: "id", kind: "column", detail: "integer")])
            return [CatalogNode(name: "shop", kind: "schema", children: [table])]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

/// Real mouse events on a panel in a window.
@MainActor @Suite(.serialized) struct ConnectionsPanelClickTests {
    private static let size = NSSize(width: 300, height: 400)
    /// Points in the panel from its top left, one row under another.
    private enum Row {
        static let connection = 53.0, database = 78.0, schema = 101.0, folder = 124.0, table = 147.0
    }
    private static func arrow(_ depth: Int, _ row: Double) -> NSPoint { NSPoint(x: 16 + 14 * Double(depth), y: row) }

    private let model: ConnectionsPanelModel
    private let window: NSWindow

    init() async {
        // Not started: only the queries beside the file are written.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConnectionStore(
            registry: DriverRegistry([OneTableDriver()]), secrets: NoSecrets(),
            fileURL: folder.appendingPathComponent("connections.json"))
        store.save(SavedConnection(id: "s", name: "S", driver: "one", values: ["db": "app"]))
        model = ConnectionsPanelModel(store: store)
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = ConnectionsPanelView.hosted(model)
        view.frame = NSRect(origin: .zero, size: Self.size)
        window.contentView = view
        // SwiftUI takes clicks only in a window that is on screen; this one is out of sight.
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        model.connect("s")
        model.expanded = ["s/app", "s/app/shop", "s/app/shop/Tables"]
        store.loadCatalog("s", database: "app")
        await waitUntil {
            if case .loaded? = store.catalog("s", database: "app"), case .connected = store.state("s") { true } else { false }
        }
        // A click on a row not drawn yet is lost.
        await waitUntil(every: .milliseconds(50)) { ((try? coloredPixelsOfTheSchemaIcon()) ?? 0) > 20 }
        model.selected = nil
        await pause(for: 0.2)
    }

    /// Waits, and then for the main thread to have caught up. SwiftUI gives up
    /// on a second click by a timer there: a thread busy until after this wait
    /// would get the next click first, and lose the double click it begins.
    private func pause(for seconds: Double = NSEvent.doubleClickInterval + 0.1) async {
        try? await Task.sleep(for: .seconds(seconds))
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func click(_ point: NSPoint, count: Int = 1) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: point.x, y: Self.size.height - point.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0)!)
        }
    }

    private func doubleClick(_ point: NSPoint) {
        click(point)
        click(point, count: 2)
    }

    private func wait(sourceLocation: SourceLocation = #_sourceLocation, for condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: sourceLocation)
    }

    /// The shortest of a few clicks, so that a busy machine does not count.
    private func shortestToggle(_ path: String, at point: NSPoint) async -> Duration {
        var shortest = Duration.seconds(10)
        for _ in 0..<4 {
            let wasOpen = model.expanded.contains(path)
            let start = ContinuousClock.now
            click(point)
            await wait { model.expanded.contains(path) != wasOpen }
            shortest = min(shortest, .now - start)
            // Far enough apart not to be a double click.
            await pause()
        }
        return shortest
    }

    /// An arrow does not wait out the double click its row listens for.
    @Test func anArrowActsAtOnce() async {
        let limit = Duration.milliseconds(200)
        let table = await shortestToggle("s/app/shop/Tables/orders", at: Self.arrow(4, Row.table))
        let folder = await shortestToggle("s/app/shop/Tables", at: Self.arrow(3, Row.folder))
        let schema = await shortestToggle("s/app/shop", at: Self.arrow(2, Row.schema))
        let database = await shortestToggle("s/app", at: Self.arrow(1, Row.database))
        print("arrow delays: table \(table), folder \(folder), schema \(schema), database \(database)")
        #expect(table < limit)
        #expect(folder < limit)
        #expect(schema < limit)
        #expect(database < limit)
    }

    /// How many pixels of a schema's icon have a color, rather than gray.
    private func coloredPixelsOfTheSchemaIcon() throws -> Int {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = Double(image.pixelsWide) / view.bounds.width
        var count = 0
        for x in Int(54 * scale)..<Int(74 * scale) {
            for y in Int((Row.schema - 9) * scale)..<Int((Row.schema + 9) * scale) {
                if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                    color.alphaComponent > 0.5, color.saturationComponent > 0.4 { count += 1 }
            }
        }
        return count
    }

    /// Gray is for what is not connected, which a collapsed schema is not.
    @Test func aCollapsedSchemaKeepsTheColorOfItsIcon() async throws {
        let open = try coloredPixelsOfTheSchemaIcon()
        #expect(open > 20)
        model.expanded = ["s/app"]
        // Past the end of any fade.
        await pause(for: 0.5)
        try await waitUntil { try coloredPixelsOfTheSchemaIcon() == open }
        #expect(try coloredPixelsOfTheSchemaIcon() == open)
    }

    @Test func aClickSelectsAndADoubleClickOpens() async {
        var opened: [String] = []
        model.onOpenTable = { opened.append([$0, $1 ?? "", $2 ?? "", $3].joined(separator: "/")) }
        click(NSPoint(x: 100, y: Row.table))
        await wait { model.selected == "s/app/shop/Tables/orders" }
        await pause()
        #expect(opened.isEmpty)
        // On the name, and on the empty end of the row.
        doubleClick(NSPoint(x: 100, y: Row.table))
        await wait { opened == ["s/app/shop/orders"] }
        await pause()
        doubleClick(NSPoint(x: 270, y: Row.table))
        await wait { opened.count == 2 }
        #expect(!model.expanded.contains("s/app/shop/Tables/orders"))

        model.expanded = ["s/app"]
        await pause()
        doubleClick(NSPoint(x: 100, y: Row.schema))
        await wait { model.expanded.contains("s/app/shop") }
        await pause()
        doubleClick(NSPoint(x: 100, y: Row.folder))
        await wait { model.expanded.contains("s/app/shop/Tables") }
        model.expanded = []
        await pause()
        doubleClick(NSPoint(x: 100, y: Row.database))
        await wait { model.expanded.contains("s/app") }

        model.disconnect("s")
        model.selected = nil
        await pause()
        doubleClick(NSPoint(x: 100, y: Row.connection))
        await wait { model.store.state("s") != .disconnected }
    }

    /// The Queries folder follows the schemas.
    @Test func aSavedQueryShowsAndOpensOnADoubleClick() async throws {
        let queries = model.store.queries
        defer { queries.files.map { try? FileManager.default.removeItem(at: $0.root.deletingLastPathComponent()) } }
        var opened: [SavedQuery] = []
        model.onOpenSavedQuery = { opened.append($0) }
        let query = SavedQuery(connection: "s", database: "app", name: "late orders")
        model.expanded = ["s/app"]
        try queries.save("select 1", as: query)
        await pause(for: 0.2)
        doubleClick(NSPoint(x: 100, y: Row.folder))
        await wait { model.expanded.contains("s/app//Queries") }
        await pause()
        doubleClick(NSPoint(x: 100, y: Row.table))
        await wait { opened == [query] }
        #expect(model.selected == "s/app//Queries/late orders")
    }

    /// The field takes the keyboard with the whole name selected, so typing
    /// replaces it; Return and Escape give the keyboard back to the tree.
    @Test func aSavedQueryIsRenamedInItsRow() async throws {
        let queries = model.store.queries
        defer { queries.files.map { try? FileManager.default.removeItem(at: $0.root.deletingLastPathComponent()) } }
        var renamed: [String] = []
        model.onRenameSavedQuery = { renamed.append("\($0.name) \($1)"); return $1 != "taken" }
        let query = SavedQuery(connection: "s", database: "app", name: "late")
        model.expanded = ["s/app"]
        try queries.save("select 1", as: query)
        func editor() -> NSTextView? { window.firstResponder as? NSTextView }
        func press(_ key: String, _ code: UInt16) throws {
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
        }

        for (key, code) in [("\u{1b}", UInt16(53)), ("\r", 36)] {
            model.beginRenaming(query)
            await wait { editor()?.string == "late" && editor()?.selectedRange().length == 4 }
            editor()?.insertText("soon", replacementRange: NSRange(location: 0, length: 4))
            await wait { model.renaming?.name == "soon" }
            try press(key, code)
            await wait { model.renaming == nil && window.firstResponder === window.contentView }
        }
        #expect(renamed == ["late soon"])
        renamed = []

        // Refused, it stays, with what was typed.
        model.beginRenaming(query)
        await wait { editor()?.string == "late" }
        editor()?.insertText("taken", replacementRange: NSRange(location: 0, length: 4))
        try press("\r", 36)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(renamed == ["late taken"] && model.renaming?.name == "taken" && editor()?.string == "taken")
        try press("\u{1b}", 53)
        await wait { model.renaming == nil }

        model.beginRenaming(query)
        await wait { editor()?.string == "late" }
        editor()?.insertText("gone", replacementRange: NSRange(location: 0, length: 4))
        await wait { model.renaming?.name == "gone" }
        click(NSPoint(x: 100, y: Row.connection))
        await wait { model.renaming == nil }
        #expect(renamed == ["late taken", "late gone"])
    }

    /// A table's row has the same field.
    @Test func aTableIsRenamedInItsRow() async throws {
        var renamed: [String] = []
        model.onRenameTable = { renamed.append("\($0) \($1 ?? "") \($2.schema ?? "").\($2.name) \($3)"); return true }
        let row = try #require(model.rows.first { $0.id == "s/app/shop/Tables/orders" })
        model.beginRenaming(row, CatalogObject(kind: .table, schema: "shop", name: "orders"))
        func editor() -> NSTextView? { window.firstResponder as? NSTextView }
        await wait { editor()?.string == "orders" && editor()?.selectedRange().length == 6 }
        editor()?.insertText("sales", replacementRange: NSRange(location: 0, length: 6))
        await wait { model.renaming?.name == "sales" }
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        await wait { renamed == ["s app shop.orders sales"] && window.firstResponder === window.contentView }
        #expect(model.renaming == nil && model.selected == "s/app/shop/Tables/sales")
    }

    /// Two quick clicks on an arrow fold and unfold; they open nothing.
    @Test func aDoubleClickOnAnArrowOpensNothing() async {
        var opened = 0
        model.onOpenTable = { _, _, _, _ in opened += 1 }
        doubleClick(Self.arrow(4, Row.table))
        await wait { model.selected == "s/app/shop/Tables/orders" }
        await pause()
        #expect(opened == 0)
        #expect(!model.expanded.contains("s/app/shop/Tables/orders"))
    }

    /// The database, the schema and the folder are open, the table is not. A
    /// column's hidden arrow is not told of.
    @Test func anArrowTellsWhetherItsRowIsOpen() async throws {
        let view = try #require(window.contentView)
        func states() -> [String] { accessibilityValues("Contents", in: view) }
        await withAccessibility {
            await wait { states() == ["Expanded", "Expanded", "Expanded", "Collapsed"] }
            model.expanded.insert("s/app/shop/Tables/orders")
            await wait { states() == ["Expanded", "Expanded", "Expanded", "Expanded"] }
        }
    }
}
