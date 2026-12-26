import AppKit
import SwiftUI
import TTYrantKit

/// Everything known about one agent: the right dock's panel. It follows
/// the tab on show, and says so when that has none.
struct AgentDetailView: View {
    let model: AgentsPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: AgentsPanelModel) -> NSView {
        let view = NSHostingView(rootView: AgentDetailView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }
    @State private var place = ScrollPlace()

    /// Where the agent works and its session, for its name's help.
    private static func about(_ agent: Agent) -> String {
        let lines = [
            agent.directory.map { PathDisplay.abbreviated($0, home: NSHomeDirectory()) },
            agent.sessionID.map { "Session \($0)" },
        ]
        return lines.compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let agent = model.detailed {
                    ClaudeMark(isDancing: agent.state == .working)
                        .frame(width: 22, height: 14)
                    Text(agent.title)
                        .font(font.weight(.semibold))
                        .foregroundStyle(Color.part(.text))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Self.about(agent))
                    PanelHeaderButton(
                        icon: model.isPinned ? .pinFilled : .pin,
                        help: model.isPinned ? "Unpin: follow the tab" : "Pin to this agent",
                        // Tilted while loose, upright once stuck in.
                        angle: model.isPinned ? .zero : .degrees(45),
                        action: model.togglePin)
                } else {
                    Text("Agent")
                        .font(font.weight(.semibold))
                        .foregroundStyle(Color.part(.text))
                }
                Spacer(minLength: 4)
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onToggleDetail)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if let agent = model.detailed {
                ScrollViewReader { scroller in
                    AgentDetailBody(
                        agent: agent, store: model.store, git: model.store.git[agent.paneID],
                        pulls: AgentPulls(
                            session: agent.listedPullRequests, earlier: agent.earlierPullRequests,
                            branch: model.store.git[agent.paneID]?.pull, known: model.store.pulls),
                        gitHubNote: model.store.gitHubNote(for: agent),
                        gitHubRefusals: model.store.gitHubRefusals(for: agent),
                        isCheckingGitHub: model.store.isCheckingGitHub,
                        checkGitHub: { model.store.checkGitHub() },
                        dismissGitHubNote: { model.store.dismissGitHubNote() },
                        dueClear: model.dueClear(agent), meter: model.meter(agent),
                        hideEarlierPulls: { model.store.hideEarlierPullRequests(paneID: agent.paneID) },
                        undoClearingPulls: { model.store.undoClearingPullRequests(paneID: agent.paneID) },
                        removePull: { model.store.remove(pullRequest: $0, earlier: $1, paneID: agent.paneID) },
                        refreshPulls: { model.store.loadPulls(pane: agent.paneID, now: true) },
                        checkPulls: { model.store.checkPulls(pane: agent.paneID) },
                        answer: { model.store.answer(approval: $0, allow: $1) },
                        review: { model.onReview(agent.paneID, $0, $1) },
                        openSubagent: { model.onOpenSubagent(agent.paneID, $0) },
                        showTicket: { model.onShowTicket($0) },
                        markReviewed: { model.store.mark(turn: $0, reviewed: $1, paneID: agent.paneID) },
                        markAllReviewed: { model.store.markAllReviewed(paneID: agent.paneID) },
                        remove: { model.store.remove(turn: $0, paneID: agent.paneID) },
                        clearFinished: { model.store.removeFinishedTurns(paneID: agent.paneID) },
                        undoClearingTurns: { model.store.undoClearingTurns(paneID: agent.paneID) }, font: model.font,
                        found: model.found, foldFound: model.foldFound,
                        buildsEveryTurn: model.foundPane == agent.paneID, place: place)
                        .font(font)
                        .task(id: model.foundCount) {
                            guard model.found != nil else { return }
                            await ScrollToFound.run(place: { place.top }) {
                                scroller.scrollTo(FoundWords.id, anchor: .center)
                            }
                        }
                }
            } else {
                VStack(spacing: 6) {
                    if model.isTabSilent {
                        Text("Claude is running here but not reporting to TTYrant.").foregroundStyle(Color.part(.text))
                        Text(SilentClaudeNote.reason)
                    } else {
                        Text("No agent in this tab.")
                    }
                }
                .font(font)
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.part(.faintText))
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Where the turns' cards are scrolled to. Not observed, so scrolling draws nothing again.
@MainActor
final class ScrollPlace {
    static let space = "agent turns"
    /// The top of the cards, above their part of the panel once scrolled.
    var top: CGFloat = 0
}

/// Scrolls to the words a search found. A scroll is sometimes lost, for a
/// reason not known, so it is tried again until the panel moves.
@MainActor
enum ScrollToFound {
    /// Stops at the first move, the user's own included, so it never fights
    /// theirs. Words already in the middle move nothing: then it gives up
    /// after `tries`.
    static func run(
        tries: Int = 20, wait: Duration = .milliseconds(100), place: () -> CGFloat, scroll: () -> Void
    ) async {
        // Once the turn has been laid out unfolded.
        guard (try? await Task.sleep(for: wait)) != nil else { return }
        let start = place()
        for _ in 0..<tries {
            scroll()
            guard (try? await Task.sleep(for: wait)) != nil, place() == start else { return }
        }
    }
}

/// What stays in place over what scrolls under it. The first is as tall as
/// its contents, up to half the height, and scrolls on its own past that; the
/// second has the rest. Alone, the first has it all.
private struct PinnedOver: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let pinned = subviews.first else { return }
        guard subviews.count > 1 else { return pinned.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
        let contents = pinned.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        let height = min(contents, (bounds.height / 2).rounded())
        pinned.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: height))
        subviews[1].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + height),
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height - height))
    }
}

/// The turns' cards, one under another. Only those near the view are built:
/// a session has dozens, and the panel shows another agent's with every
/// change of tab, which waited for all of them.
private struct TurnStack<Content: View>: View {
    let buildsAll: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if buildsAll {
            VStack(alignment: .leading, spacing: 8) { content }
        } else {
            LazyVStack(alignment: .leading, spacing: 8) { content }
        }
    }
}

/// An agent's pull requests by what they have to do with its session, each
/// in one place only.
struct AgentPulls: Equatable {
    /// Those the session has worked on, oldest first.
    var session: [PullRequest] = []
    /// That of the branch checked out, when no session of the agent lists
    /// it: one removed from them is still the branch's.
    var branch: PullRequest?
    /// Those of its sessions before a `/clear`.
    var earlier: [PullRequest] = []

    var isEmpty: Bool { session.isEmpty && branch == nil && earlier.isEmpty }

    init() {}

    /// Sorts them by the URLs listed for the sessions. `known` is what
    /// GitHub said of those, by URL.
    init(session: [String], earlier: [String], branch: PullRequest?, known: [String: PullRequest]) {
        // The branch's is often asked first: it fills in until the rest is known.
        func pull(_ url: String) -> PullRequest? { known[url] ?? (branch?.url == url ? branch : nil) }
        self.session = session.compactMap(pull)
        self.earlier = earlier.compactMap(pull)
        if let branch, !session.contains(branch.url), !earlier.contains(branch.url) { self.branch = branch }
    }
}

/// A part of the detail under a title, with something beside that, such as
/// a button.
struct DetailBlock<Accessory: View, Content: View>: View {
    private let title: String
    private let accessory: Accessory
    private let content: Content

    init(_ title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.part(.faintText))
                    // Beside a long accessory, a second line would move what is under it.
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                accessory.textSelection(.disabled)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A small button of macOS beside a list's heading.
struct HeadingButton: View {
    let title: String
    var icon: Icon?
    /// The color of its text, when not the usual one.
    var color: Color?
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let icon { Label(title, icon: icon, size: 12) } else { Text(title) }
            }
            .foregroundStyle(color ?? .primary)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        // Not the font of the heading it is beside.
        .font(nil)
        .textSelection(.disabled)
        .help(help)
    }
}

struct AgentDetailBody: View {
    let agent: Agent
    let store: AgentStore
    let git: AgentGit?
    var pulls = AgentPulls()
    /// How `gh` stands, when there is no sign-in to GitHub to look them up with.
    var gitHubNote: GitHubCLI.Standing?
    /// The organizations that keep some of them from being looked up.
    var gitHubRefusals: [PullRequestRefusal] = []
    var isCheckingGitHub = false
    var checkGitHub: () -> Void = {}
    var dismissGitHubNote: () -> Void = {}
    let dueClear: String?
    var meter: ContextMeter?
    /// Takes the pull requests from before a `/clear` off the list.
    var hideEarlierPulls: () -> Void = {}
    /// Brings back those taken off last.
    var undoClearingPulls: () -> Void = {}
    /// Removes a pull request, by its URL, from the session, or from those
    /// before a `/clear`.
    var removePull: (String, Bool) -> Void = { _, _ in }
    /// Asks GitHub again how the pull requests stand.
    var refreshPulls: () -> Void = {}
    /// The same because the user wants it, who is shown that it is under way.
    var checkPulls: () -> Void = {}
    var answer: (String, Bool) -> Void = { _, _ in }
    /// Reviews a turn, by its number, at a file if one was clicked.
    var review: (Int, String?) -> Void = { _, _ in }
    /// Opens a subagent, by its id, in a tab of its own.
    var openSubagent: (String) -> Void = { _ in }
    var showTicket: (AgentTicket) -> Void = { _ in }
    /// Marks a turn, by its number, reviewed or not.
    var markReviewed: (Int, Bool) -> Void = { _, _ in }
    /// Marks every turn that waits for review reviewed.
    var markAllReviewed: () -> Void = {}
    /// Removes a turn, by its number.
    var remove: (Int) -> Void = { _ in }
    /// Removes every finished turn.
    var clearFinished: () -> Void = {}
    /// Brings back the turns removed that way last.
    var undoClearingTurns: () -> Void = {}
    /// The panel's font, which Claude's Markdown is set in.
    var font = NSFont.systemFont(ofSize: 13)
    /// The turn the search led to.
    var found: FoundTurn?
    var foldFound: () -> Void = {}
    /// Whether the cards out of view are built too: only what is built can
    /// be scrolled to, as the search does.
    var buildsEveryTurn = false
    /// Told where the cards are scrolled to.
    let place: ScrollPlace

    #if DEBUG
    /// The pane of each panel built, for the tests.
    static var built: [String] = []
    #endif

    var body: some View {
        #if DEBUG
        let _ = Self.built.append(agent.paneID)
        #endif
        PinnedOver {
            ScrollView {
                about
                    // No less than 0: a line too wide for a narrow panel is cut at its
                    // end, and does not push the start of every line out of view.
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
            if !agent.turns.isEmpty || agent.canUndoClearingTurns { turns }
        }
        .textSelection(.enabled)
    }

    /// Everything over the turns, which stays in place as they scroll.
    private var about: some View {
        VStack(alignment: .leading, spacing: 14) {
            facts

            if let denied = agent.denied {
                block("Denied by auto mode") {
                    Text(denied).foregroundStyle(Color.part(.blocked))
                }
            }
            if let question = agent.question {
                block(agent.reviewsPlan ? "Plan ready" : "Asking you") {
                    Text(question).foregroundStyle(Color.part(.text))
                }
            }
            if !agent.approvals.isEmpty {
                block("Asking to run") {
                    ApprovalList(
                        approvals: agent.approvals, answer: answer, lines: 12)
                }
            } else if agent.question == nil, agent.state == .blocked, let tool = agent.toolLine {
                // At work, the running turn's card names the latest call:
                // a block here came and went with every call.
                block("Asking to run") {
                    Text(tool).foregroundStyle(Color.part(.text))
                }
            }
            if !agent.subagents.isEmpty {
                block("Subagents") {
                    ForEach(agent.subagents) { subagent in
                        SubagentRow(subagent: subagent) { openSubagent(subagent.id) }
                    }
                }
            }
            if !agent.tasks.isEmpty {
                block("Running in the background") {
                    ForEach(agent.tasks) { task in
                        Text(task.line)
                            .foregroundStyle(Color.part(.text))
                            .lineLimit(2)
                            .help(task.kind.map { "\($0): \(task.line)" } ?? task.line)
                    }
                }
            }
            let undoesPulls = agent.canUndoClearingPullRequests
            if !pulls.isEmpty || undoesPulls || gitHubNote != nil || !gitHubRefusals.isEmpty {
                let trouble = PullRequestTrouble(
                    isSignedOut: gitHubNote != nil, refusals: gitHubRefusals.map(\.refusal))
                let mark = { PullRequestMark(url: $0, checks: store.checks, trouble: trouble) }
                block("Pull Requests", accessory: {
                    PullRequestChecksHeading(
                        pulls: pulls, pane: agent.paneID, checks: store.checks, trouble: trouble, check: checkPulls)
                }) {
                    // Folded anew for each session.
                    PullRequestList(pulls: pulls.session, mark: mark) { removePull($0, false) }
                        .id("pulls \(agent.paneID) \(agent.sessionID ?? "")")
                    if let pull = pulls.branch {
                        Text("On this branch, not from this session")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.part(.faintText))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, pulls.session.isEmpty ? 0 : 4)
                        PullRequestRow(pull: pull, mark: mark(pull.url))
                    }
                    if !pulls.earlier.isEmpty || undoesPulls {
                        HStack(spacing: 6) {
                            Text("Before /clear")
                                .foregroundStyle(Color.part(.faintText))
                            Spacer(minLength: 0)
                            if undoesPulls {
                                HeadingButton(
                                    title: "Undo", icon: .undo, help: "Bring back the pull requests just cleared",
                                    action: undoClearingPulls)
                            } else {
                                HeadingButton(
                                    title: "Clear", help: "Take these off the list. Search still finds them.",
                                    action: hideEarlierPulls)
                            }
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.top, pulls.session.isEmpty && pulls.branch == nil ? 0 : 4)
                        PullRequestList(pulls: pulls.earlier, mark: mark) { removePull($0, true) }
                            .id("earlier \(agent.paneID) \(agent.sessionID ?? "")")
                    }
                    if gitHubNote != nil, let trouble = store.signInTrouble() {
                        SignInTroubleNote(trouble: trouble, dismiss: dismissGitHubNote)
                    } else if let gitHubNote {
                        GitHubNote(
                            standing: gitHubNote, signIn: store.showSignIn, hasPulls: !pulls.isEmpty,
                            isChecking: isCheckingGitHub, check: checkGitHub, dismiss: dismissGitHubNote)
                    }
                    ForEach(gitHubRefusals, id: \.refusal.message) { refused in
                        AccessNote(
                            message: refused.message, page: refused.refusal.page,
                            button: refused.refusal.reason == .approval ? "Request Access…" : "Grant Access…"
                        ) { store.dismiss(refused.refusal) }
                    }
                }
                .task(id: agent.paneID) { refreshPulls() }
            }
            if TicketsBlock.isShown(for: agent, finder: store.tickets) {
                // Folded anew for each session.
                TicketsBlock(agent: agent, store: store, show: showTicket).id("tickets \(agent.paneID) \(agent.sessionID ?? "")")
            }
        }
    }

    /// The turns' heading, which stays in place too, over their cards.
    private var turns: some View {
        VStack(alignment: .leading, spacing: 4) {
            block("Turns", accessory: {
                let undoesTurns = agent.canUndoClearingTurns
                let finished = agent.turns.count { !$0.isRunning }
                if undoesTurns {
                    let count = agent.clearedTurns.count
                    HeadingButton(
                        title: "Undo", icon: .undo,
                        help: count == 1 ? "Bring back the turn just cleared" : "Bring back the \(count) turns just cleared",
                        action: undoClearingTurns)
                } else if finished > 0 {
                    HeadingButton(
                        title: "Clear Finished", icon: .delete,
                        help: finished == 1 ? "Remove the finished turn" : "Remove the \(finished) finished turns",
                        action: clearFinished)
                }
                if agent.toReview > 0 {
                    HeadingButton(
                        title: "Mark All as Reviewed", icon: .checkmark, color: Color.part(.review),
                        help: agent.toReview == 1 ? "Mark the turn left to review reviewed" : "Mark the \(agent.toReview) turns left to review reviewed",
                        action: markAllReviewed)
                }
            }) { EmptyView() }
                .padding(.horizontal, 14)
            ScrollView {
                TurnStack(buildsAll: buildsEveryTurn) {
                    let turns = Array(agent.turns.reversed())
                    ForEach(Array(turns.enumerated()), id: \.element.id) { index, turn in
                        TurnCard(
                            pane: agent.paneID, turn: turn, font: font, review: { review(turn.id, $0) },
                            openSubagent: openSubagent,
                            markReviewed: { markReviewed(turn.id, $0) }, remove: { remove(turn.id) },
                            found: found?.turn == turn.id ? found?.query : nil, fold: foldFound)
                            .equatable()
                        // The turn below was asked in a session `/clear` ended.
                        if index + 1 < turns.count, turns[index + 1].sessionID != turn.sessionID {
                            SessionDivider()
                        }
                    }
                }
                // Room under the heading's button.
                .padding(.top, 4)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .background {
                    GeometryReader { geometry in
                        let top = geometry.frame(in: .named(ScrollPlace.space)).minY
                        Color.clear.onChange(of: top, initial: true) { place.top = top }
                    }
                }
            }
            .coordinateSpace(name: ScrollPlace.space)
        }
    }

    /// What the agent is at and where, in a few lines: the pane, the
    /// status bar and the Git panel tell the rest.
    private var facts: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    StateDot(state: agent.state, color: agent.stateColor, size: 7)
                    Text(agent.stateLabel)
                        .foregroundStyle(
                            agent.state == .idle || agent.state == .working ? Color.part(.secondaryText) : agent.stateColor)
                        .help(agent.stateHelp)
                    ElapsedTime(since: agent.since)
                        .foregroundStyle(Color.part(.faintText))
                }
                .fixedSize()
                if let model = agent.model {
                    separator
                    Text(model).lineLimit(1)
                }
                if let percent = agent.contextPercent {
                    separator
                    ContextPercent(
                        percent: percent, context: agent.context,
                        color: dueClear != nil ? Color.part(.warning) : Color.part(.text))
                    if let dueClear { ClearBadge(threshold: dueClear) }
                }
                if let mode = agent.permissionMode {
                    separator
                    Text(mode).lineLimit(1).help("Permission mode")
                }
            }
            if let git {
                // Alone on its line: beside anything else, a long name is
                // what gives way, down to a letter.
                Text(git.branch)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(git.worktree.map { "\(git.branch), in worktree \($0)" } ?? git.branch)
                HStack(spacing: 6) {
                    if git.files == 0 {
                        Text("No changes").foregroundStyle(Color.part(.faintText)).fixedSize()
                    } else {
                        HStack(spacing: 6) {
                            Text(git.files == 1 ? "1 file" : "\(git.files) files")
                            Text("+\(git.added)").foregroundStyle(Color.part(.added))
                            Text("-\(git.deleted)").foregroundStyle(Color.part(.deleted))
                        }
                        .monospacedDigit()
                        .fixedSize()
                        .help("Uncommitted changes")
                    }
                    if let progress = git.progress, progress.commits > 0 {
                        separator
                        Text(progress.commits == 1 ? "1 commit" : "\(progress.commits) commits")
                            .monospacedDigit()
                            .fixedSize()
                            .help("Past \(progress.base), as known here: +\(progress.added) -\(progress.deleted)")
                    }
                }
            }
            if let meter {
                meter
                    .padding(.top, 4)
            }
        }
        .foregroundStyle(Color.part(.text))
    }

    private var separator: some View {
        Text("·").foregroundStyle(Color.part(.faintText))
    }

    private func block(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        block(title, accessory: { EmptyView() }, content)
    }

    /// A block with something beside its title, such as a button.
    private func block(
        _ title: String, @ViewBuilder accessory: () -> some View, @ViewBuilder _ content: () -> some View
    ) -> some View {
        DetailBlock(title, accessory: accessory, content: content)
    }
}

/// How full an agent's context is. With a breakdown from its transcript,
/// a click shows what fills it.
private struct ContextPercent: View {
    let percent: Double
    let context: ContextBreakdown?
    let color: Color
    @State private var isShowing = false
    @State private var isHovered = false

    var body: some View {
        let label = Text("\(Int(percent.rounded()))%").monospacedDigit().foregroundStyle(color)
        if let context {
            Button { isShowing.toggle() } label: {
                HStack(spacing: 3) {
                    label
                    IconView(.chart, size: 12)
                        .foregroundStyle(Color.part(isHovered ? .text : .faintText))
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(isHovered ? Color.part(.rowHover) : Color.clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { isHovered = $0 }
            .help("Context used: click to see what fills it")
            .popover(isPresented: $isShowing, arrowEdge: .bottom) {
                ContextBreakdownView(context: context)
            }
        } else {
            label.fixedSize().help("Context used")
        }
    }
}

/// What fills an agent's context, the largest kinds first, each with a bar
/// of its share.
private struct ContextBreakdownView: View {
    let context: ContextBreakdown

    var body: some View {
        let total = max(1, context.parts.reduce(0) { $0 + $1.tokens })
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Context").font(.system(size: 13, weight: .semibold))
                Text(
                    "\(context.total.formatted()) tokens: \(context.start.formatted()) "
                        + (context.compacted ? "after compacting" : "at the start")
                        + ", \(context.added.formatted()) added since"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                    ForEach(context.parts, id: \.kind) { part in
                        GridRow {
                            Text(part.kind).lineLimit(1).fixedSize()
                            GeometryReader { geometry in
                                Capsule()
                                    .fill(Color.part(.accent).opacity(0.7))
                                    .frame(width: max(2, geometry.size.width * Double(part.tokens) / Double(total)))
                                    .frame(maxHeight: .infinity)
                            }
                            .frame(minWidth: 60, maxWidth: .infinity)
                            .frame(height: 5)
                            Text(part.tokens.formatted())
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
                .font(.system(size: 12))
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            Text("Estimated: each reply's tokens are shared among what came before it, by size.")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 360)
    }
}

/// Pull requests as the list shows them: those open or just done in rows,
/// the other merged and closed ones in a line of their own.
struct PullRequestFold: Equatable {
    /// How long one stays in its row once merged or closed: whoever waited
    /// for it sees it say so, where they were looking.
    static let delay: TimeInterval = 60 * 60

    var rows: [PullRequest] = []
    var folded: [PullRequest] = []

    init(_ pulls: [PullRequest], at now: Date) {
        for pull in pulls {
            // One whose end is not known is taken for an old one.
            let isDone = pull.state != .open && pull.ended.map { now.timeIntervalSince($0) >= Self.delay } ?? true
            if isDone { folded.append(pull) } else { rows.append(pull) }
        }
    }

    /// What the line says, such as `4 merged, 1 closed`.
    var line: String {
        let merged = folded.count { $0.state == .merged }
        let closed = folded.count - merged
        return [merged > 0 ? "\(merged) merged" : nil, closed > 0 ? "\(closed) closed" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

private struct PullRequestList: View {
    let pulls: [PullRequest]
    /// What says of one, by its URL, that its last check failed.
    let mark: (String) -> PullRequestMark
    /// Removes one, by its URL.
    let remove: (String) -> Void
    @State private var isOpen = false
    @State private var isHovered = false

    var body: some View {
        if !pulls.isEmpty {
            // An hour can be up with nothing else to draw the list again.
            TimelineView(.periodic(from: .now, by: 60)) { timeline in
                VStack(alignment: .leading, spacing: 4) { list(PullRequestFold(pulls, at: timeline.date)) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func list(_ fold: PullRequestFold) -> some View {
        rows(fold.rows)
        if !fold.folded.isEmpty {
            Button { isOpen.toggle() } label: {
                HStack(spacing: 4) {
                    IconView(isOpen ? .chevronDown : .chevronRight, size: 12)
                    Text(fold.line).monospacedDigit()
                }
                .foregroundStyle(Color.part(isHovered ? .text : .faintText))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .textSelection(.disabled)
            .onHover { isHovered = $0 }
            .help(isOpen ? "Collapse" : "Expand")
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            if isOpen { rows(fold.folded).padding(.leading, 16) }
        }
    }

    private func rows(_ pulls: [PullRequest]) -> some View {
        ForEach(pulls, id: \.url) { pull in
            PullRequestRow(pull: pull, mark: mark(pull.url)) { remove(pull.url) }
        }
    }
}

/// A pull request and its title, with a button to remove it on hover when
/// it can be.
struct PullRequestRow: View {
    let pull: PullRequest
    let mark: PullRequestMark
    var remove: (() -> Void)?
    @State private var isHovered = false
    @State private var isOverRemove = false

    var body: some View {
        if let remove {
            HStack(spacing: 6) {
                line
                Spacer(minLength: 0)
                // Always there, so that the title does not move on hover.
                Button(action: remove) {
                    IconView(.delete, size: 14)
                        .foregroundStyle(Color.part(isOverRemove ? .text : .secondaryText))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isOverRemove = $0 }
                .help("Remove from this session. Search will no longer find it here.")
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .accessibilityHidden(true)
            }
            // Selectable text would answer a right click with a menu of its own.
            .textSelection(.disabled)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .contextMenu { Button("Remove", action: remove) }
            .accessibilityAction(named: "Remove", remove)
        } else {
            HStack(spacing: 6) { line }
        }
    }

    @ViewBuilder private var line: some View {
        PullRequestLink(pull: pull).fixedSize()
        mark
        Text(pull.title)
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(Color.part(.secondaryText))
    }
}

/// A pull request in a line: its number, how it stands and how its checks
/// do. A click opens it in the browser.
private struct PullRequestLink: View {
    let pull: PullRequest
    @State private var isHovered = false

    private var standing: (text: String, color: Color) {
        switch pull.state {
        case .merged: ("Merged", Color.part(.merged))
        case .closed: ("Closed", Color.part(.failure))
        case .open:
            if let queue = pull.queue {
                queue.isUnmergeable
                    ? ("Cannot merge", Color.part(.failure))
                    : ("Queued", Color.part(.review))
            } else if pull.isDraft {
                ("Draft", Color.part(.secondaryText))
            } else if pull.review == "APPROVED" {
                ("Approved", Color.part(.success))
            } else if pull.review == "CHANGES_REQUESTED" {
                ("Changes requested", Color.part(.failure))
            } else {
                ("Open", Color.part(.success))
            }
        }
    }

    private var checks: (icon: Icon, color: Color, meaning: String)? {
        // Those of the branch passed before it could join the queue.
        switch pull.queue.map(\.checks) ?? pull.checks {
        case .passing: (.checkmarkCircleFilled, Color.part(.success), "Checks pass")
        case .failing: (.dismissCircleFilled, Color.part(.failure), "Checks fail")
        case .running: (.clockFilled, Color.part(.review), "Checks are running")
        case nil: nil
        }
    }

    private var help: String {
        let title = pull.title.isEmpty ? pull.url : pull.title
        return pull.queue?.position.map { "\(title)\nNumber \($0) in the merge queue" } ?? title
    }

    var body: some View {
        // A button, not a tap on text: the detail view's text is
        // selectable, and selectable text takes the click for itself.
        Button(action: open) {
            HStack(spacing: 6) {
                Text("PR \(pull.number)").underline(isHovered).monospacedDigit()
                Text(standing.text).foregroundStyle(standing.color).lineLimit(1)
                if let checks {
                    IconView(checks.icon, size: 14)
                        .foregroundStyle(checks.color)
                        .help(checks.meaning)
                        .accessibilityLabel(checks.meaning)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityAddTraits(.isLink)
    }

    private func open() {
        if let url = URL(string: pull.url), url.scheme == "https" { NSWorkspace.shared.open(url) }
    }
}
