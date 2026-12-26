import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// What a tab that edits a macro holds.
@MainActor
@Observable
final class MacroEditorModel {
    var draft: Macro {
        didSet {
            guard draft != oldValue else { return }
            tryProblem = nil
            if draft.query?.text != oldValue.query?.text { readNames() }
            onChange()
        }
    }
    /// Missing things are said only after a try to save.
    private(set) var showsProblems = false
    var font = NSFont.systemFont(ofSize: 13)
    var text = NSColor.textColor
    var background = NSColor.textBackgroundColor
    var codeFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    var colors: EditorColors?
    @ObservationIgnored private let store: MacroStore?
    @ObservationIgnored let connections: ConnectionStore?
    var assistance = EditorAssistance()
    let places: MacroPlaces
    /// How much of the height the fields have.
    @ObservationIgnored var fieldsShare: CGFloat = 0.3
    /// The Connections panel is to read what is in a connection's database.
    @ObservationIgnored var onNamesNeeded: (String, String?) -> Void = { _, _ in }
    /// What the query's editor completes from, for the place it was made for.
    @ObservationIgnored private var names: (connection: String, database: String?, known: EditorNames)?
    /// The query's editor, to put a value where its cursor is.
    @ObservationIgnored let querySQL = SQLEditing()
    var queryEditor: CodeTextView { querySQL.editor }
    /// Where the editors get their languages.
    @ObservationIgnored var languages = EditorLanguages.standard
    /// Arguments whose variable still follows their name.
    @ObservationIgnored private var namesVariable: Set<String> = []
    /// The variable each argument has in the text, which one being typed anew leaves for later.
    @ObservationIgnored private var placed: [String: String] = [:]
    @ObservationIgnored var onChange: () -> Void = {}
    /// Runs the macro as it is written now, saved or not.
    @ObservationIgnored var onTry: (Macro) -> Void = { _ in }
    /// What was last entered to try it, by argument id. Never saved, and without the secrets.
    @ObservationIgnored var lastValues: [String: String] = [:]
    /// Why it could not be tried, until something changes.
    private var tryProblem: String?
    /// Asks whether to discard the changes.
    @ObservationIgnored var mayDiscard: (String) -> Bool = { _ in true }

    init(
        id: String?, draft: Macro? = nil, kind: Macro.Kind = .command, store: MacroStore?, connections: ConnectionStore? = nil
    ) {
        let id = id ?? draft?.id ?? UUID().uuidString
        self.store = store
        self.connections = connections
        places = MacroPlaces(store: connections)
        let macro = draft ?? store?.saved[id] ?? Macro(id: id, query: kind == .query ? MacroQuery() : nil)
        self.draft = macro
        placed = Dictionary(macro.arguments.map { ($0.id, $0.variable) }, uniquingKeysWith: { first, _ in first })
        querySQL.marksMacroValues = true
        queryEditor.onRun = { [weak self] in self?.run() }
    }

    var isNew: Bool { store?.saved[draft.id] == nil }
    var isEdited: Bool {
        guard let saved = store?.saved[draft.id] else { return !isBlank }
        return draft != saved
    }
    /// A new one nothing was done to yet: closing it loses nothing.
    private var isBlank: Bool {
        draft.name.isEmpty && draft.text.isEmpty && draft.arguments.isEmpty
    }
    var title: String { draft.name.isEmpty ? "New Macro" : draft.name }

    /// False, with what is wrong shown, when it cannot be saved yet.
    @discardableResult
    func save() -> Bool {
        showsProblems = true
        guard draft.canBeSaved, queryProblem == nil, let store else {
            NSSound.beep()
            return false
        }
        store.save(draft)
        showsProblems = false
        namesVariable = []
        onChange()
        return true
    }

    /// Back to what is saved, or to nothing for a new one.
    func startOver() {
        guard isEdited, mayDiscard(title) else { return }
        // A new query stays where it was to run.
        let place = draft.query.map { MacroQuery(connection: $0.connection, database: $0.database, schema: $0.schema) }
        let macro = store?.saved[draft.id] ?? Macro(id: draft.id, query: place)
        namesVariable = []
        placed = Dictionary(macro.arguments.map { ($0.id, $0.variable) }, uniquingKeysWith: { first, _ in first })
        showsProblems = false
        if macro.query?.connection != draft.query?.connection || macro.query?.database != draft.query?.database { places.forget() }
        draft = macro
    }

    // MARK: A query

    /// What the query says, for its fields to bind to.
    var query: MacroQuery {
        get { draft.query ?? MacroQuery() }
        set { draft.query = newValue }
    }

    var kind: Macro.Kind { draft.kind }

    var place: MacroQueryPlace { MacroQueryPlace(query, connections) }

    /// Why a query cannot be saved, for what only its connection can tell.
    private var queryProblem: String? {
        guard draft.kind == .query else { return nil }
        let place = place
        return place.problem ?? query.arguments.lazy.compactMap(place.problem).first
    }

    func choose(connection id: String) {
        guard id != query.connection else { return }
        query.connection = id
        query.database = nil
        query.schema = nil
        places.forget()
        guard let driver = place.driver else { return }
        guard driver.databaseField != nil else {
            readSchemas()
            return readNames()
        }
        // Where it lands is a start; the user can choose another.
        places.readDatabases(id) { [weak self] in
            guard let self, query.connection == id, query.database == nil, let current = $0 else { return }
            query.database = current
            readSchemas()
            readNames()
        }
    }

    func choose(database: String) {
        guard database != query.database else { return }
        query.database = database
        query.schema = nil
        places.forgetSchemas()
        readSchemas()
        readNames()
    }

    func readDatabases() {
        if !query.connection.isEmpty, places.databases == nil { places.readDatabases(query.connection) }
    }

    func readSchemas() {
        guard place.driver?.hasSchemas == true, places.schemas == nil else { return }
        let (id, database) = (query.connection, query.database)
        places.readSchemas(id, database: database) { [weak self] in
            guard let self, query.connection == id, query.database == database, query.schema == nil else { return }
            query.schema = $0
        }
    }

    // MARK: Arguments

    /// `variable` is one the text has already.
    func addArgument(variable: String? = nil) {
        var argument = MacroArgument()
        if let variable {
            argument.variable = variable
            let words = variable.split(separator: "_").joined(separator: " ")
            argument.name = words.prefix(1).uppercased() + words.dropFirst()
        } else {
            argument.variable = unusedVariable("value", besides: argument.id)
            namesVariable.insert(argument.id)
        }
        placed[argument.id] = argument.variable
        draft.arguments.append(argument)
    }

    private func unusedVariable(_ variable: String, besides id: String) -> String {
        let taken = Set(draft.arguments.filter { $0.id != id }.map(\.variable))
        var (name, number) = (variable, 2)
        while taken.contains(name) {
            name = "\(variable)_\(number)"
            number += 1
        }
        return name
    }

    func renameArgument(_ id: String, to name: String) {
        guard let index = draft.arguments.firstIndex(where: { $0.id == id }), draft.arguments[index].name != name else { return }
        draft.arguments[index].name = name
        if namesVariable.contains(id) {
            place(id, as: unusedVariable(MacroArgument.variable(for: name), besides: id))
        }
    }

    /// The user wrote the variable: it no longer follows the name.
    func setVariable(_ id: String, to variable: String) {
        guard draft.arguments.first(where: { $0.id == id })?.variable != variable else { return }
        namesVariable.remove(id)
        place(id, as: variable)
    }

    /// Names the variable, in the text too once it is one no other has.
    private func place(_ id: String, as variable: String) {
        guard let index = draft.arguments.firstIndex(where: { $0.id == id }) else { return }
        var changed = draft
        changed.arguments[index].variable = variable
        if changed.arguments[index].variableProblem(among: changed.arguments) == nil {
            if let old = placed[id], old != variable { changed.rename(variable: old, to: variable) }
            placed[id] = variable
        }
        draft = changed
    }

    func moveArgument(_ id: String, by step: Int) {
        guard let index = draft.arguments.firstIndex(where: { $0.id == id }), draft.arguments.indices.contains(index + step)
        else { return }
        draft.arguments.swapAt(index, index + step)
    }

    /// Why a value cannot go where an argument stands, and what to do about it.
    func problem(_ argument: MacroArgument) -> String? {
        kind == .query ? place.problem(argument) : draft.command.problem(argument)
    }

    /// Whether there is anything to run.
    var canRun: Bool { !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Runs what is written, without saving it. Only what the text uses is asked for.
    func run() {
        guard canRun else { return NSSound.beep() }
        var macro = draft
        macro.arguments.removeAll { !draft.uses($0) }
        tryProblem = (kind == .query ? place.problem : nil)
            ?? draft.unknownVariables.first.map { "{$\($0)} is in the \(kind == .query ? "query" : "script"), but is no argument yet." }
            ?? macro.arguments.lazy.compactMap { [draft] in $0.variableProblem(among: draft.arguments) ?? self.problem($0) }.first
        guard tryProblem == nil else { return NSSound.beep() }
        onTry(macro)
    }

    /// How the query is colored and completed. Until a connection is chosen, as in a new query tab.
    var dialect: SQLDialect? { (place.driver ?? Drivers.registry.driver(Drivers.standard))?.dialect }

    /// The names to complete from: what the Connections panel has read, once `readNames` had it.
    var completionNames: SQLCompletion.Names {
        guard let names, names.connection == query.connection, names.database == query.database else { return .init() }
        var known = names.known.known
        known.schema = query.schema ?? known.schema
        return known
    }

    /// Has the tables and columns read, once there is a query and a place for it.
    private func readNames() {
        let (id, database) = (query.connection, query.database)
        guard let driver = place.driver, !query.text.isEmpty, driver.databaseField == nil || database != nil else { return }
        if names?.connection != id || names?.database != database {
            let known = EditorNames(connection: id, database: database, store: connections)
            known.onNeeded = { [weak self] in self?.onNamesNeeded($0, $1) }
            names = (id, database, known)
        }
        names?.known.read(for: assistance)
    }

    /// What is wrong, for the line under the toolbar.
    var problem: String? {
        if kind == .query, let problem = places.problem { return problem }
        if let tryProblem { return tryProblem }
        guard showsProblems else { return nil }
        return draft.problem ?? (kind == .query ? place.problem : nil)
    }
}

/// Command-Return runs the macro from wherever in its tab the keyboard is.
private final class MacroHostingView: NSHostingView<MacroEditorView> {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // The query's editor has its own, which closes its completions too.
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command, [36, 76].contains(event.keyCode),
            let focused = window?.firstResponder as? NSView, focused.isDescendant(of: self)
        else { return false }
        rootView.model.run()
        return true
    }
}

/// A tab that edits a macro. Its changes are kept with the window until they are saved.
@MainActor
final class MacroPane: NSObject, Pane {
    static let kind = "macro"

    let model: MacroEditorModel
    private let padded = PaddedView()
    private let hosting: MacroHostingView

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(model: MacroEditorModel, appearance: Appearance) {
        self.model = model
        hosting = MacroHostingView(rootView: MacroEditorView(model: model))
        hosting.sizingOptions = []
        super.init()
        model.onChange = { [weak self] in self?.onTitleChange?() }
        padded.contentInset = 0
        padded.content = hosting
        apply(appearance)
    }

    convenience init(
        settings: [String: String], store: MacroStore?, connections: ConnectionStore? = nil, appearance: Appearance
    ) {
        let draft = settings["draft"].flatMap { try? JSONDecoder().decode(Macro.self, from: Data($0.utf8)) }
        self.init(
            model: MacroEditorModel(id: settings["id"], draft: draft, store: store, connections: connections), appearance: appearance)
    }

    var view: NSView { padded }
    /// A new one starts at its name, the first of the fields.
    var keyView: NSView { model.isNew ? RoutinePane.firstField(in: hosting) ?? hosting : hosting }
    private var givingKeyboard: Task<Void, Never>?
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    /// A dot before it while there is something to save, as in a query tab.
    var title: String { (model.isEdited ? "• " : "") + model.title }
    var currentDirectory: String? { nil }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        var settings = ["id": model.draft.id]
        if model.isEdited || model.isNew, let draft = try? JSONEncoder().encode(model.draft) {
            settings["draft"] = String(decoding: draft, as: UTF8.self)
        }
        return settings
    }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.text = NSColor(hex: appearance.textHex) ?? .textColor
        model.background = appearance.backgroundColor
        model.codeFont = appearance.font
        model.colors = EditorColors(appearance)
        model.assistance = EditorAssistance(appearance)
    }

    /// SwiftUI may not have made the fields yet, so the keyboard is given for a while.
    func viewDidAttach() {
        guard model.isNew, givingKeyboard == nil else { return }
        givingKeyboard = Task { [weak self] in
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
    func terminate() { givingKeyboard?.cancel() }
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
        model.onTry = { _ in }
        model.mayDiscard = { _ in false }
        model.onNamesNeeded = { _, _ in }
    }
}

/// The fields over the command or the query, as in the tab of a new function.
struct MacroEditorView: View {
    let model: MacroEditorModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SaveButton(title: "Save", help: "Save the macro (⌘S)") { model.save() }.disabled(!model.isEdited)
                Divider().frame(height: 18)
                if model.kind == .query {
                    MacroPlaceRow(model: model)
                } else {
                    Text(model.title).fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
                    Text("CLI command").opacity(0.55).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button { model.run() } label: {
                    HStack(spacing: 5) {
                        IconView(.play, size: 14).foregroundStyle(Color(nsColor: .systemBlue))
                        Text("Run")
                    }
                }
                .disabled(!model.canRun)
                .help("Run the \(model.kind == .query ? "query" : "script") as it is now in a new tab (⌘↩)")
                IconButton(place: .toolbar, icon: .refresh, help: model.isNew ? "Start over" : "Go back to the saved macro, without your changes") {
                    model.startOver()
                }
                .disabled(!model.isEdited)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            if let problem = model.problem { NoticeLine(problem, .error, .red, font: model.font) }
            Divider()
            HalvesView(
                share: Binding(get: { model.fieldsShare }, set: { model.fieldsShare = $0 }),
                top: MacroFields(model: model), bottom: MacroText(model: model))
        }
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color(nsColor: model.text))
        .background(Color(nsColor: model.background))
    }
}

/// What the macro runs, as text.
private struct MacroText: View {
    @Bindable var model: MacroEditorModel

    var body: some View {
        VStack(spacing: 0) {
            if model.kind == .query {
                EditorBar(icon: .database, title: "SQL Query")
            } else {
                EditorBar(
                    icon: .terminal, title: model.draft.command.interpreter == nil ? "Bash Script" : "Script",
                    note: model.draft.command.interpreter.map { "Runs with \($0)" })
            }
            Divider()
            editor
        }
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color(nsColor: model.text))
        .background(Color(nsColor: model.background))
    }

    @ViewBuilder private var editor: some View {
        if model.kind == .query {
            CodeEditor(
                text: $model.query.text, label: "Query",
                language: .sql(
                    model.querySQL, dialect: model.dialect, assistance: model.assistance,
                    names: { [weak model] in model?.completionNames ?? .init() }),
                look: look, background: model.background)
        } else {
            CodeEditor(
                text: $model.draft.command.text, label: "Script",
                language: .bash(arguments: model.draft.arguments, languages: model.languages), look: look,
                background: model.background)
        }
    }

    private var look: CodeTextView.Look {
        .init(font: model.codeFont, text: model.text, colors: model.colors ?? EditorColors(Appearance()))
    }
}

private struct MacroFields: View {
    @Bindable var model: MacroEditorModel

    var body: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 11) {
                GridRow {
                    label("Name")
                    TextField(
                        "Name", text: $model.draft.name,
                        prompt: Text(model.kind == .query ? "such as Orders of a customer" : "such as Deploy to staging"))
                        .frame(width: 260)
                }
                GridRow(alignment: .top) {
                    label("Arguments").padding(.top, 5)
                    VStack(alignment: .leading, spacing: 6) {
                        arguments
                    }
                }
                // With something to fill in, the dialog always shows.
                if model.draft.asksNothing {
                    GridRow {
                        label("When chosen")
                        Picker("When chosen", selection: $model.draft.start) {
                            Text("Show the dialog").tag(Macro.Start.ask)
                            Text("Run immediately").tag(Macro.Start.run)
                            Text(model.kind == .query ? "Fill in a query tab" : "Leave at the prompt").tag(Macro.Start.fill)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            .fixedSize(horizontal: false, vertical: true)
            .autocorrectionDisabled()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color(nsColor: model.text))
        .background(Color(nsColor: model.background))
    }

    private func label(_ text: String) -> some View { Text(text).opacity(0.55) }

    @ViewBuilder private var arguments: some View {
        let last = model.draft.arguments.count - 1
        ForEach(Array($model.draft.arguments.enumerated()), id: \.element.id) { index, argument in
            MacroArgumentRow(model: model, argument: argument, isFirst: index == 0, isLast: index == last)
        }
        ForEach(model.draft.unknownVariables, id: \.self) { variable in
            HStack {
                Text("{$\(variable)} is in the \(model.kind == .query ? "query" : "script"), but is no argument yet.").foregroundStyle(.orange)
                Button("Add It") { model.addArgument(variable: variable) }
            }
            .fixedSize()
        }
        // The sign itself in line with the fields, not the patch around it.
        IconButton(place: .toolbar, icon: .addCircle, help: "Add an argument") { model.addArgument() }.padding(.leading, -5)
    }
}

/// What there is to say of an argument, under its fields.
private struct MacroArgumentNote: View {
    let problem: String?
    var note: String?

    var body: some View {
        if let text = problem ?? note {
            Text(text)
                .font(.callout)
                .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .frame(maxWidth: 700, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 4)
        }
    }
}

/// Where a macro's query runs: the pickers a query tab has, each there from the start.
private struct MacroPlaceRow: View {
    let model: MacroEditorModel

    var body: some View {
        let (query, places) = (model.query, model.places)
        let place = model.place
        let saved = model.connections?.saved.connections ?? []
        let isGone = !query.connection.isEmpty && place.connection == nil
        MacroPlacePicker(
            label: "Connection", icon: .plug, color: .systemGray, font: model.font,
            current: place.connection?.id,
            placeholder: isGone ? "A saved connection that is gone" : "Choose a connection",
            choices: saved.map {
                .init(id: $0.id, title: $0.name, icon: .driver($0.driver), color: Icon.driverColor($0.driver))
            },
            note: saved.isEmpty ? "Add one in the Connections panel" : nil,
            onChoose: model.choose(connection:))
        if place.driver == nil || place.driver?.databaseField != nil {
            MacroPlacePicker(
                label: "Database", icon: .databaseFilled, color: .systemGreen, font: model.font,
                current: query.database, placeholder: "Choose a database", names: places.databases,
                note: places.problem ?? (places.databases == nil ? "Reading…" : nil),
                onOpen: model.readDatabases, onChoose: model.choose(database:))
                .disabled(place.driver == nil)
        }
        if place.driver == nil || place.driver?.hasSchemas == true {
            MacroPlacePicker(
                label: "Schema", icon: .cube, color: CatalogIcon.schemaColor, font: model.font,
                current: query.schema, placeholder: "Choose a schema", names: places.schemas,
                note: places.problem ?? (places.schemas == nil ? "Reading…" : nil),
                onOpen: model.readSchemas, onChoose: { model.query.schema = $0 })
                .disabled(place.driver == nil)
        }
    }
}

private struct MacroPlacePicker: NSViewRepresentable {
    let label: String
    let icon: Icon
    let color: NSColor
    let font: NSFont
    let current: String?
    let placeholder: String
    var choices: [TargetPicker.Choice] = []
    /// Choices that are their own names.
    var names: [String]?
    var note: String?
    var onOpen: () -> Void = {}
    let onChoose: (String) -> Void

    func makeNSView(context: Context) -> TargetPicker { TargetPicker(label: label, icon: icon, color: color) }

    func updateNSView(_ picker: TargetPicker, context: Context) {
        picker.onOpen = onOpen
        picker.onChoose = onChoose
        picker.font = font
        picker.isEnabled = context.environment.isEnabled
        picker.show(current, placeholder: placeholder, choices: names?.map(picker.choice) ?? choices, note: note)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TargetPicker, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

/// One argument: what it is called, its variable and what its value is.
private struct MacroArgumentRow: View {
    let model: MacroEditorModel
    @Binding var argument: MacroArgument
    let isFirst: Bool
    let isLast: Bool
    private var isQuery: Bool { model.kind == .query }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField(
                    "Human-readable name",
                    text: Binding(get: { argument.name }, set: { model.renameArgument(argument.id, to: $0) }))
                    .frame(width: 180)
                TextField("Variable", text: Binding(get: { argument.variable }, set: { model.setVariable(argument.id, to: $0) }))
                    .font(Font(model.codeFont as CTFont))
                    .frame(width: 150)
                    .help("What stands for the value in the \(isQuery ? "query" : "script"), as \(argument.placeholder)")
                Picker("The value is", selection: $argument.value) {
                    if isQuery {
                        Text("Text").tag(MacroArgument.Value.text)
                        Text("Number").tag(MacroArgument.Value.number)
                        Text("SQL code").tag(MacroArgument.Value.sql)
                    } else {
                        Text("Plain text").tag(MacroArgument.Value.text)
                        Text("Shell code").tag(MacroArgument.Value.shell)
                        Text("Secret").tag(MacroArgument.Value.secret)
                        Text("Switch").tag(MacroArgument.Value.flag)
                    }
                }
                .labelsHidden()
                .frame(width: isQuery ? 110 : 124)
                .help("What the value is")
                if argument.value == .flag {
                    TextField("Such as --dry-run", text: Binding(get: { argument.flag ?? "" }, set: { argument.flag = $0 }))
                        .font(Font(model.codeFont as CTFont))
                        .frame(width: 150)
                        .help("What it puts in the script when it is on")
                } else {
                    Toggle("Required", isOn: $argument.isRequired).fixedSize().frame(width: 88, alignment: .leading)
                }
                IconButton(place: .toolbar, icon: .arrowUp, help: "Move up") { model.moveArgument(argument.id, by: -1) }.disabled(isFirst)
                IconButton(place: .toolbar, icon: .arrowDown, help: "Move down") { model.moveArgument(argument.id, by: 1) }.disabled(isLast)
                IconButton(place: .toolbar, icon: .subtract, help: "Remove") { model.draft.arguments.removeAll { $0.id == argument.id } }
            }
            .fixedSize()
            MacroArgumentNote(
                problem: argument.variableProblem(among: model.draft.arguments) ?? model.problem(argument)
                    ?? (model.showsProblems ? argument.nameProblem : nil),
                note: note)
        }
    }

    private var note: String? {
        if !model.draft.uses(argument) {
            return "Not in the \(isQuery ? "query" : "script") yet: write \(argument.placeholder) where the value goes."
        }
        let empty = argument.isRequired
            ? nil : isQuery ? "Left empty, it is NULL. Nothing equals NULL: the query has to check for it with IS NULL." : nil
        let kind: String? =
            switch argument.value {
            case .sql: "The value goes in as typed, so now() and 1, 2, 3 work."
            case .shell: "The value goes in as typed, so $HOME, $(date) and *.txt work."
            case .secret: "Hidden, and kept out of the script and your shell history. A program it is passed to can still show it."
            case .flag: "On, it puts \(argument.flag ?? "") there. Off, it puts nothing."
            case .text, .number: nil
            }
        let notes = [kind, empty].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
