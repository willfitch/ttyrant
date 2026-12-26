import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the Agents panel shows: the app's agents, and which one is in the
/// pane this window has the keyboard in.
@MainActor
@Observable
final class AgentsPanelModel {
    let store: AgentStore
    /// The id of this window's active pane.
    var activePane: String? {
        didSet {
            if oldValue != activePane, let oldValue, store.roster[oldValue] != nil { lastAgentPane = oldValue }
            guard activePane != foundPane else { return }
            found = nil
            foundPane = nil
        }
    }
    /// The pane of the agent the user was on last, for a step from a pane with none.
    @ObservationIgnored private var lastAgentPane: String?
    /// The panes of the tab on show, the active one with them.
    var tabPanes: [String] = []
    /// The pane of the agent that the active pane is about, when it is a review or a subagent's tab.
    var subjectPane: String?
    /// The turn the search led to, unfolded in the detail with the words
    /// marked, until another pane is active.
    private(set) var found: FoundTurn?
    /// The pane of the turn the search led to, until another is active: kept
    /// when the turn is folded again, so that its cards stay where they are.
    private(set) var foundPane: String?
    /// Goes up each time, so the same turn is scrolled to again.
    private(set) var foundCount = 0

    func show(_ turn: FoundTurn) {
        awaited = nil
        found = turn
        foundPane = turn.pane
        foundCount += 1
    }

    /// The turn the search found in a past session, and the pane that is to
    /// have it once Claude has started there and its saved turns are read.
    @ObservationIgnored private var awaited: (turn: PastTurn, pane: String)?

    func wait(for turn: PastTurn, in pane: String) { awaited = (turn, pane) }

    /// The awaited turn, once, when its pane has it. Nil too when the user
    /// has gone to another pane by then: they are left there.
    func takeAwaited() -> FoundTurn? {
        guard let (past, pane) = awaited,
            let turn = store.roster[pane]?.turns.first(where: { $0.sessionID == past.session && $0.started == past.started })
        else { return nil }
        awaited = nil
        return activePane == pane ? FoundTurn(pane: pane, turn: turn.id, query: past.query) : nil
    }

    func foldFound() { found = nil }

    var font = NSFont.systemFont(ofSize: 13)
    /// When an agent is marked as due a `/clear`.
    var clearMark = Appearance().agentClearMark
    /// Whether rows and the detail show a bar of usage toward that mark.
    var showsUsageBar = true
    var usageColors = Appearance.defaultAgentUsageColors
    /// How many lines of what an agent is doing its row shows.
    var activityLines = Appearance.defaultAgentActivityLines
    /// Whether a row says how many of its turns are left to review.
    var showsReviewCount = true
    /// The agent the detail stays on, whichever pane is active, until it
    /// is unpinned.
    private(set) var pinnedPane: String?
    /// Whether the detail is on show, for its button in the header.
    var showsDetail = false

    /// The agent the detail is about: the one of the tab on show, unless another is pinned or
    /// was searched for. Nil when the tab has none, rather than one of another tab.
    var detailed: Agent? {
        let roster = store.roster
        let panes = [found?.pane, pinnedPane, subjectPane, activePane].compactMap { $0 } + tabPanes
        return panes.lazy.compactMap { roster[$0] }.first
    }

    /// The agent a step through the list goes to. From a pane with no agent,
    /// such as a query's, that is the one the user was on last.
    func neighbor(offset: Int) -> Agent? {
        let roster = store.roster
        if activePane.flatMap({ roster[$0] }) == nil, let last = lastAgentPane.flatMap({ roster[$0] }) { return last }
        return roster.neighbor(of: activePane, offset: offset)
    }

    /// Whether Claude runs in the tab on show and does not report.
    var isTabSilent: Bool { store.silentPanes.contains(where: isInTab) }

    /// A pane of another tab where Claude runs and does not report.
    var silentPaneElsewhere: String? { store.silentPanes.first { !isInTab($0) } }

    private func isInTab(_ pane: String) -> Bool { pane == activePane || tabPanes.contains(pane) }

    /// Whether the detail is pinned to an agent that is still there.
    var isPinned: Bool { pinnedPane.flatMap { store.roster[$0] } != nil }

    /// Pins the detail to the agent it shows, or unpins it.
    func togglePin() {
        pinnedPane = isPinned ? nil : detailed?.paneID
    }

    /// The bar of an agent's context, empty until its usage is known; nil
    /// when the bar or the mark is off.
    func meter(_ agent: Agent) -> ContextMeter? {
        guard showsUsageBar, let gauge = clearMark.gauge(agent) ?? clearMark.emptyGauge(agent) else { return nil }
        let progress = clearMark.progress(agent) ?? 0
        return ContextMeter(
            gauge: gauge, threshold: clearMark.threshold,
            color: Color(nsColor: UsageColor.at(progress, in: usageColors)), compactions: agent.compactions,
            isCompactionDue: dueClear(agent)?.compactions != nil)
    }

    /// Why an agent is due a `/clear`, or nil when it is not.
    func dueClear(_ agent: Agent) -> ClearMark.Due? { clearMark.due(agent) }

    /// Called with an agent's pane, one of its turns, and the file clicked
    /// if any, to review the turn.
    @ObservationIgnored var onReview: (String, Int, String?) -> Void = { _, _, _ in }

    /// Called with an agent's pane and one of its subagents, to open it in a tab.
    @ObservationIgnored var onOpenSubagent: (String, String) -> Void = { _, _ in }
    @ObservationIgnored var onShowTicket: (AgentTicket) -> Void = { _ in }

    /// Called by the header's button that shows or hides the detail.
    @ObservationIgnored var onToggleDetail: () -> Void = {}

    /// Called with an agent's pane id when its row is clicked.
    @ObservationIgnored var onSelect: (String) -> Void = { _ in }
    /// Called by the header's button that puts the panel away.
    @ObservationIgnored var onHide: () -> Void = {}
    /// Called by the header's plus button.
    @ObservationIgnored var onNew: () -> Void = {}
    /// Called with where a tab is to go when an agent's row is dropped.
    @ObservationIgnored var onMove: (TabMove) -> Void = { _ in }
    /// Called by the header's button that clears finished turns.
    @ObservationIgnored var onClearFinished: () -> Void = {}

    /// What clearing finished turns would take: the active pane's agent's,
    /// or every agent's when that pane has none.
    var clearScopeHelp: String {
        activePane.flatMap { store.roster[$0] } == nil
            ? "Clear Finished Turns of All Sessions…" : "Clear Finished Turns of This Session…"
    }

    init(store: AgentStore) {
        self.store = store
    }

    // MARK: Workspaces and moving

    /// Whether the agents are listed under their workspaces.
    var groupsByWorkspace: Bool { store.groupsByWorkspace }

    func toggleGrouping() { store.groupsByWorkspace.toggle() }

    /// The agents by workspace, for the grouped list.
    var sections: [AgentSection] { store.roster.sections(in: store.groups) }

    /// The pane of the agent whose row is being dragged.
    private(set) var dragged: String?
    /// How far down the pointer has taken that row from where it was.
    private(set) var dragOffset: CGFloat = 0
    /// Where the drag in progress would land.
    private(set) var landing: Landing?

    /// Each row's frame by its agent's pane, and each workspace's part of the
    /// grouped list, in the panel's own coordinates (top left origin), as
    /// last laid out.
    @ObservationIgnored var rowFrames: [String: CGRect] = [:]
    @ObservationIgnored var sectionFrames: [WorkspaceID: CGRect] = [:]

    /// Where a dragged row's tab would go, and the height in the list of the
    /// gap between rows that it would go into.
    struct Landing: Equatable {
        var move: TabMove
        var line: CGFloat
    }

    /// Whether an agent's row goes with the drag: its own, and those of the
    /// agents that share its tab.
    func isMoving(_ pane: String) -> Bool {
        guard let dragged else { return false }
        return pane == dragged || store.groups.tabmates(of: dragged).contains(pane)
    }

    /// The row is at `location`, `offset` down from where the drag began.
    func drag(_ pane: String, to location: CGPoint, offset: CGFloat = 0) {
        if dragged != pane { dragged = pane }
        dragOffset = offset
        let landing = landing(of: pane, at: location.y)
        if self.landing != landing { self.landing = landing }
    }

    /// Ends the drag, moving the tab when the row was let go somewhere else.
    func drop(_ pane: String, at location: CGPoint) {
        let landing = landing(of: pane, at: location.y)
        dragged = nil
        dragOffset = 0
        self.landing = nil
        if let landing { onMove(landing.move) }
    }

    /// The space between two rows of the list.
    static let rowSpacing: CGFloat = 4

    /// How far down what is at height `midY` of the list is pushed to make
    /// room where the dragged rows would land: whatever lies between where
    /// they were and there closes up behind them.
    func shift(at midY: CGFloat) -> CGFloat {
        guard let landing, let dragged else { return 0 }
        let frames = store.groups.tabmates(of: dragged).compactMap { rowFrames[$0] }
        guard let top = frames.map(\.minY).min(), let bottom = frames.map(\.maxY).max() else { return 0 }
        let room = bottom - top + Self.rowSpacing
        let middle = (top + bottom) / 2
        if landing.line > bottom, midY > middle, midY < landing.line { return -room }
        if landing.line < top, midY < middle, midY > landing.line { return room }
        return 0
    }

    /// How far down an agent's row is drawn from its place in the list: with
    /// the pointer when it is dragged, out of the way when it is not.
    func offset(ofRow pane: String) -> CGFloat {
        if isMoving(pane) { return dragOffset }
        return rowFrames[pane].map { shift(at: $0.midY) } ?? 0
    }

    /// The same for a workspace's title, which is between its part of the
    /// list's top and its first row.
    func offset(ofTitle section: AgentSection) -> CGFloat {
        guard let id = section.group?.id, let frame = sectionFrames[id] else { return 0 }
        // A folded one is all title.
        if store.isFolded(id) { return shift(at: frame.midY) }
        guard let first = section.agents.first.flatMap({ rowFrames[$0.paneID] }) else { return 0 }
        return shift(at: (frame.minY + first.minY) / 2)
    }

    /// Where the tab of the agent in `pane` would go were its row let go at
    /// height `y`: beside the row above or below, in that row's workspace.
    /// Only rows of the same window count. Over a folded workspace it goes
    /// after the last of its tabs. Nil when the tab would stay where it is.
    func landing(of pane: String, at y: CGFloat) -> Landing? {
        let groups = store.groups
        guard let home = groups.group(holding: pane) else { return nil }
        let moving = Set(groups.tabmates(of: pane))
        var rows: [(pane: String, group: WorkspaceID, frame: CGRect)] = store.roster.agents.compactMap { agent in
            guard !moving.contains(agent.paneID), let frame = rowFrames[agent.paneID],
                let group = groups.group(holding: agent.paneID), group.window == home.window
            else { return nil }
            return (agent.paneID, group.id, frame)
        }
        if groupsByWorkspace {
            // The workspace the pointer is in, or the nearest one.
            let nearest = sectionFrames.min { distance(from: y, to: $0.value) < distance(from: y, to: $1.value) }
            guard let target = nearest?.key else { return nil }
            if target != home.id, store.isFolded(target) {
                guard let group = groups.first(where: { $0.id == target }), group.window == home.window,
                    let tab = home.tabs.first(where: { $0.panes.contains(pane) }), let frame = sectionFrames[target]
                else { return nil }
                return Landing(
                    move: TabMove(tab: tab.id, workspace: target, index: group.tabs.count), line: frame.maxY + 2)
            }
            rows.removeAll { $0.group != target }
        }
        let above = rows.last { $0.frame.midY < y }
        let below = rows.first { $0.frame.midY >= y }
        // Let go in the gap it came from.
        let own = moving.compactMap { rowFrames[$0]?.midY }
        let gap = (above?.frame.midY ?? -.infinity, below?.frame.midY ?? .infinity)
        let inOwnGap = own.allSatisfy { $0 > gap.0 && $0 < gap.1 }
        if inOwnGap, !groupsByWorkspace || rows.isEmpty || rows[0].group == home.id { return nil }
        let before: Bool
        switch (above, below) {
        case (nil, nil): return nil
        case (nil, _): before = true
        case (_, nil): before = false
        case (let above?, let below?):
            // Between two workspaces of the flat list: its own if that is one of them.
            before = above.group == below.group || (below.group == home.id && above.group != home.id)
        }
        guard let anchor = before ? below : above,
            let move = groups.move(ofTabHolding: pane, beside: anchor.pane, after: !before)
        else { return nil }
        // The gap is beside the whole tab: the rows of every agent in it.
        let beside = groups.tabmates(of: anchor.pane).compactMap { rowFrames[$0] }
        let line =
            before
            ? (beside.map(\.minY).min() ?? anchor.frame.minY) - 2 : (beside.map(\.maxY).max() ?? anchor.frame.maxY) + 2
        return Landing(move: move, line: line)
    }

    private func distance(from y: CGFloat, to frame: CGRect) -> CGFloat {
        max(frame.minY - y, y - frame.maxY, 0)
    }
}

/// Every Claude session in the app and what it is doing. A click goes to
/// its pane.
struct AgentsPanelView: View {
    let model: AgentsPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: AgentsPanelModel) -> PanelHostingView<AgentsPanelView> {
        let view = PanelHostingView(rootView: AgentsPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        let agents = model.store.roster.agents
        VStack(spacing: 0) {
            HStack {
                Text("Agents")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.ink(0.88))
                Spacer()
                PanelHeaderButton(
                    icon: .stack, help: model.groupsByWorkspace ? "Stop Grouping by Workspace" : "Group by Workspace",
                    isOn: model.groupsByWorkspace, action: model.toggleGrouping)
                PanelHeaderButton(icon: .add, help: "New Agent", action: model.onNew)
                PanelHeaderButton(icon: .delete, help: model.clearScopeHelp, action: model.onClearFinished)
                PanelHeaderButton(
                    icon: .panelRight, help: model.showsDetail ? "Hide Detail" : "Show Detail",
                    action: model.onToggleDetail)
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            let silent = model.store.silentPanes
            if !silent.isEmpty, !model.store.isSilenceDismissed {
                SilentClaudeNote(
                    count: silent.count, goToTab: model.silentPaneElsewhere.map { pane in { model.onSelect(pane) } },
                    dismiss: { model.store.dismissSilence() })
                    .font(font)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }

            if agents.isEmpty {
                Text(silent.isEmpty ? "No agents.\nRun claude in a pane." : "No agents.")
                    .font(font)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.ink(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: AgentsPanelModel.rowSpacing) {
                        if model.groupsByWorkspace {
                            let sections = model.sections
                            ForEach(sections) { section in
                                AgentSectionView(
                                    model: model, section: section, isFirst: section.id == sections.first?.id
                                ) {
                                    row($0)
                                }
                            }
                        } else {
                            ForEach(agents) { row($0) }
                        }
                    }
                    .font(font)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(name: agentsSpace)
        .onPreferenceChange(AgentRowFramesKey.self) { [model] frames in
            MainActor.assumeIsolated { model.rowFrames = frames }
        }
        .onPreferenceChange(AgentSectionFramesKey.self) { [model] frames in
            MainActor.assumeIsolated { model.sectionFrames = frames }
        }
    }

    /// An agent's row. Dragging it up or down the list moves its tab.
    private func row(_ agent: Agent) -> some View {
        let pane = agent.paneID
        return AgentPlacement(model: model, pane: pane) { content(agent) }
            // Its place in the list, wherever a drag has it drawn.
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: AgentRowFramesKey.self, value: [pane: geometry.frame(in: .named(agentsSpace))])
                }
            }
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named(agentsSpace))
                    .onChanged { model.drag(pane, to: $0.location, offset: $0.translation.height) }
                    .onEnded { model.drop(pane, at: $0.location) })
    }

    private func content(_ agent: Agent) -> some View {
        AgentRow(
            agent: agent, git: model.store.git[agent.paneID],
            isCurrent: agent.paneID == model.activePane, dueClear: model.dueClear(agent),
            meter: model.meter(agent),
            activityLines: model.activityLines, showsReviewCount: model.showsReviewCount,
            textFont: model.font,
            select: {
                model.onSelect(agent.paneID)
            },
            answer: { model.store.answer(approval: $0, allow: $1) },
            markAllReviewed: { model.store.markAllReviewed(paneID: agent.paneID) })
    }
}

/// Where a row is drawn during a drag: with the pointer, lifted off the
/// list, when it is dragged, and moved over to leave room for the dragged
/// rows when it is not. Apart from the row, so that a drag redraws only this.
private struct AgentPlacement<Content: View>: View {
    let model: AgentsPanelModel
    let pane: String
    @ViewBuilder let content: Content

    var body: some View {
        let isMoving = model.isMoving(pane)
        let offset = model.offset(ofRow: pane)
        content
            .background {
                if isMoving {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: ChromeColors.shared.raised))
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                }
            }
            .offset(y: offset)
            .zIndex(isMoving ? 1 : 0)
            // Rows slide out of the way; the dragged one keeps to the pointer,
            // and a drop puts them all in their new places at once.
            .animation(model.dragged == nil || isMoving ? nil : .easeOut(duration: 0.15), value: offset)
    }
}

private let agentsSpace = "agentsPanel"

private struct AgentRowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct AgentSectionFramesKey: PreferenceKey {
    static let defaultValue: [WorkspaceID: CGRect] = [:]
    static func reduce(value: inout [WorkspaceID: CGRect], nextValue: () -> [WorkspaceID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// One workspace of the grouped list: its title, in its color and with its
/// icon, in the middle of a line across the list, over its agents' rows. A
/// click on the title hides the rows or shows them again.
private struct AgentSectionView<Row: View>: View {
    let model: AgentsPanelModel
    let section: AgentSection
    /// Whether it is the first of the list: the others keep clear of the rows above.
    let isFirst: Bool
    @ViewBuilder let row: (Agent) -> Row

    private var tint: Color { section.group?.color.map { Color(nsColor: $0.nsColor) } ?? Color.ink(0.6) }

    /// Half of the line the title sits in the middle of.
    private var rule: some View {
        Rectangle()
            .fill(Color.ink(1, opacity: 0.12))
            .frame(minWidth: 8, maxWidth: .infinity)
            .frame(height: 1)
    }

    /// What a folded workspace says of the agents it hides: how many there
    /// are, and whether one calls for the user.
    @ViewBuilder private var hidden: some View {
        let count = section.agents.count
        Text("\(count)")
            .monospacedDigit()
            .foregroundStyle(Color.ink(0.5))
            .help(count == 1 ? "1 agent" : "\(count) agents")
            .accessibilityLabel(count == 1 ? "1 agent" : "\(count) agents")
        if let attention = section.agents.compactMap(\.attention).max() {
            Circle()
                .fill(Color(nsColor: attention.color))
                .frame(width: 7, height: 7)
                .help("An agent here needs you")
                .accessibilityLabel("An agent here needs you")
        }
    }

    var body: some View {
        let isFolded = model.store.isFolded(section.id)
        VStack(alignment: .leading, spacing: AgentsPanelModel.rowSpacing) {
            Button {
                model.store.toggleFolded(section.id)
            } label: {
                title(isFolded: isFolded)
            }
            .buttonStyle(.plain)
            .help(isFolded ? "Show Agents" : "Hide Agents")
            .accessibilityValue(isFolded ? "Collapsed" : "Expanded")
            .accessibilityAddTraits(.isHeader)
            .padding(.top, isFirst ? 0 : 6)
            .offset(y: model.offset(ofTitle: section))
            .animation(model.dragged == nil ? nil : .easeOut(duration: 0.15), value: model.offset(ofTitle: section))
            if !isFolded {
                ForEach(section.agents) { row($0) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if let id = section.group?.id {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: AgentSectionFramesKey.self, value: [id: geometry.frame(in: .named(agentsSpace))])
                }
            }
        }
    }

    private func title(isFolded: Bool) -> some View {
        HStack(spacing: 8) {
            rule
            HStack(spacing: 5) {
                IconView(.chevronRight, size: 12)
                    .rotationEffect(.degrees(isFolded ? 0 : 90))
                    .foregroundStyle(Color.ink(0.5))
                if let icon = WorkspacesPanelModel.icon(named: section.group?.symbol) {
                    IconView(icon, size: 12)
                }
                Text(section.group?.title ?? "No Workspace")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if isFolded { hidden }
            }
            .foregroundStyle(tint)
            .layoutPriority(1)
            rule
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

extension Agent {
    /// The state as the user reads it: a question is not a permission.
    var stateLabel: String {
        if isWaitingOnTasks { return tasks.count == 1 ? "Waiting on 1 task" : "Waiting on \(tasks.count) tasks" }
        guard state == .blocked, question != nil, approvals.isEmpty else { return state.label }
        return reviewsPlan ? "Plan ready for review" : "Has a question"
    }

    /// The color of its state; a turn that waits on background work has its own.
    @MainActor var stateColor: Color { isWaitingOnTasks ? Agent.tasksColor : state.color }

    /// The color its state's label is written in: a quiet one while it works.
    @MainActor var stateTextColor: Color {
        state == .idle || state == .working ? Color.ink(0.6) : stateColor
    }

    /// The color of a turn that waits on its background work.
    @MainActor static var tasksColor: Color { Color.hue(red: 0.66, green: 0.55, blue: 0.95) }

    /// What hovering the state shows: the background work it waits on.
    var stateHelp: String {
        guard isWaitingOnTasks else { return "" }
        return tasks.map(\.line).joined(separator: "\n")
    }
}

extension Agent.State {
    var label: String {
        switch self {
        case .idle: "Idle"
        case .working: "Working"
        case .blocked: "Needs permission"
        case .done: "Ready"
        }
    }

    @MainActor var color: Color {
        switch self {
        case .idle: Color.ink(0.45)
        case .working: Color.hue(red: 0.36, green: 0.62, blue: 0.95)
        case .blocked: Color.hue(red: 0.93, green: 0.36, blue: 0.34)
        case .done: Color.hue(red: 0.42, green: 0.78, blue: 0.48)
        }
    }
}

/// An agent's state as a dot in its color. A working agent's dot fades in
/// and out, unless motion is to be kept down: then it is steady.
struct StateDot: View {
    let state: Agent.State
    var color: Color?
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if state == .working, !reduceMotion {
            PulsingMark(shape: .dot, color: NSColor(color ?? state.color)).frame(width: size, height: size)
        } else {
            dot
        }
    }

    private var dot: some View { Circle().fill(color ?? state.color).frame(width: size, height: size) }
}

extension Agent {
    /// The color of a warning, such as a context due a /clear.
    @MainActor static var warningColor: Color { Color.hue(red: 0.95, green: 0.68, blue: 0.26) }
}

enum AgentTime {
    /// How long, in the two largest units worth showing: `8s`, `3m`, `1h 4m`.
    static func elapsed(_ seconds: TimeInterval) -> String {
        let seconds = max(0, Int(seconds))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }
}

/// How long something has run, counting up each second until it ends. Only
/// this ticks: a clock around more draws all of it again every second.
struct ElapsedTime: View {
    let since: Date
    var until: Date?

    var body: some View {
        if let until {
            text(at: until)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { text(at: $0.date) }
        }
    }

    private func text(at date: Date) -> some View {
        Text(AgentTime.elapsed(date.timeIntervalSince(since))).monospacedDigit()
    }
}

/// A branch and what has changed on it: `main  3 files +12 -4`.
struct AgentGitLine: View {
    let git: AgentGit

    var body: some View {
        HStack(spacing: 5) {
            IconView(.branch, size: 14)
                .help("Branch")
            Text(git.branch)
                .lineLimit(1)
                .truncationMode(.middle)
            if git.added > 0 {
                Text("+\(git.added)").foregroundStyle(Color.hue(red: 0.45, green: 0.78, blue: 0.5)).fixedSize()
            }
            if git.deleted > 0 {
                Text("-\(git.deleted)").foregroundStyle(Color.hue(red: 0.93, green: 0.45, blue: 0.43)).fixedSize()
            }
        }
        .monospacedDigit()
        .foregroundStyle(Color.ink(0.5))
    }
}

/// The tool calls an agent asks to make, each with its answer: the same
/// yes or no Claude asks for in the pane.
struct ApprovalList: View {
    let approvals: [Agent.Approval]
    let answer: (String, Bool) -> Void
    /// How many lines of a call to show.
    var lines = 2
    /// How many more wait beyond `approvals`, shown beside the buttons.
    var more = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(approvals) { approval in
                VStack(alignment: .leading, spacing: 5) {
                    Text(approval.line)
                        .lineLimit(lines)
                        .truncationMode(.middle)
                        .foregroundStyle(Color.ink(0.85))
                    HStack(spacing: 6) {
                        Button("Allow") { answer(approval.id, true) }
                            .buttonStyle(.borderedProminent)
                        Button("Deny") { answer(approval.id, false) }
                            .buttonStyle(.bordered)
                        if more > 0, approval.id == approvals.last?.id {
                            Text("+\(more) more")
                                .foregroundStyle(Color.ink(0.5))
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }
}

/// Room for `lines` lines of text in the current font, whether or not the
/// content fills it; content taller than that still gets its height.
private struct Reserved<Content: View>: View {
    let lines: Int
    @ViewBuilder let content: Content

    var body: some View {
        ZStack(alignment: .topLeading) {
            Text(String(repeating: "\n", count: lines - 1) + " ")
                .lineLimit(lines)
                .hidden()
            content
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// The color of usage toward the `/clear` mark, from the settings' three.
enum UsageColor {
    static func at(_ fill: Double, in colors: UsageColors) -> NSColor {
        NSColor(hex: colors.at(fill).hex) ?? .gray
    }
}

/// A bar of how much of its context an agent uses, with a line at its `/clear`
/// mark, colored from green through yellow to red as it comes to the mark.
struct ContextMeter: View {
    let gauge: ClearMark.Gauge
    /// Where the mark is, such as `60% full`, for the tooltip.
    let threshold: String
    let color: Color
    /// How many times the session was compacted, shown when it was.
    var compactions = 0
    /// Whether those are enough for a `/clear`, which colors the count.
    var isCompactionDue = false
    /// Whether it is on a light theme.
    var isLight = ChromeColors.shared.isLight

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if compactions > 0 {
                Text("Compacted \(compactions)×")
                    .lineLimit(1)
                    .monospacedDigit()
                    .foregroundStyle(isCompactionDue ? Agent.warningColor : ink(0.5))
                    .font(.system(size: 10, weight: .medium))
                    .help(
                        "Claude compacted this session \(compactions == 1 ? "once" : "\(compactions) times"), "
                            + "and works from a summary of what came before")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    // See-through, so the track shows on any theme and on a
                    // row that is selected or under the pointer. Fainter on a
                    // light theme, where the pale colors would blend into it.
                    Capsule()
                        .fill(ink(1, opacity: isLight ? 0.045 : 0.16))
                        .overlay(outline)
                    if gauge.fill > 0 {
                        Capsule()
                            .fill(color)
                            .overlay(outline)
                            .frame(width: max(6, geometry.size.width * gauge.fill))
                    }
                    if let mark = gauge.mark {
                        // No height of its own: a taller one stretches the bar.
                        Rectangle()
                            .fill(ink(0.85))
                            .frame(width: 2)
                            .offset(x: min(geometry.size.width - 2, max(0, geometry.size.width * mark - 1)))
                    }
                }
                .frame(height: geometry.size.height)
            }
            .frame(height: 6)
        }
        .animation(.easeOut(duration: 0.3), value: gauge.fill)
        .help(
            (gauge.fill > 0
                ? "\(Int((gauge.fill * 100).rounded()))% of the context is in use"
                : "How much of the context is in use shows after Claude's next reply")
                + "\nA /clear is due at \(threshold)")
    }

    /// A gray as `Color.ink` gives it, for this bar's own theme.
    private func ink(_ white: Double, opacity: Double = 1) -> Color {
        Color(white: isLight ? 1 - white : white, opacity: opacity)
    }

    /// The edge of the bar and of its used part.
    private var outline: some View {
        Capsule().strokeBorder(ink(1, opacity: isLight ? 0.55 : 0.4))
    }
}

/// The mark on an agent whose session is full or worn enough to start over.
struct ClearBadge: View {
    let due: ClearMark.Due

    var body: some View {
        Text("/clear")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Agent.warningColor))
            .fixedSize()
            .help("A /clear is due: \(due.reason)")
    }
}

private struct AgentRow: View {
    let agent: Agent
    let git: AgentGit?
    /// Whether it runs in the pane that has the keyboard.
    let isCurrent: Bool
    let dueClear: ClearMark.Due?
    let meter: ContextMeter?
    /// The lines kept for what it is doing.
    let activityLines: Int
    /// Whether it says how many of its turns are left to review.
    var showsReviewCount = true
    /// The panel's font, which Claude's Markdown is set in.
    var textFont = NSFont.systemFont(ofSize: 13)
    let select: () -> Void
    var answer: (String, Bool) -> Void = { _, _ in }
    var markAllReviewed: () -> Void = {}
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                StateDot(state: agent.state, color: agent.stateColor, size: 8)
                Text(agent.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color.ink(0.92))
                Spacer(minLength: 4)
                if let dueClear { ClearBadge(due: dueClear) }
                // The bar shows it when it is on.
                if meter == nil, let percent = agent.contextPercent {
                    Text("\(Int(percent.rounded()))%")
                        .monospacedDigit()
                        .fixedSize()
                        .foregroundStyle(dueClear?.threshold != nil ? Agent.warningColor : Color.ink(0.5))
                        .help("Context used")
                }
                // Says which agent it is, and dances while it works.
                switch agent.kind {
                case .claude:
                    ClaudeMark(isDancing: agent.state == .working)
                        .frame(width: 22, height: 14)
                        .help(agent.state == .working ? "Claude, thinking" : "Claude")
                }
            }
            HStack(spacing: 4) {
                Text(agent.stateLabel)
                    .foregroundStyle(agent.stateTextColor)
                    .help(agent.stateHelp)
                ElapsedTime(since: agent.since)
                    .foregroundStyle(Color.ink(0.5))
                let toReview = agent.toReview
                if showsReviewCount, toReview > 0 {
                    Spacer(minLength: 4)
                    Text("\(toReview) to review")
                        .monospacedDigit()
                        .foregroundStyle(TurnCard.reviewColor)
                        .help("Turns that changed files and are not yet reviewed")
                }
            }
            .lineLimit(1)
            .padding(.leading, 14)
            // Every row keeps room for all it can show, so rows do not
            // grow and shrink under the pointer as the agents work.
            Reserved(lines: 1) {
                if let git { AgentGitLine(git: git) }
            }
            .padding(.leading, 14)
            if let meter {
                meter
                    .padding(.leading, 14)
                    .padding(.top, 2)
                    .padding(.bottom, 4)
            }
            // A denial takes the last of the lines.
            Reserved(lines: activityLines) {
                VStack(alignment: .leading, spacing: 0) {
                    if let first = agent.approvals.first {
                        ApprovalList(approvals: [first], answer: answer, lines: 1, more: agent.approvals.count - 1)
                    } else if let question = agent.question {
                        // Answered in the pane: its choices are Claude's to show.
                        Text(question)
                            .lineLimit(activityLines)
                            .foregroundStyle(Color.ink(0.85))
                    } else {
                        let lines = agent.denied == nil ? activityLines : activityLines - 1
                        if lines > 0 { preview(lines: lines) }
                    }
                    if let denied = agent.denied, agent.approvals.isEmpty {
                        Text("Denied \(denied)")
                            .lineLimit(1)
                            .foregroundStyle(Agent.State.blocked.color)
                    }
                }
            }
            .padding(.leading, 14)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isCurrent
                        ? Color.accentColor.opacity(0.35)
                        : Color(nsColor: isHovered ? ChromeColors.shared.raised : .clear))
        )
        // Outlined in the badge's color while the panel's badge counts it:
        // red while blocked on the user, orange while a finished turn is
        // unread.
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(
                    Color(nsColor: (agent.attention ?? .unread).color),
                    lineWidth: agent.attention == .blocked ? 1.5 : 1
                )
                .opacity(agent.attention == nil ? 0 : 1)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: select)
        .contextMenu {
            if agent.toReview > 0 {
                Button("Mark All as Reviewed", action: markAllReviewed)
            }
        }
        .help([agent.directory, agent.model].compactMap { $0 }.joined(separator: "\n"))
    }
}

extension AgentRow {
    /// What the agent is at or left behind, in `lines` lines. The user's
    /// own words are marked and dimmer, apart from the agent's.
    @ViewBuilder
    fileprivate func preview(lines: Int) -> some View {
        switch agent.preview {
        case .working(let tool, let prompt):
            if let tool {
                Text(tool)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color.ink(0.6))
            }
            if let prompt, tool == nil || lines > 1 {
                Self.asked(prompt, lines: tool == nil ? lines : lines - 1)
            }
        case .message(let message):
            MarkdownPreview(markdown: message, font: textFont)
                .equatable()
                .lineLimit(lines)
                .truncationMode(.tail)
                .foregroundStyle(Color.ink(0.6))
        case .prompt(let prompt):
            Self.asked(prompt, lines: lines)
        case .tools(let tools):
            Text(tools)
                .lineLimit(lines)
                .truncationMode(.tail)
                .foregroundStyle(Color.ink(0.45))
        case .nothing:
            EmptyView()
        }
    }

    private static func asked(_ prompt: String, lines: Int) -> some View {
        Text("› \(prompt)")
            .lineLimit(lines)
            .truncationMode(.tail)
            .foregroundStyle(Color.ink(0.45))
    }
}

/// Claude Code's little figure, drawn by hand from the one it prints at
/// startup. While the agent works it dances, hopping from foot to foot with
/// a sway; otherwise it stands still and dim.
struct ClaudeMark: View {
    let isDancing: Bool

    static let color = Color(red: 0.85, green: 0.47, blue: 0.34)

    var body: some View {
        if isDancing {
            DancingFigure(color: NSColor(Self.color))
        } else {
            ClaudeFigure()
                .fill(Self.color)
                .scaleEffect(x: 1.08, y: 0.9, anchor: .bottom)
                .opacity(0.6)
        }
    }
}

/// The figure as squares on a grid: a wide head with two eyes, an arm out
/// each side, four feet. A square is twice as tall as it is wide, as the
/// quarter of a terminal cell it is copied from.
struct ClaudeFigure: Shape {
    /// Whether the feet are a step closer together.
    var feetIn = false

    private static let body = [
        "...############...",
        "...##.######.##...",
        ".################.",
        "...############...",
    ]
    private static let feetApart = "....#.#....#.#...."
    private static let feetTogether = ".....#.#..#.#....."

    func path(in rect: CGRect) -> Path {
        let rows = Self.body + [feetIn ? Self.feetTogether : Self.feetApart]
        let columns = CGFloat(rows[0].count)
        let unit = min(rect.width / columns, rect.height / (CGFloat(rows.count) * 2))
        let origin = CGPoint(
            x: rect.midX - columns * unit / 2, y: rect.midY - CGFloat(rows.count) * unit)
        var path = Path()
        for (row, line) in rows.enumerated() {
            for (column, mark) in line.enumerated() where mark == "#" {
                path.addRect(
                    CGRect(
                        x: origin.x + CGFloat(column) * unit, y: origin.y + CGFloat(row) * unit * 2,
                        // A hair over, so neighbors leave no seam between them.
                        width: unit + 0.3, height: unit * 2 + 0.3))
            }
        }
        return path
    }
}
