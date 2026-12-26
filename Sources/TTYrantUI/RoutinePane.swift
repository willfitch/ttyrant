import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// A function or a procedure being edited, and where it is. One still to be
/// made has no name: its statement says that.
struct RoutinePlace: Equatable {
    var connection: String
    /// Nil for a driver without databases to choose from.
    var database: String?
    var routine: CatalogObject

    var isNew: Bool { routine.name.isEmpty }
}

/// The definition of a function or a procedure, edited as SQL. It holds no
/// connection: each thing it asks the database is asked on one of its own.
@MainActor
@Observable
final class RoutineModel {
    enum Phase: Equatable {
        /// Not read yet: a tab reads it when it is first looked at.
        case waiting
        case loading
        case failed(String)
        case ready
    }

    private(set) var place: RoutinePlace
    private(set) var phase = Phase.waiting
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            problem = nil
            notice = nil
            if isNew, !isWritingField { readFields() }
            if phase == .ready { names.read(for: assistance) }
            onChange()
        }
    }
    /// What the fields beside a new one show. They keep what they had while
    /// the text reads as no statement.
    private(set) var fields: RoutineHeader?
    private(set) var fieldsFollow = false
    /// The text is changing by a field, which has what was typed already.
    @ObservationIgnored private var isWritingField = false
    /// Changes the text where it is shown, for undo to know of it. False
    /// where it is not on screen.
    @ObservationIgnored var rewrite: (String) -> Bool = { _ in false }
    /// What a new one started from: closing it unchanged loses nothing.
    private(set) var template = ""
    /// What the database has.
    private(set) var original = RoutineDefinition(sql: "")
    /// The old one was dropped and the new one not made: the text here is
    /// all there is of it.
    private(set) var isHalfApplied = false
    /// Why the review could not be shown, until something is edited.
    private(set) var problem: String?

    struct Notice: Equatable {
        var text: String
        var isWarning = false
    }
    /// How running the statements went, until something is edited.
    private(set) var notice: Notice?

    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    var textColor = NSColor.textColor
    var background = NSColor.black
    var sqlColors = EditorColors(Appearance())
    /// How the editor helps, as in a query tab.
    var assistance = EditorAssistance(Appearance())

    /// How much of the height the text has; what changed has the rest.
    @ObservationIgnored var textShare: CGFloat = 0.62
    /// How much of it the fields of a new one have; the text has the rest.
    @ObservationIgnored var fieldsShare: CGFloat = 0.52

    @ObservationIgnored private weak var store: ConnectionStore?
    /// The title may have changed.
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var onReview: (TableDesignReview) -> Void = { _ in }
    /// What the text is completed from.
    @ObservationIgnored let names: EditorNames
    /// Asks before edits are thrown away: the question, and the button.
    @ObservationIgnored var confirm: @MainActor (String, String) -> Bool = {
        Confirm.ask($0, detail: "The changes you made here are lost. The database stays as it is.", button: $1)
    }

    init(place: RoutinePlace, store: ConnectionStore?) {
        self.place = place
        self.store = store
        names = EditorNames(connection: place.connection, database: place.database, store: store)
    }

    var driver: (any DatabaseDriver)? {
        store.flatMap { store in store.saved.connection(place.connection).flatMap(store.driver) }
    }
    var isNew: Bool { place.isNew }
    /// A new one goes by the name in its statement, once that was touched.
    var name: String {
        guard isNew else { return place.routine.name }
        let made = isEdited ? driver?.dialect.routineCreated(by: text)?.name : nil
        return made ?? "New \(kind)"
    }
    /// `function` or `procedure`.
    var kind: String { place.routine.kind.rawValue }
    var isEdited: Bool { phase == .ready && (isHalfApplied || text != (isNew ? template : original.sql)) }
    /// A template can be saved as it is.
    var canReview: Bool { phase == .ready && (isNew || isEdited) }

    func isOn(_ connection: String, database: String?) -> Bool {
        place.connection == connection
            && (database == nil || (place.database ?? store?.ownDatabase(of: connection)) == database)
    }

    /// Such as `In app.public on Production`.
    var whereItIs: String {
        let container = [place.database, place.routine.schema].compactMap { $0 }.joined(separator: ".")
        let connection = store?.saved.connection(place.connection)?.name ?? "a connection that is gone"
        return container.isEmpty ? "On \(connection)" : "In \(container) on \(connection)"
    }

    // MARK: Reading

    func loadIfNeeded() {
        guard phase == .waiting else { return }
        if isNew { startOver() } else { load() }
    }

    private func newTemplate() -> String? {
        driver.flatMap {
            let name = QueryText.qualified("new_\(kind)", schema: place.routine.schema, in: $0.dialect)
            return $0.template(creating: place.routine.kind, named: name)
        }
    }

    /// A new one begins as the driver's template, with nothing to read.
    private func startOver() {
        guard let template = newTemplate() else {
            phase = .failed("The connection is no longer there.")
            return onChange()
        }
        self.template = template
        // Not an edit, which would have the database read.
        phase = .loading
        text = template
        readFields()
        phase = .ready
        problem = nil
        onChange()
    }

    // MARK: The fields of a new one

    var syntax: RoutineSyntax? { driver?.capabilities.routineSyntax }

    private func statement() -> RoutineStatement? {
        guard let driver, let syntax else { return nil }
        return RoutineStatement(text, dialect: driver.dialect, syntax: syntax)
    }

    private func readFields() {
        var read = statement()?.header
        fieldsFollow = read != nil
        guard read != nil else { return }
        // The same rows, for the one being typed in to stay.
        for place in read?.arguments.indices ?? 0..<0 where fields?.arguments.indices.contains(place) == true {
            read?.arguments[place].id = fields!.arguments[place].id
        }
        fields = read
        if let read { place.routine.kind = read.kind }
    }

    /// Writes what a field changed into the text, and nothing else.
    func edit(_ change: (inout RoutineHeader) -> Void) {
        guard phase == .ready, fieldsFollow, let old = fields, let driver, var statement = statement() else { return }
        var new = old
        change(&new)
        guard new != old else { return fields = new }
        statement.change(from: old, to: new, startingBody: driver.startingBody)
        write(statement.text)
        fields = new
        onChange()
    }

    private func write(_ text: String) {
        isWritingField = true
        if !rewrite(text) { self.text = text }
        isWritingField = false
    }

    /// The other kind has other modes and options, and a procedure returns nothing.
    func become(_ kind: CatalogObject.Kind) {
        guard let syntax, fieldsFollow, let old = fields, old.kind != kind else { return }
        let isUntouched = !isEdited
        place.routine.kind = kind
        if isUntouched, let other = newTemplate() {
            template = other
            write(other)
            readFields()
            return onChange()
        }
        edit { header in
            header.kind = kind
            header.returns = kind == .function ? syntax.usualType : ""
            header.returnsSet = false
            for place in header.arguments.indices where header.arguments[place].mode.map(syntax.modes(of: kind).contains) == false {
                header.arguments[place].mode = nil
            }
            for (place, option) in syntax.options.enumerated() where option.isForFunctionsOnly && kind == .procedure {
                header.options[place] = 0
            }
        }
    }

    func addArgument() {
        guard let syntax else { return }
        edit { header in
            let names = Set(header.arguments.map(\.name))
            let name = (1...).lazy.map { "arg\($0)" }.first { !names.contains($0) } ?? "arg"
            header.arguments.append(.init(name: name, type: syntax.usualType))
        }
    }

    func retry() {
        if isNew { startOver() } else { load() }
    }

    /// Reads it as it is now; what was edited is forgotten.
    func load(saying notice: Notice? = nil) {
        guard phase != .loading else { return }
        phase = .loading
        let (place, store) = (place, store)
        Task { [weak self] in
            do {
                guard let store else { throw DatabaseError(kind: .connection, message: "The connection is no longer there.") }
                let read = try await store.withConnection(place.connection, database: place.database) {
                    try await $0.routine(place.routine)
                }
                guard let self else { return }
                var notice = notice
                // Said to be saved, but not here.
                if notice == saved, driver?.capabilities.hasOverloads == true, read.sql == original.sql {
                    notice = Notice(
                        text: "The statements ran, but this \(kind) reads as it did before. If they had the arguments of "
                            + "another \(kind) of this name, that one was changed.", isWarning: true)
                }
                original = read
                text = read.sql
                isHalfApplied = false
                problem = nil
                phase = .ready
                self.notice = notice
            } catch {
                self?.phase = .failed(ConnectionStore.describe(error))
            }
            self?.onChange()
        }
    }

    /// Back to what the database has, once the user agrees to lose the edits.
    func reload() {
        guard phase != .loading else { return }
        if isHalfApplied {
            guard confirm("The \(kind) “\(name)” is only here now. Discard it?", "Discard") else { return }
        } else if isEdited {
            guard confirm("Discard the changes to “\(name)”?", "Discard") else { return }
        }
        if isNew { startOver() } else { load() }
    }

    // MARK: Applying

    /// Why the text cannot be saved from this tab. Under another name an
    /// edited one would be another function, and the one there is could be
    /// dropped for it. A new one is what its statement says, on this database.
    private func mismatch(_ made: CatalogObject?, hasSchemas: Bool) -> String? {
        guard let made else {
            return isNew
                ? "This has to be a CREATE FUNCTION or CREATE PROCEDURE statement."
                : "This has to be the CREATE \(kind.uppercased()) statement of “\(name)”."
        }
        let home = hasSchemas ? place.routine.schema : place.database
        let isElsewhere = made.schema != nil && home != nil && made.schema != home
        let other = [made.schema, made.name].compactMap { $0 }.joined(separator: ".")
        if isNew {
            return isElsewhere && !hasSchemas ? "This makes “\(other)”, in another database than this tab is on." : nil
        }
        guard made.kind != place.routine.kind || made.name != name || isElsewhere else { return nil }
        return "This makes the \(made.kind.rawValue) “\(other)”, and this tab changes the \(kind) “\(name)”. "
            + "To make another, use New \(made.kind.rawValue.capitalized)… in the Connections panel."
    }

    /// Shows the statements. Nothing runs until the user says so there.
    func review() {
        guard canReview, let driver, let store else { return NSSound.beep() }
        let made = driver.dialect.routineCreated(by: text)
        problem = mismatch(made, hasSchemas: driver.hasSchemas)
        guard problem == nil, let made else { return }
        if isNew { create(made, driver, store) } else { change(driver, store) }
    }

    private func create(_ made: CatalogObject, _ driver: any DatabaseDriver, _ store: ConnectionStore) {
        let place = place
        var routine = made
        if !driver.hasSchemas { routine.schema = nil }
        let review = TableDesignReview(
            name: made.name, place: whereItIs, isNew: true,
            script: TableScript(
                statements: [text.withoutLastSemicolon], isAtomic: driver.capabilities.hasTransactionalDDL),
            warnings: [], noun: made.kind.rawValue)
        /// The arguments of those that had the name already.
        var before: Set<String> = []
        review.perform = { willSend in
            try await store.change(
                place.connection, database: place.database, sql: review.script.sql, willSend: willSend,
                check: { connection in
                    if driver.hasSchemas, routine.schema == nil { routine.schema = await connection.currentSchema() }
                    before = try await Self.signatures(of: routine, on: connection)
                })
        }
        review.onApplied = { [weak self] in
            // Not to be made a second time while it is looked up.
            self?.phase = .loading
            Task { await self?.becomeEditor(of: routine, before: before) }
        }
        onReview(review)
    }

    /// The tab goes on as the editor of what it made. The database knows its
    /// arguments as it writes them, which the statement need not.
    private func becomeEditor(of made: CatalogObject, before: Set<String>) async {
        var routine = made
        let after = try? await store?.withConnection(place.connection, database: place.database) {
            try await Self.signatures(of: made, on: $0)
        }
        let new = (after ?? []).subtracting(before)
        routine.signature = new.count == 1 ? new.first : after?.count == 1 ? after?.first : nil
        place.routine = routine
        phase = .waiting
        load(saying: Notice(text: "The \(kind) was created."))
    }

    private func change(_ driver: any DatabaseDriver, _ store: ConnectionStore) {
        let (place, original, text, wasGone) = (place, original, text, isHalfApplied)
        let review = TableDesignReview(
            name: name, place: whereItIs, isNew: false, script: driver.script(changing: place.routine, to: text),
            warnings: wasGone ? [] : original.warnings, noun: kind)
        let hasOverloads = driver.capabilities.hasOverloads
        /// The arguments of every one of this name, before and after.
        var before: Set<String> = []
        review.perform = { willSend in
            try await store.change(
                place.connection, database: place.database, sql: review.script.sql, willSend: willSend,
                check: { connection in
                    if !wasGone, try await connection.routine(place.routine).sql != original.sql {
                        throw TableDesignReview.Outdated()
                    }
                    if hasOverloads { before = try await Self.signatures(of: place.routine, on: connection) }
                    try await connection.prepare(changing: place.routine, from: original, to: text)
                })
        }
        review.onApplied = { [weak self] in
            guard let self else { return }
            guard hasOverloads else { return load(saying: saved) }
            Task { await self.follow(from: before) }
        }
        review.onHalfApplied = { [weak self] in
            self?.isHalfApplied = true
            self?.onChange()
        }
        onReview(review)
    }

    private var saved: Notice { Notice(text: "The \(kind) was saved to the database.") }

    /// With other arguments, what was made is another function beside the old
    /// one, or, where they only got names, the same one under another
    /// signature. The database says neither, so its catalog is compared.
    private func follow(from before: Set<String>) async {
        let place = place
        let after = try? await store?.withConnection(place.connection, database: place.database) {
            try await Self.signatures(of: place.routine, on: $0)
        }
        guard let after, let signature = place.routine.signature else { return load(saying: saved) }
        let made = after.subtracting(before)
        guard let new = made.first, made.count == 1 else { return load(saying: saved) }
        self.place.routine.signature = new
        guard after.contains(signature) else { return load(saying: saved) }
        load(
            saying: Notice(
                text: "With other arguments, this is another \(kind). The old one, \(name)(\(signature)), is still there: "
                    + "drop it from the Connections panel if it is not needed.",
                isWarning: true))
    }

    private static func signatures(
        of routine: CatalogObject, on connection: any DatabaseConnection
    ) async throws -> Set<String> {
        let all = try await connection.catalog()
        let nodes = routine.schema.map { schema in
            all.first { $0.kind == "schema" && $0.name == schema }?.children ?? []
        } ?? all
        return Set(nodes.filter { $0.kind == routine.kind.rawValue && $0.name == routine.name }.compactMap(\.signature))
    }
}

/// A tab that edits one function or procedure.
@MainActor
final class RoutinePane: NSObject, ReviewedPane {
    static let kind = "routine"

    let model: RoutineModel
    private let padded = PaddedView()
    private let hosting: NSHostingView<RoutineView>
    private let sql = SQLEditing()
    private var editor: CodeTextView { sql.editor }

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(place: RoutinePlace, connections: ConnectionStore?, appearance: Appearance) {
        model = RoutineModel(place: place, store: connections)
        hosting = NSHostingView(rootView: RoutineView(model: model, editor: sql))
        hosting.sizingOptions = []
        super.init()
        sql.names = { [weak self] in self?.model.names.known ?? .init() }
        model.onChange = { [weak self] in self?.changed() }
        model.rewrite = { [weak self] text in
            guard let self, editor.window != nil, editor.string == model.text else { return false }
            editor.rewrite(as: text)
            return model.text == text
        }
        padded.contentInset = 0
        padded.content = hosting
        apply(appearance)
    }

    /// A tab as it was saved. Edits are not: it reads its function again, or
    /// starts a new one over.
    convenience init?(settings: [String: String], connections: ConnectionStore?, appearance: Appearance) {
        guard let connection = settings["connection"], let kind = settings["kind"].flatMap(CatalogObject.Kind.init), kind.isRoutine
        else { return nil }
        let routine = CatalogObject(kind: kind, schema: settings["schema"], name: settings["name"] ?? "", signature: settings["signature"])
        self.init(
            place: RoutinePlace(connection: connection, database: settings["database"], routine: routine),
            connections: connections, appearance: appearance)
    }

    /// The text takes the keyboard once there is any, if this tab has it.
    private func changed() {
        onTitleChange?()
        guard model.phase == .ready else { return }
        givingKeyboard?.cancel()
        givingKeyboard = Task { [weak self] in
            // SwiftUI may not have made the fields yet, so it is tried for a while.
            for _ in 0..<200 {
                guard let self, !Task.isCancelled else { return }
                if let window = hosting.window {
                    guard window.firstResponder === hosting else { return }
                    let target = keyView
                    if target !== hosting, window.makeFirstResponder(target) { return }
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }
    private var givingKeyboard: Task<Void, Never>?

    var view: NSView { padded }
    private var hasFields: Bool { model.isNew && model.syntax != nil }
    /// A new one starts at its name, the first of the fields.
    var keyView: NSView {
        guard model.phase == .ready, editor.window != nil else { return hosting }
        return hasFields ? Self.firstField(in: hosting) ?? hosting : editor
    }
    static func firstField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { firstField(in: $0) }.first
    }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    var title: String { (model.isEdited ? "• " : "") + model.name }
    var currentDirectory: String? { nil }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        let routine = model.place.routine
        var settings = ["connection": model.place.connection, "kind": routine.kind.rawValue]
        settings["name"] = model.isNew ? nil : routine.name
        settings["database"] = model.place.database
        settings["schema"] = routine.schema
        settings["signature"] = routine.signature
        return settings
    }

    var editedName: String { model.name }
    var hasUnappliedEdits: Bool { model.isEdited }
    var onReview: (TableDesignReview) -> Void {
        get { model.onReview }
        set { model.onReview = newValue }
    }
    func review() { model.review() }
    func isOn(_ connection: String, database: String?) -> Bool { model.isOn(connection, database: database) }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.codeFont = appearance.font
        model.textColor = NSColor(hex: appearance.textHex) ?? .textColor
        model.background = appearance.backgroundColor
        model.sqlColors = EditorColors(appearance)
        model.assistance = EditorAssistance(appearance)
    }

    func viewDidAttach() { model.loadIfNeeded() }
    func terminate() { givingKeyboard?.cancel() }
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}

struct RoutineView: View {
    @Bindable var model: RoutineModel
    let editor: SQLEditing

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            notice
            Divider()
            switch model.phase {
            case .waiting, .loading:
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let reason):
                VStack(spacing: 12) {
                    Label(reason, icon: .error).foregroundStyle(.red).textSelection(.enabled)
                    Button("Try Again") { model.retry() }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                if model.isNew, model.syntax != nil {
                    HalvesView(
                        share: Binding(get: { model.fieldsShare }, set: { model.fieldsShare = $0 }),
                        top: RoutineFields(model: model), bottom: RoutineText(model: model, editor: editor))
                } else if model.isNew {
                    RoutineText(model: model, editor: editor)
                } else {
                    HalvesView(
                        share: Binding(get: { model.textShare }, set: { model.textShare = $0 }),
                        top: RoutineText(model: model, editor: editor), bottom: RoutineChangesHalf(model: model))
                }
            }
        }
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color(nsColor: model.textColor))
        .background(Color(nsColor: model.background))
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            SaveButton { model.review() }
                .disabled(!model.canReview)
            Divider().frame(height: 18).padding(.horizontal, 4)
            Text(model.name + (model.place.routine.signature.map { "(\($0))" } ?? ""))
                .fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
            Text(model.whereItIs).opacity(0.55).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            IconButton(place: .toolbar, icon: .refresh, help: model.isNew ? "Start over" : "Read the \(model.kind) again, without your changes") { model.reload() }
                .disabled(model.phase == .loading || (model.isNew && !model.isEdited))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var notice: some View {
        if let problem = model.problem {
            NoticeLine(problem, .error, .red, font: model.font).textSelection(.enabled)
        } else if model.isHalfApplied {
            NoticeLine(
                "The \(model.kind) may be gone from the database: the old one was dropped, and making the new one failed. "
                    + "Its text is still here. Save it again to make it.", .warning, .orange, font: model.font)
        } else if let notice = model.notice {
            NoticeLine(
                notice.text, notice.isWarning ? .warning : .checkmarkCircle, notice.isWarning ? .orange : .green,
                font: model.font)
        }
    }
}

private struct RoutineText: View {
    @Bindable var model: RoutineModel
    let editor: SQLEditing

    var body: some View {
        VStack(spacing: 0) {
            EditorBar(icon: model.place.routine.kind == .procedure ? .procedure : .function, title: model.kind.capitalized)
            Divider()
            CodeEditor(
                text: $model.text, label: "Definition",
                language: .sql(editor, dialect: model.driver?.dialect, assistance: model.assistance),
                look: .init(font: model.codeFont, text: model.textColor, colors: model.sqlColors), background: model.background)
        }
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color(nsColor: model.textColor))
        .background(Color(nsColor: model.background))
    }
}

/// Follows the model, as the halves are made once.
private struct RoutineChangesHalf: View {
    let model: RoutineModel

    var body: some View {
        RoutineChanges(
            original: model.original.sql, text: model.text, dialect: model.driver?.dialect,
            font: model.font, codeFont: model.codeFont, textColor: model.textColor, background: model.background,
            sqlColors: model.sqlColors)
    }
}

/// What saving a definition would change, as it is typed.
struct RoutineChanges: View {
    /// What the database has.
    let original: String
    let text: String
    let dialect: SQLDialect?
    let font: NSFont
    let codeFont: NSFont
    let textColor: NSColor
    let background: NSColor
    let sqlColors: EditorColors

    var body: some View {
        let diff = GitDiff(from: original, to: text)
        VStack(spacing: 0) {
            EditorBar(icon: .plusMinus, title: "Changes", added: diff.added, deleted: diff.deleted)
            Divider()
            if diff.lines.isEmpty {
                Text("Same as in the database.").opacity(0.55).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                rows(diff)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .font(Font(font as CTFont))
        .foregroundStyle(Color(nsColor: textColor))
        .background(Color(nsColor: background))
    }

    private func rows(_ diff: GitDiff) -> some View {
        let largest = diff.lines.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
        let digit = ("0" as NSString).size(withAttributes: [.font: codeFont]).width
        let old = Self.tokens(original, dialect)
        let new = Self.tokens(text, dialect)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(diff.lines) { line in
                    DiffLineRow(
                        line: line, tokens: line.new.map { new[$0] ?? [] } ?? line.old.map { old[$0] ?? [] },
                        colors: colors, numberWidth: CGFloat(max(2, String(largest).count)) * digit + 4, wraps: true)
                }
            }
            .environment(\.surface, .center)
            .font(Font(codeFont as CTFont))
            .padding(.bottom, 10)
        }
    }

    /// The editor's own, so that a line looks the same in both halves.
    private var colors: CodeColors {
        var colors = CodeColors(Appearance())
        colors.keyword = Color(nsColor: sqlColors.keyword)
        colors.typeName = Color(nsColor: sqlColors.typeName)
        colors.string = Color(nsColor: sqlColors.string)
        colors.number = Color(nsColor: sqlColors.number)
        colors.comment = Color(nsColor: sqlColors.comment)
        return colors
    }

    /// By line, counted from 1. The whole text is read at once: a line alone
    /// does not say whether it is in a string or a comment.
    static func tokens(_ sql: String, _ dialect: SQLDialect?) -> [Int: [CodeToken]] {
        guard let dialect else { return [:] }
        let text = sql as NSString
        var found: [Int: [CodeToken]] = [:]
        var (line, start, end) = (1, 0, 0)
        func measure() { text.getLineStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: start, length: 0)) }
        measure()
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect, opensBodies: true) {
            let kind: CodeToken.Kind
            switch token.kind {
            case .keyword: kind = .keyword
            case .typeName: kind = .typeName
            case .string: kind = .string
            case .number: kind = .number
            case .comment: kind = .comment
            case .quotedIdentifier, .parameter: continue
            }
            while token.range.location >= end, end < text.length {
                (line, start) = (line + 1, end)
                measure()
            }
            // One may go on over several lines.
            while true {
                let part = NSIntersectionRange(token.range, NSRange(location: start, length: end - start))
                if part.length > 0 {
                    found[line, default: []].append(
                        CodeToken(kind: kind, range: NSRange(location: part.location - start, length: part.length)))
                }
                guard NSMaxRange(token.range) > end, end < text.length else { break }
                (line, start) = (line + 1, end)
                measure()
            }
        }
        return found
    }
}
