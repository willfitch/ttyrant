import AppKit
import Observation
import SwiftUI
import TTYrantKit

@MainActor
@Observable
final class MacrosPanelModel {
    let store: MacroStore
    var font = NSFont.systemFont(ofSize: 13)
    /// The macro last clicked.
    var selected: String?
    /// The types whose macros are folded away.
    private(set) var folded: Set<Macro.Kind> = []
    @ObservationIgnored var onHide: () -> Void = {}
    @ObservationIgnored var onNew: () -> Void = {}
    @ObservationIgnored var onRun: (String) -> Void = { _ in }
    @ObservationIgnored var onEdit: (String) -> Void = { _ in }
    @ObservationIgnored var onDuplicate: (String) -> Void = { _ in }
    @ObservationIgnored var onDelete: (String) -> Void = { _ in }

    @ObservationIgnored var onTakeKeyboard: () -> Void = {}

    init(store: MacroStore) { self.store = store }

    /// As they are listed: by type, then by name. Not those folded away.
    var listed: [Macro] {
        let sorted = store.saved.sorted
        return Macro.Kind.allCases.filter { !folded.contains($0) }.flatMap { kind in sorted.filter { $0.kind == kind } }
    }

    func fold(_ kind: Macro.Kind) {
        if folded.remove(kind) == nil { folded.insert(kind) }
        // The keys must not act on a macro that cannot be seen.
        if let selected, store.saved[selected].map({ folded.contains($0.kind) }) ?? true { self.selected = nil }
    }

    /// Selects the macro above or below, stopping at the ends.
    func move(by offset: Int) {
        let listed = listed
        guard !listed.isEmpty else { return }
        guard let at = listed.firstIndex(where: { $0.id == selected }) else {
            selected = (offset > 0 ? listed.first : listed.last)?.id
            return
        }
        selected = listed[min(max(at + offset, 0), listed.count - 1)].id
    }

    /// Runs the selected macro. False when there is none.
    func runSelected() -> Bool {
        guard let selected, store.saved[selected] != nil else { return false }
        onRun(selected)
        return true
    }

    func editSelected() -> Bool {
        guard let selected, store.saved[selected] != nil else { return false }
        onEdit(selected)
        return true
    }

    /// Asks to delete the selected macro, and goes on to the next when it is gone.
    func deleteSelected() -> Bool {
        let listed = listed
        guard let at = listed.firstIndex(where: { $0.id == selected }) else { return false }
        onDelete(listed[at].id)
        guard store.saved[listed[at].id] == nil else { return true }
        selected = (at + 1 < listed.count ? listed[at + 1] : at > 0 ? listed[at - 1] : nil)?.id
        return true
    }
}

/// The Macros panel's view in AppKit, which takes its keys.
final class MacrosPanelHostingView: PanelHostingView<MacrosPanelView> {
    private let model: MacrosPanelModel

    init(model: MacrosPanelModel) {
        self.model = model
        super.init(rootView: MacrosPanelView(model: model))
        onStep = { [weak model] in model?.move(by: $0) }
    }

    @available(*, unavailable)
    required init(rootView: MacrosPanelView) { fatalError("init(rootView:) is not used") }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var acceptsFirstResponder: Bool { true }

    /// Command-E, Command-Return and Command-Delete edit, run and delete the
    /// selected macro. The menu has other uses for them, and would take them first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if window?.firstResponder === self, flags == .command {
            // By the letter, wherever the keyboard layout has it.
            if event.charactersIgnoringModifiers?.lowercased() == "e", model.editSelected() { return true }
            if [36, 76].contains(event.keyCode), model.runSelected() { return true }
            if [51, 117].contains(event.keyCode), model.deleteSelected() { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func handle(_ event: NSEvent) -> Bool {
        let isPlain = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if isPlain, [36, 76].contains(event.keyCode), model.runSelected() { return true }
        return super.handle(event)
    }
}

/// The saved macros, by type. A double click runs one.
struct MacrosPanelView: View {
    let model: MacrosPanelModel

    static func hosted(_ model: MacrosPanelModel) -> MacrosPanelHostingView {
        let view = MacrosPanelHostingView(model: model)
        view.sizingOptions = []
        model.onTakeKeyboard = { [weak view] in view?.takeKeyboard() }
        return view
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Macros")
                    .font(Font(model.font as CTFont).weight(.semibold))
                    .foregroundStyle(Color.part(.text))
                Spacer()
                PanelHeaderButton(icon: .add, help: "New Macro", action: model.onNew)
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if model.store.saved.macros.isEmpty {
                VStack(spacing: 10) {
                    Text("No saved macros")
                        .foregroundStyle(Color.part(.secondaryText))
                    Button("New Macro…", action: model.onNew)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(Macro.Kind.allCases, id: \.self) { kind in
                                let macros = model.store.saved.sorted.filter { $0.kind == kind }
                                if !macros.isEmpty { MacroGroup(model: model, kind: kind, macros: macros) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: model.selected) { if let id = model.selected { proxy.scrollTo(id) } }
                }
            }
        }
        .font(Font(model.font as CTFont))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }
}

/// The macros of one type under its header, as the Workspaces panel shows a workspace and its tabs.
private struct MacroGroup: View {
    let model: MacrosPanelModel
    let kind: Macro.Kind
    let macros: [Macro]

    var body: some View {
        VStack(spacing: 1) {
            MacroGroupHeader(model: model, kind: kind, count: macros.count)
            if !model.folded.contains(kind) {
                ForEach(macros) { MacroRow(model: model, macro: $0) }
            }
        }
        .padding(2)
    }
}

extension Macro.Kind {
    fileprivate var color: WorkspaceColor { self == .command ? .blue : .green }
    fileprivate var icon: Icon { self == .command ? .terminal : .database }
}

/// A click folds or unfolds what is under it.
private struct MacroGroupHeader: View {
    let model: MacrosPanelModel
    let kind: Macro.Kind
    let count: Int
    @State private var isHovered = false
    private var isFolded: Bool { model.folded.contains(kind) }

    var body: some View {
        HStack(spacing: 8) {
            IconView(.chevronRight, size: 12)
                .rotationEffect(.degrees(isFolded ? 0 : 90))
                .foregroundStyle(Color.part(.faintText))
                .frame(width: 10, height: 20)
            WorkspaceTile(color: kind.color, symbol: nil, icon: kind.icon)
            VStack(alignment: .leading, spacing: 1) {
                Text(kind == .command ? "CLI Commands" : "Queries").lineLimit(1).truncationMode(.tail)
                Text("\(count) \(count == 1 ? "macro" : "macros")")
                    .font(.system(size: max(model.font.pointSize - 2, 9)))
                    .foregroundStyle(Color.part(.faintText))
            }
            Spacer(minLength: 2)
        }
        .foregroundStyle(Color.part(.text))
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill((isHovered ? Color.part(.rowHover) : Color.clear)))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { model.fold(kind) }
        .help(isFolded ? "Show Macros" : "Hide Macros")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits([.isHeader, .isButton])
        .accessibilityAction { model.fold(kind) }
    }
}

private struct MacroRow: View {
    let model: MacrosPanelModel
    let macro: Macro
    @State private var isHovered = false
    private var isSelected: Bool { model.selected == macro.id }

    var body: some View {
        HStack(spacing: 6) {
            IconView(macro.kind.icon, size: 14).foregroundStyle(Color.part(.secondaryText))
            Text(macro.name).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 2)
        }
        .font(.system(size: max(model.font.pointSize - 1, 9)))
        .fontWeight(isSelected ? .medium : .regular)
        .foregroundStyle(Color.part(isSelected ? .text : .secondaryText))
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                isSelected ? Color(nsColor: macro.kind.color.nsColor).opacity(0.28) : isHovered ? Color.part(.rowHover) : Color.clear))
        .padding(.leading, 18)
        .padding(.trailing, 2)
        // The line that ties the macros to their type, under its arrow.
        .background(alignment: .leading) {
            Rectangle().fill(Color.part(.separator)).frame(width: 1).padding(.vertical, -1).padding(.leading, 8.5)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) { model.onRun(macro.id) }
        // At once, without waiting for a second click.
        .simultaneousGesture(TapGesture().onEnded {
            model.selected = macro.id
            // Not on the second: what it opened may have the keyboard by then.
            let event = NSApplication.shared.currentEvent
            let isSecond = event.map { [.leftMouseDown, .leftMouseUp].contains($0.type) && $0.clickCount > 1 } ?? false
            if !isSecond { model.onTakeKeyboard() }
        })
        .contextMenu {
            Button("Run…") { model.onRun(macro.id) }
            Button("Edit") { model.onEdit(macro.id) }
            Button("Duplicate") { model.onDuplicate(macro.id) }
            Divider()
            Button("Delete…") { model.onDelete(macro.id) }
        }
        .help(macro.text)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.onRun(macro.id) }
    }
}
