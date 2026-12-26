import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the Workspaces panel shows and what it asks for. The window
/// controller fills it from the layout and does the work.
@MainActor
@Observable
final class WorkspacesPanelModel {
    struct TabRow: Identifiable, Equatable {
        let id: TabID
        var title: String
        var kind: TabBarItem.Kind
        var attention: Attention?
        /// How a command ended in the tab while it was out of view.
        var command: CommandOutcome?
        /// The tab its workspace shows.
        var isSelected: Bool
    }

    struct Item: Identifiable, Equatable {
        let id: WorkspaceID
        var title: String
        var color: WorkspaceColor?
        var symbol: String?
        var isCollapsed = false
        var tabs: [TabRow] = []
        /// The programs its shells run, by name, each once.
        var programs: [String] = []
        /// The hosts its shells' `ssh` connects to, each once.
        var hosts: [String] = []
        var working = 0
        var blocked = 0
        var done = 0
        /// How an agent in one of its panes calls for the user, the most
        /// urgent if several do.
        var attention: Attention?
        /// The chord that shows it, as the menus write it.
        var shortcut: String?
    }

    var items: [Item] = []
    var selected: WorkspaceID?
    /// The workspace whose title is being typed, if any.
    var editing: WorkspaceID?
    var font = NSFont.systemFont(ofSize: 13)
    /// The workspace a dragged tab would go to, from the tab bar or the panel.
    var dropTarget: WorkspaceID?
    /// A drag inside the panel: a workspace being moved, or one of the tabs.
    var drag: PanelDrag?

    /// Each workspace's part of the panel, header and tabs, in the panel's
    /// own coordinates (top left origin), as last laid out.
    @ObservationIgnored var sectionFrames: [WorkspaceID: CGRect] = [:]

    @ObservationIgnored var onSelect: (WorkspaceID) -> Void = { _ in }
    @ObservationIgnored var onSelectTab: (TabID) -> Void = { _ in }
    @ObservationIgnored var onRename: (WorkspaceID, String) -> Void = { _, _ in }
    @ObservationIgnored var onClose: (WorkspaceID) -> Void = { _ in }
    @ObservationIgnored var onNew: () -> Void = {}
    @ObservationIgnored var onMoveTab: (TabID, WorkspaceID) -> Void = { _, _ in }
    @ObservationIgnored var onMoveWorkspace: (WorkspaceID, Int) -> Void = { _, _ in }
    @ObservationIgnored var onSetColor: (WorkspaceID, WorkspaceColor?) -> Void = { _, _ in }
    @ObservationIgnored var onSetSymbol: (WorkspaceID, String?) -> Void = { _, _ in }
    @ObservationIgnored var onSetCollapsed: (WorkspaceID, Bool) -> Void = { _, _ in }
    /// Called by the header's button that puts the panel away.
    @ObservationIgnored var onHide: () -> Void = {}
    /// Called when a title field lets go of the keyboard.
    @ObservationIgnored var onEndEditing: () -> Void = {}

    func finishEditing(_ id: WorkspaceID, title: String?) {
        guard editing == id else { return }
        editing = nil
        if let title { onRename(id, title) }
        onEndEditing()
    }

    /// The workspace whose part of the panel holds a point.
    func workspace(at point: CGPoint) -> WorkspaceID? {
        items.first { sectionFrames[$0.id]?.contains(point) == true }?.id
    }

    /// Where a workspace dragged to height `y` would land: its index once
    /// taken out of the list.
    func insertionIndex(forWorkspaceAt y: CGFloat, moving id: WorkspaceID) -> Int {
        items.filter { $0.id != id }.filter { (sectionFrames[$0.id]?.midY ?? .infinity) < y }.count
    }

    /// The icons offered for a workspace, by what they suggest. The names are
    /// what a layout file holds: those of the SF Symbols the app drew before it
    /// had its own icons, kept so that files need no change either way.
    static let symbols: [(name: String, title: String, icon: Icon)] = [
        ("terminal.fill", "Terminal", .terminalFilled), ("hammer.fill", "Hammer", .hammer),
        ("wrench.and.screwdriver.fill", "Tools", .tools), ("server.rack", "Server", .server),
        ("cylinder.split.1x2.fill", "Database", .databaseFilled), ("globe", "Globe", .globe),
        ("doc.text.fill", "Document", .document), ("flask.fill", "Flask", .flask), ("ant.fill", "Bug", .bug),
        ("bolt.fill", "Bolt", .flash), ("leaf.fill", "Leaf", .leaf), ("flame.fill", "Flame", .fire),
        ("star.fill", "Star", .star), ("book.fill", "Book", .book), ("cloud.fill", "Cloud", .cloud),
        ("cpu.fill", "Chip", .chip), ("lock.fill", "Lock", .lockFilled), ("chart.bar.fill", "Chart", .chart),
    ]

    /// The icon a layout file's name stands for, if it is one of those offered.
    static func icon(named name: String?) -> Icon? {
        symbols.first { $0.name == name }?.icon
    }
}

/// What is being dragged inside the panel, and where the pointer is.
struct PanelDrag: Equatable {
    enum Subject: Equatable {
        case workspace(WorkspaceID)
        case tab(TabID, title: String, from: WorkspaceID)
    }

    var subject: Subject
    var location: CGPoint
}

extension WorkspaceColor {
    var nsColor: NSColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .teal: .systemTeal
        case .blue: .systemBlue
        case .indigo: .systemIndigo
        case .purple: .systemPurple
        case .pink: .systemPink
        case .gray: .systemGray
        }
    }
}

private let panelSpace = "workspacesPanel"

private struct SectionFramesKey: PreferenceKey {
    static let defaultValue: [WorkspaceID: CGRect] = [:]
    static func reduce(value: inout [WorkspaceID: CGRect], nextValue: () -> [WorkspaceID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// The list of a window's workspaces, each with its tabs under it. A click
/// shows a workspace or a tab, a click on the workspace shown folds or
/// unfolds its tabs, a double click renames a workspace, and a
/// drag moves a workspace in the list or a tab to another workspace.
struct WorkspacesPanelView: View {
    let model: WorkspacesPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: WorkspacesPanelModel) -> PanelHostingView<WorkspacesPanelView> {
        let view = PanelHostingView(rootView: WorkspacesPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Workspaces")
                    .font(Font(model.font as CTFont).weight(.semibold))
                    .foregroundStyle(Color.part(.text))
                Spacer()
                PanelHeaderButton(icon: .add, help: "New Workspace", action: model.onNew)
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            ScrollView {
                VStack(spacing: 4) {
                    ForEach(model.items) { item in
                        WorkspaceSection(model: model, item: item)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .topLeading) { DragOverlay(model: model) }
        .coordinateSpace(name: panelSpace)
        .onPreferenceChange(SectionFramesKey.self) { [model] frames in
            MainActor.assumeIsolated { model.sectionFrames = frames }
        }
        .ignoresSafeArea()
    }
}

/// What follows the pointer during a drag in the panel: the tab's title,
/// or the line where a workspace would land.
private struct DragOverlay: View {
    let model: WorkspacesPanelModel

    var body: some View {
        if let drag = model.drag {
            switch drag.subject {
            case .tab(_, let title, _):
                Text(title)
                    .font(Font(model.font as CTFont))
                    .lineLimit(1)
                    .frame(maxWidth: 200)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.part(.rowHover), in: RoundedRectangle(cornerRadius: 6))
                    .shadow(radius: 4, y: 2)
                    .foregroundStyle(Color.part(.text))
                    .offset(x: drag.location.x + 8, y: drag.location.y - 12)
                    .allowsHitTesting(false)
            case .workspace(let id):
                if let y = insertionLine(for: id, at: drag.location.y) {
                    Capsule()
                        .fill(Color.part(.accent))
                        .frame(height: 2)
                        .padding(.horizontal, 10)
                        .offset(y: y - 1)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    /// The height of the gap a workspace dragged to `y` would go into.
    private func insertionLine(for id: WorkspaceID, at y: CGFloat) -> CGFloat? {
        let others = model.items.filter { $0.id != id }.compactMap { model.sectionFrames[$0.id] }
        guard !others.isEmpty else { return nil }
        let index = model.insertionIndex(forWorkspaceAt: y, moving: id)
        return index < others.count ? others[index].minY - 2 : others[others.count - 1].maxY + 2
    }
}

/// One workspace: its header row and, unless folded, its tabs.
private struct WorkspaceSection: View {
    let model: WorkspacesPanelModel
    let item: WorkspacesPanelModel.Item

    private var isDropTarget: Bool { model.dropTarget == item.id }
    private var isBeingMoved: Bool { model.drag?.subject == .workspace(item.id) }

    var body: some View {
        VStack(spacing: 1) {
            WorkspaceHeader(model: model, item: item)
            if !item.isCollapsed {
                ForEach(item.tabs) { tab in
                    TabRowView(model: model, workspace: item, tab: tab)
                }
            }
        }
        .padding(2)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.part(.accent).opacity(isDropTarget ? 0.12 : 0))
                .strokeBorder(Color.part(.accent), lineWidth: isDropTarget ? 2 : 0)
        }
        .opacity(isBeingMoved ? 0.45 : 1)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: SectionFramesKey.self, value: [item.id: geometry.frame(in: .named(panelSpace))])
            }
        }
        .animation(.easeOut(duration: 0.12), value: isDropTarget)
    }
}

/// The tile beside a workspace's title: its symbol on its color, or, with
/// no symbol chosen, its mark: the number of a "Workspace N", else the
/// title's first letter.
struct WorkspaceTile: View {
    let color: WorkspaceColor?
    let symbol: String?
    var title = ""
    /// Shown in the symbol's place, for what is no workspace.
    var icon: Icon?
    var size: CGFloat = 24

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(color.map { Color(nsColor: $0.nsColor).gradient } ?? Color.part(.faintText).gradient)
            .frame(width: size, height: size)
            .overlay {
                if let icon = icon ?? WorkspacesPanelModel.icon(named: symbol) {
                    IconView(icon, size: (size * 0.64).rounded())
                        .foregroundStyle(.white)
                } else {
                    Text(Self.mark(of: title))
                        .font(.system(size: size * 0.52, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.6)
                }
            }
    }

    nonisolated static func mark(of title: String) -> String {
        let words = title.split(separator: " ")
        if words.count == 2, words[0] == "Workspace", let number = Int(words[1]) { return String(number) }
        return title.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() } ?? "•"
    }
}

private struct WorkspaceHeader: View {
    let model: WorkspacesPanelModel
    let item: WorkspacesPanelModel.Item
    @State private var isHovered = false
    @State private var draft = ""
    /// When a click last folded or unfolded the tabs.
    @State private var foldedAt: Date?
    @State private var pendingFold: Task<Void, Never>?
    @FocusState private var fieldHasFocus: Bool

    private var isSelected: Bool { model.selected == item.id }

    /// A click shows the workspace, at once; on the one shown it folds or
    /// unfolds its tabs after a short wait, so that the first click of a
    /// double click, which renames it, does not fold them. A slow double
    /// click, past the wait, takes back the fold.
    private func click() {
        guard !isEditing else { return }
        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
            if pendingFold != nil {
                pendingFold?.cancel()
                pendingFold = nil
            } else if let foldedAt, Date().timeIntervalSince(foldedAt) <= NSEvent.doubleClickInterval {
                model.onSetCollapsed(item.id, !item.isCollapsed)
            }
            foldedAt = nil
            model.editing = item.id
            return
        }
        guard isSelected, !item.tabs.isEmpty else {
            foldedAt = nil
            model.onSelect(item.id)
            return
        }
        pendingFold?.cancel()
        let id = item.id
        let collapsed = item.isCollapsed
        pendingFold = Task { @MainActor in
            try? await Task.sleep(for: .seconds(min(Self.foldWait, NSEvent.doubleClickInterval)))
            guard !Task.isCancelled else { return }
            pendingFold = nil
            model.onSetCollapsed(id, !collapsed)
            foldedAt = Date()
        }
    }

    /// How long a click on the shown workspace waits for a second one.
    private static let foldWait: TimeInterval = 0.25

    private var isEditing: Bool { model.editing == item.id }
    private var tint: Color { item.color.map { Color(nsColor: $0.nsColor) } ?? Color.part(.accent) }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                model.onSetCollapsed(item.id, !item.isCollapsed)
            } label: {
                IconView(.chevronRight, size: 12)
                    .rotationEffect(.degrees(item.isCollapsed ? 0 : 90))
                    .foregroundStyle(Color.part(.faintText))
                    .frame(width: 10, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(item.tabs.isEmpty ? 0 : 1)
            .help(item.isCollapsed ? "Show Tabs" : "Hide Tabs")

            WorkspaceTile(color: item.color, symbol: item.symbol, title: item.title)

            VStack(alignment: .leading, spacing: 1) {
                if isEditing {
                    TextField("Title", text: $draft)
                        .textFieldStyle(.plain)
                        .focused($fieldHasFocus)
                        .onSubmit { model.finishEditing(item.id, title: draft) }
                        .onExitCommand { model.finishEditing(item.id, title: nil) }
                        .onAppear {
                            draft = item.title
                            fieldHasFocus = true
                        }
                        .onChange(of: fieldHasFocus) { _, focused in
                            if !focused { model.finishEditing(item.id, title: draft) }
                        }
                } else {
                    Text(item.title)
                        .fontWeight(isSelected ? .semibold : .regular)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Summary(model: model, item: item)
            }

            Spacer(minLength: 2)
            if let attention = item.attention {
                Circle()
                    .fill(Color(nsColor: attention.color))
                    .frame(width: 7, height: 7)
                    .help("An agent here needs you")
            }
            if let shortcut = item.shortcut {
                Text(shortcut)
                    .font(.system(size: max(model.font.pointSize - 2, 9)).monospacedDigit())
                    .foregroundStyle(Color.part(isHovered || isSelected ? .secondaryText : .faintText))
                    .help("Show this workspace")
            }
        }
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color.part(.text))
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(
                    isSelected
                        ? tint.opacity(0.14)
                        : (isHovered ? Color.part(.rowHover) : Color.clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { click() }
        .gesture(moving, including: isEditing ? .subviews : .all)
        .contextMenu { WorkspaceMenu(model: model, item: item) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// Dragging the header moves the workspace up or down the list.
    private var moving: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(panelSpace))
            .onChanged { value in
                model.drag = PanelDrag(subject: .workspace(item.id), location: value.location)
            }
            .onEnded { value in
                model.drag = nil
                let index = model.insertionIndex(forWorkspaceAt: value.location.y, moving: item.id)
                if index != model.items.firstIndex(where: { $0.id == item.id }) {
                    model.onMoveWorkspace(item.id, index)
                }
            }
    }
}

/// The line under a workspace's title: how many tabs, where they work and
/// what its agents are doing.
/// What goes on in a workspace, under its title: Claude asking, working or
/// done, and the programs its shells run. With nothing going on, it says so.
struct Summary: View {
    let model: WorkspacesPanelModel
    let item: WorkspacesPanelModel.Item

    var body: some View {
        Text(Self.activity(of: item))
            .lineLimit(1)
            .truncationMode(.tail)
            .font(.system(size: max(model.font.pointSize - 2, 9)))
            .foregroundStyle(Color.part(.faintText))
    }

    static let quiet = [
        "Nothing happening here", "All quiet", "Crickets", "Taking a breather", "Idle hands", "Quiet as a mouse",
        "Tumbleweeds", "Waiting for orders",
    ]

    /// The workspace's activity, the most pressing first, each in the color
    /// its tab's badge has.
    static func activity(of item: WorkspacesPanelModel.Item) -> AttributedString {
        func claude(_ count: Int, _ one: String, _ many: String) -> String {
            count == 1 ? "Claude \(one)" : "\(count) Claudes \(many)"
        }
        var parts: [(String, Color?)] = []
        if item.blocked > 0 {
            parts.append((claude(item.blocked, "needs you", "need you"), Color(nsColor: Attention.blocked.color)))
        }
        if item.working > 0 { parts.append((claude(item.working, "working", "working"), Color.part(.working))) }
        if item.done > 0 {
            parts.append((claude(item.done, "finished", "finished"), Color(nsColor: Attention.unread.color)))
        }
        if !item.programs.isEmpty {
            let shown = item.programs.prefix(3).joined(separator: ", ")
            let more = item.programs.count > 3 ? " +\(item.programs.count - 3)" : ""
            parts.append(("running \(shown)\(more)", nil))
        }
        if !item.hosts.isEmpty {
            let shown = item.hosts.prefix(3).joined(separator: ", ")
            let more = item.hosts.count > 3 ? " +\(item.hosts.count - 3)" : ""
            parts.append(("ssh \(shown)\(more)", nil))
        }
        guard !parts.isEmpty else {
            // One line per workspace, the same each time.
            let seed = item.id.rawValue.uuidString.utf8.reduce(0) { $0 &+ Int($1) }
            return AttributedString(quiet[seed % quiet.count])
        }
        var line = AttributedString()
        for (index, (text, color)) in parts.enumerated() {
            if index > 0 { line += AttributedString(" · ") }
            var part = AttributedString(text)
            if let color { part.foregroundColor = color }
            line += part
        }
        return line
    }
}

private struct WorkspaceMenu: View {
    let model: WorkspacesPanelModel
    let item: WorkspacesPanelModel.Item

    var body: some View {
        Button("Rename") { model.editing = item.id }
        Picker(
            "Color",
            selection: Binding(get: { item.color }, set: { model.onSetColor(item.id, $0) })
        ) {
            Text("None").tag(WorkspaceColor?.none)
            ForEach(WorkspaceColor.allCases, id: \.self) { color in
                Text(color.title).tag(Optional(color))
            }
        }
        Picker(
            "Icon",
            selection: Binding(get: { item.symbol }, set: { model.onSetSymbol(item.id, $0) })
        ) {
            menuLabel("Letter", .letter).tag(String?.none)
            ForEach(WorkspacesPanelModel.symbols, id: \.name) { symbol in
                menuLabel(symbol.title, symbol.icon).tag(Optional(symbol.name))
            }
        }
        Divider()
        Button("Close Workspace") { model.onClose(item.id) }
    }

    /// A menu takes a plain image, and drops a view that wraps one.
    private func menuLabel(_ title: String, _ icon: Icon) -> some View {
        Label { Text(title) } icon: { Image(nsImage: icon.image()) }
    }
}

private struct TabRowView: View {
    let model: WorkspacesPanelModel
    let workspace: WorkspacesPanelModel.Item
    let tab: WorkspacesPanelModel.TabRow
    @State private var isHovered = false

    /// The tab on show in the window.
    private var isShown: Bool { tab.isSelected && model.selected == workspace.id }
    private var tint: Color { workspace.color.map { Color(nsColor: $0.nsColor) } ?? Color.part(.accent) }
    private var isBeingMoved: Bool {
        if case .tab(tab.id, _, _) = model.drag?.subject { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: tab.kind.image(size: 14))
                .foregroundStyle(tab.kind == .agent ? Color.orange : Color.part(.secondaryText))
                .help(tab.kind.title)
            Text(tab.title)
                .lineLimit(1)
                // A path's end says most.
                .truncationMode(tab.kind == .terminal ? .head : .tail)
            Spacer(minLength: 2)
            if let dot = tab.attention?.color ?? tab.command?.color {
                Circle()
                    .fill(Color(nsColor: dot))
                    .frame(width: 6, height: 6)
            }
        }
        .font(.system(size: max(model.font.pointSize - 1, 9)))
        .fontWeight(isShown ? .medium : .regular)
        .foregroundStyle(Color.part(isShown ? .text : .secondaryText))
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        // The tab on show is a pill in its workspace's color, set in from
        // the edge so it reads as under the workspace, not beside it.
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isShown ? tint.opacity(0.28) : isHovered ? Color.part(.rowHover) : Color.clear)
        )
        .padding(.leading, 18)
        .padding(.trailing, 2)
        // The line that ties a workspace's tabs to it, under its arrow.
        .background(alignment: .leading) {
            Rectangle().fill(Color.part(.separator)).frame(width: 1).padding(.vertical, -1).padding(.leading, 8.5)
        }
        .opacity(isBeingMoved ? 0.45 : 1)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { model.onSelectTab(tab.id) }
        .gesture(moving)
        .contextMenu {
            Menu("Move to Workspace") {
                ForEach(model.items.filter { $0.id != workspace.id }) { other in
                    Button(other.title) { model.onMoveTab(tab.id, other.id) }
                }
            }
            .disabled(model.items.count < 2)
        }
        .help(tab.title)
    }

    /// Dragging a tab onto another workspace moves it there.
    private var moving: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(panelSpace))
            .onChanged { value in
                model.drag = PanelDrag(
                    subject: .tab(tab.id, title: tab.title, from: workspace.id), location: value.location)
                let over = model.workspace(at: value.location)
                model.dropTarget = over == workspace.id ? nil : over
            }
            .onEnded { value in
                model.drag = nil
                model.dropTarget = nil
                if let target = model.workspace(at: value.location), target != workspace.id {
                    model.onMoveTab(tab.id, target)
                }
            }
    }
}
