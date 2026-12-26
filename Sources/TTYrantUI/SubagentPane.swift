import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What a subagent's tab shows: one subagent of an agent's turn, what it
/// was asked, what it did and what it used. It follows the subagent while
/// it runs: the hooks say when it starts, calls a tool and stops, and its
/// own transcript says the rest.
@MainActor
@Observable
final class SubagentModel {
    /// The agent's pane, as the hooks name it.
    let agentPane: String
    /// The agent's name when the tab opened.
    let agentTitle: String
    /// The subagent as last known: from the agent while there is one, else as saved.
    private(set) var subagent: Agent.Subagent
    /// What its transcript says, nil until that is read and when it cannot be.
    private(set) var activity: SubagentActivity? {
        didSet {
            guard activity?.report != oldValue?.report else { return }
            report = activity?.report.map(MarkdownBlock.parse) ?? []
        }
    }
    /// Its report, block by block, so that Find can go from one to the next.
    private(set) var report: [MarkdownBlock] = []
    /// Whether the transcript has been looked for yet.
    private(set) var hasLooked = false

    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont(name: "Monaco", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    var background = Color.black

    /// The transcript of the session that started it, which its own sits beside.
    private let sessionTranscript: String?
    @ObservationIgnored private weak var store: AgentStore?
    @ObservationIgnored private var reader: SubagentReader?
    @ObservationIgnored private var following: Task<Void, Never>?

    /// How often a running subagent's transcript is read.
    private let pace: Duration

    init(
        agentPane: String, subagent: Agent.Subagent, agentTitle: String, sessionTranscript: String?, store: AgentStore?,
        pace: Duration = .seconds(2)
    ) {
        self.pace = pace
        self.agentPane = agentPane
        self.subagent = subagent
        self.agentTitle = agentTitle
        self.sessionTranscript = sessionTranscript
        self.store = store
        if let live { self.subagent = live }
        observe()
        follow()
    }

    private var live: Agent.Subagent? {
        store?.roster[agentPane]?.subagent(subagent.id)
    }

    /// Looks again whenever the agents change.
    private func observe() {
        withObservationTracking {
            _ = live
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.sync()
                self.observe()
            }
        }
    }

    private func sync() {
        guard let live, live != subagent else { return }
        let stood = subagent.isRunning
        subagent = live
        // Started again, or stopped: its last words may not be written yet.
        if stood != live.isRunning { follow() }
    }

    /// Reads the transcript now and for as long as the subagent runs, then
    /// once more: what it reports last is written as it stops.
    private func follow() {
        following?.cancel()
        following = Task { [weak self, pace] in
            // The model is not held while waiting: a closed tab lets go of it.
            while !Task.isCancelled {
                guard let runs = await self?.readAndTell() else { return }
                guard (try? await Task.sleep(for: pace)) != nil else { return }
                if !runs { break }
            }
            await self?.read()
        }
    }

    /// Reads the transcript and says whether the subagent still runs.
    private func readAndTell() async -> Bool {
        await read()
        return subagent.isRunning
    }

    private func read() async {
        let id = subagent.id
        let session = sessionTranscript
        let known = reader
        let read = await Task.detached(priority: .utility) { () -> SubagentReader? in
            var reader = known ?? session.flatMap { SubagentFile.transcript(subagent: id, transcript: $0) }.map(SubagentReader.init(path:))
            reader?.read()
            return reader
        }.value
        guard !Task.isCancelled else { return }
        reader = read
        if read?.activity != activity { activity = read?.activity }
        if !hasLooked { hasLooked = true }
    }

    /// Stops following: the tab is closed.
    func stop() {
        following?.cancel()
        following = nil
    }

    // MARK: Find

    /// A part of the tab that Find stops at.
    enum Place: Hashable {
        case prompt
        /// A tool call, by its id.
        case call(String)
        /// A block of the report, by its number.
        case block(Int)
    }

    /// Whether the Find bar is shown.
    private(set) var isFinding = false
    /// What is typed in the Find bar. A change goes to the first place that has it.
    var findText = "" {
        didSet {
            if findText != oldValue { findAnew() }
        }
    }
    var findOptions = SearchQuery.Options() {
        didSet {
            if findOptions != oldValue { findAnew() }
        }
    }
    /// The place Find went to last.
    private(set) var current: Place?
    /// Counts each time Find goes somewhere, and each time its field is to
    /// take the keyboard: the view scrolls and focuses when they change.
    private(set) var scrolls = 0
    private(set) var focuses = 0

    /// What to mark in the tab's text, nil when Find looks for nothing.
    var query: SearchQuery? {
        isFinding && !findText.isEmpty ? SearchQuery(phrase: findText, options: findOptions) : nil
    }

    /// The tool calls as the tab lists them: the transcript's when it could
    /// be read, else the latest the hooks reported.
    var calls: [SubagentActivity.Call] {
        if let calls = activity?.calls, !calls.isEmpty { return calls }
        return subagent.tools.map {
            SubagentActivity.Call(id: String($0.id), name: $0.name, detail: $0.detail, date: $0.date, failed: $0.failed)
        }
    }

    /// Every place that has what Find looks for, from the top of the tab down.
    var places: [Place] {
        guard let query else { return [] }
        // For the whole tab, as a terminal's Find has.
        let end = Date(timeIntervalSinceNow: 1)
        func has(_ text: String?) -> Bool { text.map { query.isIn($0, until: end) } ?? false }
        var places: [Place] = has(activity?.prompt) ? [.prompt] : []
        places += calls.filter { has($0.line) }.map { .call($0.id) }
        places += report.indices.filter { has(report[$0].words) }.map { .block($0) }
        return places
    }

    private func findAnew() {
        current = places.first
        scrolls += 1
    }

    /// What the Edit menu's Find commands do here.
    func find(_ action: NSTextFinder.Action) {
        switch action {
        case .nextMatch where isFinding: step(1)
        case .previousMatch where isFinding: step(-1)
        case .hideFindInterface: endFind()
        default:
            isFinding = true
            focuses += 1
        }
    }

    /// Goes to the next place, or the one before, around the ends.
    func step(_ by: Int) {
        let places = places
        guard !places.isEmpty else { return NSSound.beep() }
        let at = current.flatMap { places.firstIndex(of: $0) }
        current = places[at.map { ($0 + by + places.count) % places.count } ?? (by > 0 ? 0 : places.count - 1)]
        scrolls += 1
    }

    func endFind() {
        isFinding = false
        current = nil
        // Has SwiftUI look again, as in ReviewModel.stopFinding.
        focuses += 1
    }

    // MARK: Saving

    /// What a subagent's tab saves, to come back after a relaunch.
    struct Saved: Codable {
        var agentPane: String
        var agentTitle: String
        var subagent: Agent.Subagent
        var sessionTranscript: String?
    }

    var saved: Saved {
        Saved(agentPane: agentPane, agentTitle: agentTitle, subagent: subagent, sessionTranscript: sessionTranscript)
    }

    convenience init(saved: Saved, store: AgentStore?, pace: Duration = .seconds(2)) {
        var subagent = saved.subagent
        // One saved while it ran is over now: its Claude did not come back with it.
        subagent.ended = subagent.ended ?? subagent.tools.last?.date ?? subagent.started
        self.init(
            agentPane: saved.agentPane, subagent: subagent, agentTitle: saved.agentTitle,
            sessionTranscript: saved.sessionTranscript, store: store, pace: pace)
    }
}

/// A tab on one subagent: what it was asked, its tool calls in order, its
/// report and the tokens it used.
final class SubagentPane: NSObject, Pane {
    static let kind = "subagent"

    let model: SubagentModel
    private let padded = PaddedView()
    private let hosting: NSHostingView<SubagentView>

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(model: SubagentModel, appearance: Appearance) {
        self.model = model
        hosting = NSHostingView(rootView: SubagentView(model: model))
        hosting.sizingOptions = []
        super.init()
        padded.contentInset = 0
        padded.content = hosting
        apply(appearance)
        watchTitle()
    }

    /// A subagent's tab as it was saved, or nil when what was saved cannot be read.
    convenience init?(settings: [String: String], store: AgentStore?, appearance: Appearance) {
        guard let json = settings["subagent"].map({ Data($0.utf8) }),
            let saved = try? JSONDecoder().decode(SubagentModel.Saved.self, from: json)
        else { return nil }
        self.init(model: SubagentModel(saved: saved, store: store), appearance: appearance)
    }

    /// The description comes after the subagent has started, and the tab is named for it.
    private func watchTitle() {
        withObservationTracking {
            _ = model.subagent.title
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.onTitleChange?()
                self?.watchTitle()
            }
        }
    }

    var view: NSView { padded }
    var keyView: NSView { hosting }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }

    var title: String { "Subagent: \(model.subagent.title.prefix(40))" }
    var currentDirectory: String? { nil }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        guard let json = try? JSONEncoder().encode(model.saved) else { return nil }
        return ["subagent": String(decoding: json, as: UTF8.self)]
    }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.codeFont = appearance.diffFont
        model.background = Color(nsColor: appearance.backgroundColor)
    }

    func viewDidAttach() {}
    func terminate() { model.stop() }
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}

struct SubagentView: View {
    let model: SubagentModel
    @State private var showsWholePrompt = false

    /// How much of a prompt shows before the rest is folded away.
    private static let promptLines = 12

    private var font: Font { Font(model.font as CTFont) }
    private var codeFont: Font { Font(model.codeFont as CTFont) }

    var body: some View {
        let subagent = model.subagent
        let activity = model.activity
        let query = model.query
        VStack(spacing: 0) {
            if model.isFinding {
                @Bindable var model = model
                FindBar(
                    text: $model.findText, options: $model.findOptions, focuses: model.focuses,
                    step: model.step, close: model.endFind)
            }
            ScrollViewReader { reader in
                ScrollView {
                    // One flat list, each tool call and each block of the
                    // report a row of its own: Find can scroll to any.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        header(subagent, activity)
                        if let tokens = activity?.tokens {
                            section("Tokens") { self.tokens(tokens) }
                        } else if model.hasLooked {
                            Text(
                                activity == nil
                                    ? "Its transcript cannot be read\(subagent.isRunning ? " yet" : ""). Shown is what its hooks reported: its tool calls and times, with no tokens."
                                    : "Its transcript has no token counts\(subagent.isRunning ? " yet" : "").")
                                .foregroundStyle(Color.part(.faintText, on: .center))
                                .padding(.top, Self.sectionSpacing)
                        }
                        if let prompt = activity?.prompt {
                            section("Prompt") { self.prompt(prompt, query) }
                                .background(mark(.prompt))
                                .id(SubagentModel.Place.prompt)
                        }
                        calls(subagent, activity, query)
                        if !model.report.isEmpty {
                            caption(subagent.isRunning ? "Latest reply" : "Final report")
                                .padding(.top, Self.sectionSpacing)
                            ForEach(Array(model.report.enumerated()), id: \.offset) { index, block in
                                ParsedMarkdownView(blocks: [block], font: model.font, codeFont: model.codeFont, found: query)
                                    .textSelection(.enabled)
                                    .background(mark(.block(index)))
                                    .padding(.top, index == 0 ? 6 : 12)
                                    .id(SubagentModel.Place.block(index))
                            }
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.scrolls) {
                    guard let place = model.current else { return }
                    withAnimation(.easeOut(duration: 0.15)) { reader.scrollTo(place, anchor: .center) }
                }
            }
        }
        .font(font)
        .background(model.background)
        .environment(\.surface, .center)
    }

    private static let sectionSpacing: CGFloat = 18

    /// What sets off the place Find is at from the others it marked.
    private func mark(_ place: SubagentModel.Place) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(model.current == place ? Color.part(.accent, on: .center).opacity(0.16) : Color.clear)
            .padding(.horizontal, -4)
            .padding(.vertical, -2)
    }

    private func caption(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.part(.faintText, on: .center))
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            caption(title)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, Self.sectionSpacing)
    }

    /// What it is and how it stands: type, model, how long, how many calls.
    private func header(_ subagent: Agent.Subagent, _ activity: SubagentActivity?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            caption("Subagent · \(model.agentTitle)")
            Text(subagent.title)
                .font(Font(NSFont.systemFont(ofSize: model.font.pointSize + 2, weight: .medium) as CTFont))
                .foregroundStyle(Color.part(.text, on: .center))
                .textSelection(.enabled)
            HStack(spacing: 6) {
                Text(subagent.isRunning ? "Running" : "Done")
                    .foregroundStyle(subagent.isRunning ? Color.part(.working, on: .center) : Color.part(.secondaryText, on: .center))
                ElapsedTime(since: subagent.started, until: subagent.ended)
                if let subtitle = subagent.subtitle {
                    Text("·")
                    Text(subtitle).lineLimit(1)
                }
                let count = max(subagent.toolCount, activity?.calls.count ?? 0)
                if count > 0 {
                    Text("·")
                    Text(count == 1 ? "1 tool call" : "\(count) tool calls").monospacedDigit()
                }
            }
            .foregroundStyle(Color.part(.faintText, on: .center))
        }
    }

    private func tokens(_ tokens: TranscriptTokens) -> some View {
        let total = tokens.total
        let figures = [
            ("Input", total.input, "Read as new: neither from the cache nor written to it"),
            ("Output", total.output, "What it wrote"),
            ("Cache read", total.cacheRead, "Read from the cache"),
            ("Cache write", total.cacheWrite, "Written to the cache"),
            ("Largest context", tokens.largestContext, "The most any one of its replies read"),
        ]
        return HStack(alignment: .top, spacing: 28) {
            ForEach(figures, id: \.0) { name, count, help in
                VStack(alignment: .leading, spacing: 2) {
                    Text(count.formatted())
                        .font(Font(NSFont.monospacedDigitSystemFont(ofSize: model.font.pointSize + 2, weight: .medium) as CTFont))
                        .foregroundStyle(Color.part(.text, on: .center))
                        .textSelection(.enabled)
                    Text(name).foregroundStyle(Color.part(.faintText, on: .center))
                }
                .fixedSize()
                .help(help)
            }
        }
    }

    @ViewBuilder
    private func prompt(_ prompt: String, _ query: SearchQuery?) -> some View {
        let isLong = prompt.count > 1200 || prompt.split(separator: "\n", omittingEmptySubsequences: false).count > Self.promptLines
        // Shown whole while Find looks through it: the words may be in the fold.
        Text(FoundWords.mark(prompt, query))
            .lineLimit(isLong && !showsWholePrompt && query == nil ? Self.promptLines : nil)
            .lineSpacing(4)
            .foregroundStyle(Color.part(.text, on: .center))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        if isLong, query == nil {
            Button(showsWholePrompt ? "Show less" : "Show all") { showsWholePrompt.toggle() }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.secondaryText, on: .center))
        }
    }

    /// Its tool calls in order, each a row of the tab's list.
    @ViewBuilder
    private func calls(_ subagent: Agent.Subagent, _ activity: SubagentActivity?, _ query: SearchQuery?) -> some View {
        let calls = model.calls
        if !calls.isEmpty {
            // The hooks keep only the latest calls of a subagent that made many.
            let fromHooks = activity?.calls.isEmpty != false
            caption(fromHooks && subagent.toolCount > calls.count ? "Tool calls · the latest \(calls.count) of \(subagent.toolCount)" : "Tool calls")
                .padding(.top, Self.sectionSpacing)
                .padding(.bottom, 3)
            ForEach(calls) { call in
                SubagentCallRow(call: call, font: codeFont, width: model.codeFont.pointSize * 7, found: query)
                    .background(mark(.call(call.id)))
                    .id(SubagentModel.Place.call(call.id))
            }
        } else if model.hasLooked {
            Text(subagent.isRunning ? "No tool calls yet." : "It made no tool calls.")
                .foregroundStyle(Color.part(.faintText, on: .center))
                .padding(.top, Self.sectionSpacing)
        }
    }
}

/// One tool call: when, what, and a button that copies it.
private struct SubagentCallRow: View {
    let call: SubagentActivity.Call
    let font: Font
    /// The room the time takes.
    let width: CGFloat
    var found: SearchQuery?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(call.date.map { $0.formatted(date: .omitted, time: .standard) } ?? "")
                .foregroundStyle(Color.part(.faintText, on: .center))
                .frame(width: width, alignment: .leading)
            if call.failed {
                IconView(.dismissCircleFilled, size: 12)
                    .foregroundStyle(Color.part(.blocked, on: .center))
                    .help("Failed")
            }
            Text(FoundWords.mark(call.name, found))
                .foregroundStyle(call.failed ? Color.part(.blocked, on: .center) : Color.part(.text, on: .center))
                .fixedSize()
            if let detail = call.detail {
                Text(FoundWords.mark(detail, found))
                    .foregroundStyle(Color.part(.secondaryText, on: .center))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(detail)
            }
            Spacer(minLength: 4)
            CopyButton(text: call.input ?? call.detail ?? call.name, help: call.input == nil && call.detail == nil ? "Copy the tool's name" : "Copy what it was called with")
        }
        .font(font)
        .monospacedDigit()
        .textSelection(.enabled)
        .padding(.vertical, 3)
    }
}

/// A small button that copies a text, and shows for a moment that it did.
struct CopyButton: View {
    let text: String
    var help = "Copy"
    @State private var copied = false
    @State private var isHovered = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
        } label: {
            IconView(copied ? .checkmark : .copy, size: 13)
                .foregroundStyle(copied ? Color.part(.added, on: .center) : Color.part(isHovered ? .text : .faintText, on: .center))
                .frame(width: 20, height: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.part(.text, on: .center).opacity(isHovered ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(copied ? "Copied" : help)
        .accessibilityLabel(help)
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            copied = false
        }
    }
}
