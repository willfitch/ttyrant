import AppKit
import DatabaseDriver
import SwiftUI

struct TableDesignView: View {
    @Bindable var model: TableDesignModel
    @FocusState private var nameHasFocus: Bool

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
                    Button("Try Again") { model.load() }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                HalvesView(
                    share: Binding(get: { model.gridShare }, set: { model.gridShare = $0 }),
                    top: DesignHalf(model: model) { DesignFields(model: model) },
                    bottom: DesignHalf(model: model) { DesignPreview(model: model) })
            }
        }
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color(nsColor: model.text))
        .background(Color(nsColor: model.background))
        .onAppear { if model.isNew, model.phase == .ready { nameHasFocus = true } }
    }

    // MARK: Above the grid

    private var toolbar: some View {
        HStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                save(isShort: false)
                save(isShort: true)
            }
            .layoutPriority(1)
            .disabled(!model.canReview)
            Divider().frame(height: 18).padding(.horizontal, 4)
            Picker("Show", selection: $model.page) {
                ForEach(TableDesignModel.Page.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(model.phase != .ready)
            Divider().frame(height: 18).padding(.horizontal, 4)
            switch model.page {
            case .columns: columnTools
            case .indexes: indexTools
            case .foreignKeys: foreignKeyTools
            case .constraints: constraintTools
            case .triggers: triggerTools
            case .options: EmptyView()
            }
            // The options have nothing to add or drop.
            if model.page != .options { Divider().frame(height: 18).padding(.horizontal, 4) }
            if model.isNew, model.phase == .ready {
                TextField("Table name", text: Binding(
                    get: { model.design.table.name }, set: { name in model.edit { $0.table.name = name } }))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .focused($nameHasFocus)
                    .frame(minWidth: 80, maxWidth: 220)
            } else {
                Text(model.name).fontWeight(.semibold).lineLimit(1)
            }
            Text(model.whereItIs).opacity(0.55).lineLimit(1).truncationMode(.middle).layoutPriority(-1)
            Spacer(minLength: 8)
            IconButton(
                place: .toolbar, icon: .refresh, help: model.isNew ? "Start over" : "Read the table again, without your changes"
            ) { model.reload() }
                .disabled(model.phase == .loading || (model.isNew && !model.isEdited))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    /// One for the whole table, whatever page is in view.
    private func save(isShort: Bool) -> some View {
        SaveButton(isShort: isShort, help: "Review and save all changes in this tab (⌘S)") { model.review() }.fixedSize()
    }

    @ViewBuilder private var columnTools: some View {
        IconButton(place: .toolbar, icon: .addCircle, help: "Add a column", color: .green) { model.addColumn() }
            .disabled(model.phase != .ready || model.isHalfApplied)
        IconButton(
            place: .toolbar, icon: model.keepsSelection ? .undo : .subtractCircle,
            help: model.keepsSelection ? "Keep the selected columns" : "Drop the selected columns",
            color: model.keepsSelection ? nil : .red
        ) { model.dropSelection() }
            .disabled(!model.canEditSelection)
        IconButton(place: .toolbar, icon: .key, help: "Put the selected columns in the primary key, or take them out", color: .orange) {
            model.keySelection()
        }
        .disabled(!model.canKeySelection)
    }

    @ViewBuilder private var indexTools: some View {
        IconButton(place: .toolbar, icon: .addCircle, help: "Add an index", color: .green) { model.addIndex() }
            .disabled(model.phase != .ready || model.isHalfApplied)
        IconButton(
            place: .toolbar, icon: model.keepsIndexes ? .undo : .subtractCircle,
            help: model.keepsIndexes ? "Keep the selected indexes" : "Drop the selected indexes",
            color: model.keepsIndexes ? nil : .red
        ) { model.dropIndexes() }
            .disabled(!model.canEditIndexes)
    }

    @ViewBuilder private var foreignKeyTools: some View {
        IconButton(place: .toolbar, icon: .addCircle, help: "Add a foreign key", color: .green) { model.addForeignKey() }
            .disabled(model.phase != .ready || model.isHalfApplied)
        IconButton(
            place: .toolbar, icon: model.keepsForeignKeys ? .undo : .subtractCircle,
            help: model.keepsForeignKeys ? "Keep the selected foreign keys" : "Drop the selected foreign keys",
            color: model.keepsForeignKeys ? nil : .red
        ) { model.dropForeignKeys() }
            .disabled(!model.canEditForeignKeys)
    }

    @ViewBuilder private var constraintTools: some View {
        IconButton(place: .toolbar, icon: .addCircle, help: "Add a unique or check constraint", color: .green) { model.addConstraint() }
            .disabled(model.phase != .ready || model.isHalfApplied)
        IconButton(
            place: .toolbar, icon: model.keepsConstraints ? .undo : .subtractCircle,
            help: model.keepsConstraints ? "Keep the selected constraints" : "Drop the selected constraints",
            color: model.keepsConstraints ? nil : .red
        ) { model.dropConstraints() }
            .disabled(!model.canEditConstraints)
    }

    @ViewBuilder private var triggerTools: some View {
        IconButton(place: .toolbar, icon: .addCircle, help: "Add a trigger", color: .green) { model.addTrigger() }
            .disabled(model.phase != .ready || model.isHalfApplied)
        IconButton(
            place: .toolbar, icon: model.keepsTriggers ? .undo : .subtractCircle,
            help: model.keepsTriggers ? "Keep the selected triggers" : "Drop the selected triggers",
            color: model.keepsTriggers ? nil : .red
        ) { model.dropTriggers() }
            .disabled(!model.canEditTriggers)
    }

    @ViewBuilder private var notice: some View {
        if model.wasRenamedInEdit {
            NoticeLine(
                "The table was renamed during these changes. Reload to go on with it.", .warning, .orange, font: model.font)
        } else if model.isHalfApplied {
            NoticeLine(
                "Some statements ran and others did not. Reload to see what the table is now.", .warning, .orange, font: model.font)
        } else if let problem = model.problem {
            NoticeLine(problem, .error, .red, font: model.font).textSelection(.enabled)
        } else if let applied = model.applied {
            NoticeLine(applied, .checkmarkCircle, .green, font: model.font)
        }
    }
}

/// A line under the toolbar. Its icon is centered on the capitals of the
/// first line, whatever the size of the app's font: a label sets it by a
/// fixed share of its own height, which sits low beside larger text.
struct NoticeLine: View {
    private let text: String
    private let icon: Icon
    private let color: Color
    private let font: NSFont

    init(_ text: String, _ icon: Icon, _ color: Color, font: NSFont) {
        self.text = text
        self.icon = icon
        self.color = color
        self.font = font
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            IconView(icon).alignmentGuide(.firstTextBaseline) { [height = font.capHeight] in $0.height / 2 + height / 2 }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding([.horizontal, .bottom], 10)
    }
}

/// One view over another, such as a grid over its SQL. Not SwiftUI's
/// `VSplitView`, which moves the divider when what is in a half changes. The
/// halves are made once, and follow their own models from then on.
struct HalvesView<Top: View, Bottom: View>: NSViewRepresentable {
    /// How much of the height the top half has.
    let share: Binding<CGFloat>
    let top: Top
    let bottom: Bottom

    func makeNSView(context: Context) -> HalvesSplitView { HalvesSplitView(share, AnyView(top), AnyView(bottom)) }
    func updateNSView(_ split: HalvesSplitView, context: Context) {}
}

final class HalvesSplitView: NSSplitView, NSSplitViewDelegate {
    private let share: Binding<CGFloat>
    private var placedHeight: CGFloat = 0

    init(_ share: Binding<CGFloat>, _ top: AnyView, _ bottom: AnyView) {
        self.share = share
        super.init(frame: .zero)
        isVertical = false
        dividerStyle = .thin
        delegate = self
        for half in [top, bottom] {
            let view = NSHostingView(rootView: half)
            // The divider says how large a half is, not what is in it.
            view.sizingOptions = []
            addArrangedSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        if bounds.height > 0, bounds.height != placedHeight {
            placedHeight = bounds.height
            let chosen = share.wrappedValue
            setPosition(bounds.height * chosen, ofDividerAt: 0)
            // Kept as the user chose it, whatever a small window made of it.
            share.wrappedValue = chosen
        }
        super.layout()
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        // Only a divider that moved, not the whole view.
        guard notification.userInfo?["NSSplitViewDividerIndex"] != nil, bounds.height == placedHeight, placedHeight > 0
        else { return }
        share.wrappedValue = arrangedSubviews[0].frame.height / bounds.height
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        min(120, bounds.height / 2)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        max(bounds.height - 60, bounds.height / 2)
    }
}

/// The look a half does not get from the view around the split.
private struct DesignHalf<Content: View>: View {
    let model: TableDesignModel
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .font(Font(model.font as CTFont))
            .foregroundStyle(Color(nsColor: model.text))
            .background(Color(nsColor: model.background))
    }
}

/// The grid, and what it has no column for.
private struct DesignFields: View {
    @Bindable var model: TableDesignModel

    var body: some View {
        switch model.page {
        case .columns: columns
        case .indexes:
            VStack(spacing: 0) {
                FormLook {
                    DesignListView(
                        list: IndexList(model: model), design: model.design, selection: model.pickedIndexes,
                        rowToEdit: model.indexToEdit, isLocked: model.isHalfApplied, font: model.font, text: model.text,
                        background: model.background)
                }
                if let note = model.indexNote {
                    Divider()
                    Text(note)
                        .opacity(0.7)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .foreignKeys:
            FormLook {
                DesignListView(
                    list: ForeignKeyList(model: model), design: model.design, selection: model.pickedForeignKeys,
                    rowToEdit: model.foreignKeyToEdit, isLocked: model.isHalfApplied, font: model.font, text: model.text,
                    background: model.background)
            }
        case .constraints:
            FormLook {
                DesignListView(
                    list: ConstraintList(model: model), design: model.design, selection: model.pickedConstraints,
                    rowToEdit: model.constraintToEdit, isLocked: model.isHalfApplied, font: model.font, text: model.text,
                    background: model.background)
            }
        case .triggers: triggers
        case .options: options
        }
    }

    /// The triggers, and under them the statement of the one picked: a
    /// trigger is SQL, with no fields to break it into.
    private var triggers: some View {
        let picked = model.pickedTrigger.flatMap { $0.isDropped ? nil : $0 }
        return VStack(spacing: 0) {
            FormLook {
                DesignListView(
                    list: TriggerList(model: model), design: model.design, selection: model.pickedTriggers,
                    rowToEdit: model.triggerToEdit, isLocked: model.isHalfApplied, font: model.font, text: model.text,
                    background: model.background)
            }
                .frame(maxHeight: picked == nil ? .infinity : 112)
            if let picked {
                Divider()
                Group {
                    if let function = model.fixedFunction(ofTrigger: picked.id) {
                        VStack(spacing: 0) {
                            TriggerStatement(model: model, id: picked.id)
                            Divider()
                            Text("Runs \(function), which can’t be edited here.")
                                .opacity(0.7)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if model.capabilities.triggersRunFunctions {
                        HalvesView(
                            share: Binding(get: { model.triggerShare }, set: { model.triggerShare = $0 }),
                            top: DesignHalf(model: model) { TriggerStatement(model: model, id: picked.id) },
                            bottom: DesignHalf(model: model) { TriggerFunction(model: model, id: picked.id) })
                    } else {
                        TriggerStatement(model: model, id: picked.id)
                    }
                }
                // Another trigger is other text, not an edit of this one to undo.
                .id(picked.id)
            }
        }
    }

    private var options: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 9) {
                GridRow {
                    Text("Comment").opacity(0.55)
                    TextField("None", text: model.comment, axis: .vertical).lineLimit(1...4).frame(maxWidth: 460)
                }
                ForEach(model.tableOptions) { option in
                    GridRow {
                        Text(option.label).opacity(0.55)
                        CollationPicker(name: model.option(option), names: option.names, label: option.label)
                            .frame(width: 260)
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.isHalfApplied)
        }
    }

    private var columns: some View {
        VStack(spacing: 0) {
            FormLook {
                TableDesignGridView(
                    model: model, design: model.design, selection: model.selection, rowToEdit: model.rowToEdit,
                    isLocked: model.isHalfApplied, font: model.font, text: model.text, background: model.background)
            }
            if let id = model.selected, let row = model.design.rows.first(where: { $0.id == id }), !row.isDropped {
                Divider()
                details(row)
            }
        }
    }

    /// What has no column in the grid, for the row picked there: in a line
    /// where there is room for it.
    private func details(_ row: TableDesign.Row) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { detailFields(row) }
            VStack(alignment: .leading, spacing: 6) { detailFields(row) }
        }
        .textFieldStyle(.roundedBorder)
        .autocorrectionDisabled()
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(model.isHalfApplied)
    }

    @ViewBuilder private func detailFields(_ row: TableDesign.Row) -> some View {
        let id = row.id
        HStack(spacing: 6) {
            Text("Generated").opacity(0.55)
            Picker("Generated", selection: model.source(id)) {
                ForEach(model.sources(id), id: \.self) { Text($0.rawValue) }
            }
            .labelsHidden()
            .fixedSize()
            if case .expression? = row.column.generation {
                TextField("SQL, such as price * amount", text: model.expression(id)).frame(width: 220)
            }
        }
        if model.hasCollation(row.column) {
            HStack(spacing: 6) {
                Text("Collation").opacity(0.55)
                CollationPicker(name: model.collation(id), names: model.choices.collations.map(\.name))
                    .frame(width: 210)
            }
        }
        if model.canUpdateToNow(row.column) {
            Toggle("Set to the current time on update", isOn: model.updatesToNow(id)).fixedSize()
        }
    }
}

/// The `CREATE TRIGGER` statement of the trigger picked.
private struct TriggerStatement: View {
    let model: TableDesignModel
    let id: TableDesign.Trigger.ID

    var body: some View {
        VStack(spacing: 0) {
            EditorBar(icon: .flash, title: "Trigger", isUnsaved: model.hasUnsavedDefinition(ofTrigger: id))
            Divider()
            TriggerEditor(model: model, label: "Trigger", text: model.definition(ofTrigger: id))
        }
    }
}

/// The function that trigger runs, for a database whose triggers have no body.
private struct TriggerFunction: View {
    let model: TableDesignModel
    let id: TableDesign.Trigger.ID

    private var note: String? {
        model.runsItsFunction(trigger: id).map { $0 ? "Run by this trigger" : "Not run by this trigger" }
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorBar(icon: .function, title: "Function", note: note, isUnsaved: model.hasUnsavedFunction(ofTrigger: id))
            Divider()
            TriggerEditor(
                model: model, label: "Function", text: model.function(ofTrigger: id),
                isLocked: model.isFunctionLocked(ofTrigger: id))
        }
    }
}

private struct TriggerEditor: View {
    let model: TableDesignModel
    let label: String
    let text: Binding<String>
    var isLocked = false

    var body: some View {
        CodeEditor(
            text: text, label: label, isEditable: !model.isHalfApplied && !isLocked,
            language: .sql(
                dialect: model.driver?.dialect, assistance: model.assistance,
                names: { [weak model] in model?.triggerNames ?? .init() }),
            look: .init(font: model.codeFont, text: model.text, colors: model.sqlColors), background: model.background)
            .opacity(isLocked ? 0.45 : 1)
    }
}

/// The SQL the edits come to, as they are made.
private struct DesignPreview: View {
    let model: TableDesignModel

    var body: some View {
        let (sql, note) = model.preview
        VStack(spacing: 0) {
            // It is not one more editor.
            EditorBar(icon: .database, title: "Changes to be made")
            Divider()
            if let note {
                Text(note).opacity(0.55).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SQLPreview(
                    sql: sql, dialect: model.driver?.dialect, colors: model.sqlColors, font: model.codeFont,
                    background: model.background)
            }
        }
    }
}

/// Save in the toolbar of an editor of SQL, in words: beside so much text, an
/// icon alone is missed. Command-S does the same through the menu.
struct SaveButton: View {
    var title = "Save…"
    /// Only the icon, where there is no room for the title.
    var isShort = false
    var help = "Show the SQL, then run it (⌘S)"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                IconView(.save, size: 14)
                if !isShort { Text(title) }
            }
        }
        .accessibilityLabel(title)
        // In color, for it to look disabled only when it is.
        .buttonStyle(.borderedProminent)
        .help(help)
    }
}

/// SQL to read and copy, colored as in a query tab.
private struct SQLPreview: NSViewRepresentable {
    let sql: String
    let dialect: SQLDialect?
    let colors: EditorColors
    let font: NSFont
    let background: NSColor

    final class Coordinator {
        var sql: SQLEditing?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let sql = SQLEditing()
        let scroll = NSScrollView()
        sql.editor.fill(scroll, isToRead: true)
        sql.editor.isEditable = false
        sql.editor.textContainerInset = NSSize(width: 8, height: 8)
        context.coordinator.sql = sql
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let sql = context.coordinator.sql else { return }
        let view = sql.editor
        if view.string != self.sql { view.string = self.sql }
        view.look = .init(font: font, text: colors.text, colors: colors)
        view.backgroundColor = background
        scroll.backgroundColor = background
        if sql.dialect != dialect { sql.dialect = dialect }
    }
}

/// The server's collations, down to those with what is typed in their name:
/// there can be hundreds. One not in the list can be typed. The list opens
/// only when asked to: an open one holds the main thread until it closes.
/// It serves for what else a server lists by name, such as its engines.
struct CollationPicker: NSViewRepresentable {
    @Binding var name: String
    let names: [String]
    var label = "Collation"
    var placeholder = "Default"
    /// A name was picked, or the field was left or Return pressed in it.
    var onCommit: () -> Void = {}
    /// Escape was pressed: puts back the name to show. Without it, Escape does what it does in any field.
    var onCancel: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSComboBox {
        let box = NSComboBox()
        box.usesDataSource = true
        box.dataSource = context.coordinator
        box.delegate = context.coordinator
        box.placeholderString = placeholder
        box.numberOfVisibleItems = 12
        box.completes = false
        box.setAccessibilityLabel(label)
        return box
    }

    func updateNSView(_ box: NSComboBox, context: Context) {
        let coordinator = context.coordinator
        let isNew = coordinator.picker.names != names
        coordinator.picker = self
        if isNew { coordinator.show(names, in: box) }
        if box.currentEditor() == nil, box.stringValue != name { box.stringValue = name }
    }

    @MainActor
    final class Coordinator: NSObject, NSComboBoxDataSource, NSComboBoxDelegate {
        var picker: CollationPicker
        private(set) var shown: [String]
        /// Something was typed since the list was last picked from or left.
        private var isTyping = false

        init(_ picker: CollationPicker) {
            self.picker = picker
            shown = picker.names
        }

        func show(_ names: [String], in box: NSComboBox) {
            shown = names
            box.reloadData()
        }

        func numberOfItems(in box: NSComboBox) -> Int { shown.count }
        func comboBox(_ box: NSComboBox, objectValueForItemAt index: Int) -> Any? {
            shown.indices.contains(index) ? shown[index] : nil
        }

        func comboBoxWillPopUp(_ notification: Notification) {
            guard !isTyping, let box = notification.object as? NSComboBox else { return }
            show(picker.names, in: box)
        }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let box = notification.object as? NSComboBox, shown.indices.contains(box.indexOfSelectedItem) else { return }
            picker.name = shown[box.indexOfSelectedItem]
            isTyping = false
            picker.onCommit()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            isTyping = false
            picker.onCommit()
            // Committing may have tidied it.
            if let box = notification.object as? NSComboBox, box.stringValue != picker.name { box.stringValue = picker.name }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation), let onCancel = picker.onCancel else { return false }
            onCancel()
            control.stringValue = picker.name
            control.window?.makeFirstResponder(nil)
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let box = notification.object as? NSComboBox else { return }
            let text = box.stringValue
            show(text.isEmpty ? picker.names : picker.names.filter { $0.localizedCaseInsensitiveContains(text) }, in: box)
            picker.name = text
            isTyping = true
        }
    }
}
