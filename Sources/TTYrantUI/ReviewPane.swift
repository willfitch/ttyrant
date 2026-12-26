import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What a review tab shows: one agent turn, every file it changed, and
/// whether the user has looked it over. It follows the turn while the
/// agent is there, so a running turn's changes come in as they are made.
@MainActor
@Observable
final class ReviewModel {
    /// The agent's pane, as the hooks name it, and the turn's number there.
    /// Another pane that resumes the session takes the turn over.
    private(set) var agentPane: String
    private(set) var turnID: Int
    /// The turn as last known: from the agent while there is one, else as saved.
    private(set) var turn: Agent.Turn
    /// The agent's name when the tab opened.
    let agentTitle: String
    /// Each file's change and its colored tokens, by `key(root:path:)`.
    private(set) var diffs: [String: GitDiff] = [:]
    private(set) var tokens: [String: [Int: [CodeToken]]] = [:]
    /// The repositories whose snapshots git has since pruned: their
    /// changes can no longer be shown.
    private(set) var missing: Set<String> = []
    /// Whether the diffs have been read once. Until then no file has its place.
    private(set) var hasLoaded = false
    /// The files folded away, by key.
    var folded: Set<String> = [] {
        didSet {
            if let file = cursor?.file, folded.contains(file) { cursor = nil }
        }
    }
    /// The file to bring into view, and the one last brought there.
    var scrollTarget: String?
    private(set) var current: Int?

    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont(name: "Monaco", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    var codeColors = CodeColors(Appearance())
    var wraps = true
    var colorsSyntax = true
    var background = Color.black

    /// The comment being written: on a line, or in place of one written before.
    var draft: Draft?
    var draftText = ""
    struct Draft: Equatable {
        var root: String
        var path: String
        var line: GitDiff.Line
        /// The comment being changed; nil for a new one.
        var editing: UUID?
    }
    /// Whether sending comments to Claude also submits them.
    var submitsComments = false

    @ObservationIgnored private weak var store: AgentStore?
    /// Called once the user has removed the turn from the Agents panel.
    @ObservationIgnored var onRemoved: () -> Void = {}
    /// Pastes text into the agent's pane, pressing Return after it when
    /// asked to; false when the pane is gone.
    @ObservationIgnored var send: (_ text: String, _ submits: Bool) -> Bool = { _, _ in false }
    /// The working tree each repository's diffs were read against.
    @ObservationIgnored private var loadedAfter: [String: String] = [:]
    @ObservationIgnored private var loading = 0

    /// The most files a review reads diffs for.
    nonisolated static let fileLimit = 300

    init(agentPane: String, turn: Agent.Turn, agentTitle: String, store: AgentStore?) {
        self.agentPane = agentPane
        turnID = turn.id
        self.turn = turn
        self.agentTitle = agentTitle
        self.store = store
        observe()
        load()
        refreshReverts()
    }

    nonisolated static func key(root: String, path: String) -> String { root + "\n" + path }

    /// Every file of the turn in the order shown, with its repository.
    var files: [(part: Agent.Turn.Part, file: GitSnapshot.File)] {
        turn.parts.flatMap { part in (part.files ?? []).map { (part, $0) } }
    }

    /// The pane that holds the turn and the turn as it is there: told by its
    /// session and start, as a new Claude numbers its turns from one again.
    private var held: (pane: String, turn: Agent.Turn)? {
        guard let store else { return nil }
        func find(_ agent: Agent) -> (String, Agent.Turn)? {
            agent.turns.first { $0.sessionID == turn.sessionID && Self.isSame($0.started, turn.started) }
                .map { (agent.paneID, $0) }
        }
        return store.roster[agentPane].flatMap(find)
            ?? (turn.sessionID == nil ? nil : store.roster.agents.lazy.compactMap(find).first)
    }
    private var live: Agent.Turn? { held?.turn }

    /// Whether two starts are one turn's: a saved turn keeps whole seconds.
    private static func isSame(_ a: Date, _ b: Date) -> Bool {
        let (a, b) = (a.timeIntervalSince1970, b.timeIntervalSince1970)
        return a == b || a.rounded(.down) == b.rounded(.down) && (a == a.rounded(.down) || b == b.rounded(.down))
    }

    private var isRemoved: Bool {
        store?.removedTurns.contains(.init(pane: agentPane, session: turn.sessionID, started: turn.started)) == true
    }

    /// Looks again whenever the agents change, while the turn is still known.
    private func observe() {
        withObservationTracking {
            _ = live
            _ = store?.removedTurns
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.isRemoved { return self.onRemoved() }
                self.sync()
                self.observe()
            }
        }
    }

    private func sync() {
        if isSessionOpen { isResuming = false }
        guard let held else { return }
        if agentPane != held.pane { agentPane = held.pane }
        if turnID != held.turn.id { turnID = held.turn.id }
        guard held.turn != turn else { return }
        turn = held.turn
        refreshMatches()
        load()
        refreshReverts()
    }

    func toggleReviewed() {
        let reviewed = !turn.reviewed
        turn.reviewed = reviewed
        if live != nil {
            store?.mark(turn: turnID, reviewed: reviewed, paneID: agentPane)
        } else if let session = turn.sessionID {
            // Its agent is gone: the turn is marked where it is saved.
            store?.markSaved(session: session, turn: turn.started, reviewed: reviewed)
        }
    }

    // MARK: Resuming

    /// Resumes the turn's session in a new tab; false when it can't be.
    @ObservationIgnored var resume: (_ session: String) async -> Bool = { _ in false }
    /// Set from a click on Resume until Claude has the session, so a second
    /// click does not start another on it.
    private(set) var isResuming = false

    /// Whether a pane's Claude is in the turn's session now.
    private var isSessionOpen: Bool {
        store?.roster.agents.contains { $0.sessionID == turn.sessionID } == true
    }

    /// Whether the turn's session is closed, and known, so it can be resumed.
    var canResume: Bool { turn.sessionID != nil && store != nil && !isSessionOpen }

    func resumeSession() {
        guard canResume, !isResuming, let session = turn.sessionID else { return }
        isResuming = true
        Task {
            // Claude may still fail to start: then it can be tried again.
            if await resume(session) { try? await Task.sleep(for: .seconds(20)) }
            isResuming = false
        }
    }

    // MARK: Finding

    /// Somewhere text can be found; also the id of its view.
    enum Place: Hashable {
        case prompt
        case message
        /// A file's path, by its key.
        case path(String)
        /// A line of a file's diff, by the file's key and the line's id.
        case line(String, Int)
        /// A comment, with its file's key.
        case comment(String, UUID)

        /// The file it is in, by key.
        var file: String? {
            switch self {
            case .prompt, .message: nil
            case .path(let key), .line(let key, _), .comment(let key, _): key
            }
        }
    }

    private(set) var isFinding = false
    /// Goes up each time Find is asked for, to give its field the keyboard,
    /// and as it closes.
    private(set) var findCount = 0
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
    /// Where the text is, in the order shown.
    private(set) var matches: [Place] = []
    /// The match Find is at, and a count that goes up with each move to one.
    private(set) var match: Place?
    private(set) var matchCount = 0

    /// How many lines of a file are made together.
    static let chunkSize = 40

    /// A file's lines in chunks, by index.
    static func chunks(of diff: GitDiff) -> [Range<Int>] {
        stride(from: 0, to: diff.lines.count, by: chunkSize).map { $0..<min($0 + chunkSize, diff.lines.count) }
    }

    static func isShown(_ comment: ReviewComment, on line: GitDiff.Line) -> Bool {
        line.kind != .hunk && comment.isOn(line: line.new, old: line.old)
    }

    /// The lines of a file, by id, that are made wherever the view is: those
    /// with a comment, as only the view knows its height, the one a comment is
    /// being written on, and those to scroll to: the match Find is at, `sought` and `also`.
    func keptLines(root: String, path: String, comments: [ReviewComment], also: Place? = nil) -> Set<Int> {
        let key = Self.key(root: root, path: path)
        var kept: Set<Int> = []
        if !comments.isEmpty {
            for line in diffs[key]?.lines ?? [] where comments.contains(where: { Self.isShown($0, on: line) }) { kept.insert(line.id) }
        }
        if let draft, draft.root == root, draft.path == path { kept.insert(draft.line.id) }
        for case .line(key, let id)? in [match, also, sought] { kept.insert(id) }
        return kept
    }

    /// What is marked: nil while nothing is looked for.
    var found: SearchQuery? { isFinding && !findText.isEmpty ? SearchQuery(phrase: findText, options: findOptions) : nil }

    private func findAnew() {
        match = nil
        refreshMatches()
        if !matches.isEmpty { go(to: 0) }
    }

    func startFinding() {
        isFinding = true
        findCount += 1
        refreshMatches()
    }

    func stopFinding() {
        isFinding = false
        match = nil
        matches = []
        // SwiftUI can draw while the first line is about to take effect, and
        // then misses that it did: the bar stays. This has it look again.
        findCount += 1
    }

    /// Goes to the next match or the one before, round from end to end.
    func stepMatch(_ offset: Int) {
        guard isFinding else { return startFinding() }
        guard !matches.isEmpty else { return }
        let at = match.flatMap(matches.firstIndex)
        go(to: at.map { ($0 + offset + matches.count) % matches.count } ?? (offset > 0 ? 0 : matches.count - 1))
    }

    private func go(to index: Int) {
        let place = matches[index]
        // A folded file's name shows; the rest of it does not.
        if let file = place.file, place != .path(file) { folded.remove(file) }
        match = place
        matchCount += 1
    }

    /// Looks through the turn anew: the files' rows are made only as they
    /// come into view, so the views cannot be asked.
    private func refreshMatches() {
        guard let found else { return matches = [] }
        // For the whole turn, as a terminal's Find has.
        let end = Date(timeIntervalSinceNow: 1)
        var places: [Place] = []
        if found.isIn(turn.prompt, until: end) { places.append(.prompt) }
        for (part, file) in files {
            let key = Self.key(root: part.root, path: file.path)
            if found.isIn(file.path, until: end) { places.append(.path(key)) }
            var left = comments(root: part.root, path: file.path)
            for line in diffs[key]?.lines ?? [] where line.kind != .hunk {
                if line.kind != .note, found.isIn(line.text, until: end) { places.append(.line(key, line.id)) }
                guard !left.isEmpty else { continue }
                let on = left.filter { $0.isOn(line: line.new, old: line.old) }
                places += on.filter { found.isIn($0.text, until: end) }.map { .comment(key, $0.id) }
                left.removeAll { comment in on.contains { $0.id == comment.id } }
            }
            places += left.filter { found.isIn($0.text, until: end) }.map { .comment(key, $0.id) }
        }
        if let message = turn.message, found.isIn(message, until: end) { places.append(.message) }
        matches = places
        if let match, !places.contains(match) { self.match = nil }
    }

    // MARK: Comments

    /// Every comment on the turn's lines, sent or not, oldest first.
    var comments: [ReviewComment] { turn.comments ?? [] }
    /// The comments not yet sent to Claude.
    var unsent: [ReviewComment] { comments.filter(\.isUnsent) }
    /// The comments typed into Claude's prompt, waiting for the user to submit it.
    var typed: [ReviewComment] { comments.filter { $0.sent == nil && $0.typed != nil } }

    /// The latest word for Claude of a file reverted or put back.
    func note(root: String, path: String) -> ReviewComment? {
        comments.last { $0.action != nil && $0.root == root && $0.path == path }
    }

    /// The comments on a file's lines, leaving out word of reverts.
    func comments(root: String, path: String) -> [ReviewComment] {
        comments.filter { $0.root == root && $0.path == path && $0.action == nil }
    }

    /// Opens a box to write a comment on a line, in place of any open one.
    func startComment(root: String, path: String, on line: GitDiff.Line) {
        draft = Draft(root: root, path: path, line: line)
        draftText = ""
    }

    /// Opens a comment written before to change it.
    func edit(_ comment: ReviewComment, on line: GitDiff.Line) {
        draft = Draft(root: comment.root, path: comment.path, line: line, editing: comment.id)
        draftText = comment.text
    }

    func cancelDraft() {
        draft = nil
        draftText = ""
    }

    /// Keeps the comment written; an emptied one is removed. A changed
    /// comment waits to be sent again.
    func saveDraft() {
        guard let draft else { return }
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = comments
        if let id = draft.editing, let index = changed.firstIndex(where: { $0.id == id }) {
            if text.isEmpty {
                changed.remove(at: index)
            } else if changed[index].text != text {
                changed[index].text = text
                changed[index].sent = nil
                changed[index].typed = nil
            }
        } else if !text.isEmpty {
            let line = draft.line
            let sign = line.kind == .added ? "+" : line.kind == .deleted ? "-" : isOutsideDiff(draft) ? "" : " "
            changed.append(
                ReviewComment(
                    root: draft.root, path: draft.path, line: line.kind == .deleted ? nil : line.new,
                    oldLine: line.kind == .added ? nil : line.old, code: line.text, sign: sign, text: text))
        }
        cancelDraft()
        update(changed)
    }

    /// Whether the line written on shows only because its file is shown whole:
    /// no change is as near as the context git gives.
    private func isOutsideDiff(_ draft: Draft) -> Bool {
        let key = Self.key(root: draft.root, path: draft.path)
        guard whole.contains(key), let lines = diffs[key]?.lines, lines.indices.contains(draft.line.id) else { return false }
        let context = GitDiff.Options().contextLines
        return !lines[max(draft.line.id - context, 0)...min(draft.line.id + context, lines.count - 1)].contains { $0.kind == .added || $0.kind == .deleted }
    }

    func remove(_ comment: ReviewComment) {
        if draft?.editing == comment.id { cancelDraft() }
        update(comments.filter { $0.id != comment.id })
    }

    /// Whether the comments can go to Claude now.
    enum SendState: Equatable {
        case ready
        /// No Claude runs in the agent's pane any longer.
        case gone
        /// Claude is working, or asking for a permission.
        case busy
    }

    var sendState: SendState {
        guard let agent = store?.roster[agentPane] else { return .gone }
        return agent.state == .working || agent.state == .blocked ? .busy : .ready
    }

    /// Types every unsent comment into the agent's pane as one prompt. Sent
    /// when it is submitted too; otherwise typed, until the agent's next
    /// prompt shows whether the user sent them. A turn the agent no longer
    /// holds cannot be told of its next prompt, so its comments count as sent.
    /// False when nothing went.
    @discardableResult func sendComments() -> Bool {
        let waiting = unsent
        guard !waiting.isEmpty, sendState == .ready, send(ReviewComment.prompt(waiting), submitsComments) else { return false }
        let now = Date()
        let ids = Set(waiting.map(\.id))
        let settled = submitsComments || live == nil
        update(comments.map { comment in
            var comment = comment
            if ids.contains(comment.id) {
                if settled { comment.sent = now } else { comment.typed = now }
            }
            return comment
        })
        return true
    }

    /// Sends the comments with the one being written, which is kept even when
    /// Claude cannot take them now.
    @discardableResult func saveAndSend() -> Bool {
        if draft != nil { saveDraft() }
        return sendComments()
    }

    /// The user cleared the typed prompt: the comments wait to be sent again.
    func markUnsent() {
        update(comments.map { comment in
            var comment = comment
            if comment.sent == nil { comment.typed = nil }
            return comment
        })
    }

    /// Puts the unsent comments on the clipboard as the prompt Send types,
    /// leaving them unsent.
    func copyComments() {
        let waiting = unsent
        guard !waiting.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ReviewComment.prompt(waiting), forType: .string)
    }

    private func update(_ changed: [ReviewComment]) {
        turn.comments = changed.isEmpty ? nil : changed
        refreshMatches()
        if live != nil {
            store?.set(comments: changed, turn: turnID, paneID: agentPane)
        } else if let session = turn.sessionID {
            // Its agent is gone: the comments are kept where the turn is saved.
            store?.saveComments(changed, session: session, turn: turn.started)
        }
    }

    /// Whether every file is folded away.
    var isAllFolded: Bool {
        let keys = files.map { Self.key(root: $0.part.root, path: $0.file.path) }
        return !keys.isEmpty && keys.allSatisfy(folded.contains)
    }

    /// Folds every file away, or opens them all when they are.
    func toggleAllFolded() {
        folded = isAllFolded ? [] : Set(files.map { Self.key(root: $0.part.root, path: $0.file.path) })
    }

    func toggleFolded(_ key: String) {
        if folded.contains(key) { folded.remove(key) } else { folded.insert(key) }
    }

    /// Where the view is, for `step`. Not observed: it is only asked then.
    @ObservationIgnored var view = ViewPlace() {
        didSet {
            if view != oldValue { refreshMarked() }
        }
    }

    struct ViewPlace: Equatable {
        /// Where each file starts in the whole of the review, by key.
        var tops: [String: CGFloat] = [:]
        /// How far down the review is scrolled, how tall it is, and how much of it shows.
        var offset: CGFloat = 0
        var whole: CGFloat = 0
        var height: CGFloat = 0
    }

    /// When a file was last gone to: the scroll there takes a moment.
    @ObservationIgnored private var shown: ContinuousClock.Instant?

    /// Whether the view is at the file last gone to, or on its way there. One
    /// near the end of the review cannot come up to the top.
    private func isAtCurrent(_ keys: [String]) -> Bool {
        guard let current, keys.indices.contains(current) else { return false }
        if let shown, .now - shown < .milliseconds(400) { return true }
        guard let top = view.tops[keys[current]] else { return true }
        return abs(view.offset - max(min(top, view.whole - view.height), 0)) < 2
    }

    /// The file the keys work on, by key, which the view marks: the one whose
    /// lines they move between, else the one at the
    /// top of the screen, or the one last gone to where that cannot come up
    /// to it. Nil above the first file.
    private(set) var marked: String?

    private func refreshMarked() {
        let keys = files.map { Self.key(root: $0.part.root, path: $0.file.path) }
        let now = if let file = cursor?.file { file } else if let current, isAtCurrent(keys) { keys[current] } else { keys.last { view.tops[$0].map { $0 <= view.offset + 1 } ?? false } }
        if marked != now { marked = now }
    }

    /// Picks the marked file to revert, or no longer; false when it cannot be.
    func toggleMarkedSelected() -> Bool {
        guard let marked, revertStates[marked] == .ready, !isReverting else { return false }
        select(marked, !selected.contains(marked))
        return true
    }

    // MARK: Moving between lines

    /// The line the keys are at, once they move between a file's lines; nil while they move between files.
    private(set) var cursor: Place? {
        didSet {
            if cursor == nil { sought = nil }
            if cursor?.file != oldValue?.file { refreshMarked() }
        }
    }
    /// The line the keys are at, and where it is in the scroll view, while it is made. Not observed: it changes at every scroll.
    @ObservationIgnored var cursorFrame: (place: Place, rect: CGRect)?
    /// The chunks whose lines the view has made, by their first line. Not observed: only the tests ask.
    @ObservationIgnored var madeChunks: Set<Place> = []
    /// The cursor's line while it is too far from the screen to be made. Apart
    /// from `cursor`, so that a step does not draw every file again.
    var sought: Place?

    /// Whether the cursor can be at a line: one of the file, not what git says between them.
    private static func isCode(_ line: GitDiff.Line) -> Bool { line.kind != .hunk && line.kind != .note }

    private func isAtLine(_ place: Place) -> Bool {
        guard case .line(let key, let id) = place, let lines = diffs[key]?.lines else { return false }
        return lines.indices.contains(id) && Self.isCode(lines[id])
    }

    /// Goes into the marked file's lines: to the first past `top`, the line
    /// at the top of the screen, when that is in the file. False when it has none.
    func enterLines(below top: Place?) -> Bool {
        guard cursor == nil, let marked, !folded.contains(marked), let lines = diffs[marked]?.lines else { return false }
        var start = 0
        if case .line(marked, let id)? = top { start = id + 1 }
        guard let line = lines.dropFirst(start).first(where: Self.isCode) ?? lines.last(where: Self.isCode) else { return false }
        cursor = .line(marked, line.id)
        return true
    }

    func leaveLines() { cursor = nil }

    /// Goes to the next line of code of the file, or the one before.
    private func stepLine(_ offset: Int) {
        guard case .line(let key, let id)? = cursor, let lines = diffs[key]?.lines else { return }
        let next = offset > 0 ? lines.dropFirst(id + 1).first(where: Self.isCode) : lines.prefix(id).last(where: Self.isCode)
        if let next { cursor = .line(key, next.id) }
    }

    /// Opens a box to comment on the line the keys are at; false when they are at none.
    func commentAtCursor() -> Bool {
        guard case .line(let key, let id)? = cursor, let line = diffs[key]?.lines[id],
            let item = files.first(where: { Self.key(root: $0.part.root, path: $0.file.path) == key })
        else { return false }
        startComment(root: item.part.root, path: item.file.path, on: line)
        return true
    }

    // MARK: Moving between files

    /// Goes to the next file, or back to the start of the one at the top of
    /// the screen and then to the one before it. Among lines, to the next or the one before.
    func step(_ offset: Int) {
        if cursor != nil { return stepLine(offset) }
        let keys = files.map { Self.key(root: $0.part.root, path: $0.file.path) }
        let next: Int? =
            if let current, isAtCurrent(keys) { current + offset }
            else if offset > 0 { keys.firstIndex { view.tops[$0].map { $0 > view.offset + 1 } ?? true } }
            else { keys.lastIndex { view.tops[$0].map { $0 < view.offset - 1 } ?? false } }
        guard let next, keys.indices.contains(next) else { return }
        show(keys[next])
    }

    func show(_ key: String) {
        current = files.firstIndex { Self.key(root: $0.part.root, path: $0.file.path) == key }
        shown = .now
        cursor = nil
        folded.remove(key)
        scrollTarget = key
        refreshMarked()
    }

    /// Reads the diffs of every repository whose working tree has moved on
    /// since they were last read. A running turn not yet looked at mid-way
    /// is read against the working tree as it is now.
    func load(force: Bool = false) {
        let parts = turn.parts.filter { part in
            guard part.files?.isEmpty == false else { return false }
            return force || part.after == nil || loadedAfter[part.root] != part.after
        }
        guard !parts.isEmpty else {
            if loading == 0 { hasLoaded = true }
            return
        }
        loading += 1
        let generation = loading
        let colorsSyntax = colorsSyntax
        let whole = whole
        Task.detached(priority: .userInitiated) { [weak self] in
            var found: [(String, String?, GitDiff, [Int: [CodeToken]])] = []
            var budget = ReviewModel.fileLimit
            var gone: Set<String> = []
            for part in parts {
                if let saved = part.after, !GitSnapshot.exists(part.before, in: part.root) || !GitSnapshot.exists(saved, in: part.root) {
                    gone.insert(part.root)
                    continue
                }
                guard let after = part.after ?? GitSnapshot.take(in: part.root) else { continue }
                let files = (part.files ?? []).prefix(budget)
                budget -= files.count
                let diffs = GitSnapshot.diffs(of: files.map(\.path), from: part.before, to: after, in: part.root)
                for file in files {
                    let isWhole = whole.contains(ReviewModel.key(root: part.root, path: file.path))
                    let diff = (isWhole ? GitSnapshot.wholeFile(file.path, from: part.before, to: after, in: part.root) : diffs[file.path]) ?? GitDiff()
                    let language = colorsSyntax ? CodeLanguage.forPath(file.path) : nil
                    found.append(
                        (ReviewModel.key(root: part.root, path: file.path), part.after, diff, language.map(diff.tokens) ?? [:]))
                }
                if let settled = part.after { found.append((part.root, settled, GitDiff(), [:])) }
            }
            await self?.loaded(found, missing: gone, whole: whole, generation: generation)
        }
    }

    private func loaded(
        _ found: [(String, String?, GitDiff, [Int: [CodeToken]])], missing gone: Set<String>, whole: Set<String>, generation: Int
    ) {
        guard generation == loading else { return }
        hasLoaded = true
        if missing != gone { missing = gone }
        for (key, after, diff, tokens) in found {
            if !key.contains("\n") {
                // A repository's marker: its diffs were read against `after`.
                if let after { loadedAfter[key] = after }
                continue
            }
            // Asked for the other way since: that read has it.
            if whole.contains(key) != self.whole.contains(key) { continue }
            if diffs[key] != diff { diffs[key] = diff }
            self.tokens[key] = tokens
        }
        if let cursor, !isAtLine(cursor) { self.cursor = nil }
        refreshMatches()
    }

    // MARK: Whole files

    /// The files shown whole, not only around their changes, by key.
    private(set) var whole: Set<String> = []

    /// Shows the marked file whole, or only its changes again. False when it
    /// cannot. `placing` runs as the lines change: it is given the file and
    /// where each of its old lines has gone, and is to keep the view in place.
    func toggleWhole(placing: @escaping @MainActor (_ key: String, _ moved: (Int) -> Int?) -> () -> Void) -> Bool {
        guard draft == nil, let key = marked, !folded.contains(key), diffs[key]?.lines.contains(where: Self.isCode) == true,
            let item = files.first(where: { Self.key(root: $0.part.root, path: $0.file.path) == key })
        else { return false }
        let isWhole = !whole.contains(key)
        if isWhole { whole.insert(key) } else { whole.remove(key) }
        let (part, path, colorsSyntax) = (item.part, item.file.path, colorsSyntax)
        Task.detached(priority: .userInitiated) { [weak self] in
            let after = part.after ?? GitSnapshot.take(in: part.root)
            let diff = after.flatMap {
                isWhole
                    ? GitSnapshot.wholeFile(path, from: part.before, to: $0, in: part.root)
                    : GitSnapshot.diff(of: path, from: part.before, to: $0, in: part.root)
            }
            let tokens = diff.flatMap { diff in (colorsSyntax ? CodeLanguage.forPath(path) : nil).map(diff.tokens) } ?? [:]
            await self?.show(diff, tokens, of: key, isWhole: isWhole, placing: placing)
        }
        return true
    }

    private func show(
        _ diff: GitDiff?, _ tokens: [Int: [CodeToken]], of key: String, isWhole: Bool,
        placing: @MainActor (_ key: String, _ moved: (Int) -> Int?) -> () -> Void
    ) {
        guard whole.contains(key) == isWhole else { return }
        guard let diff, let old = diffs[key] else {
            // Git could not tell: it stays as it is shown.
            if isWhole { whole.remove(key) } else { whole.insert(key) }
            return
        }
        // A box opened since is on a line by its place among those shown.
        if let draft, Self.key(root: draft.root, path: draft.path) == key, let to = Self.line(draft.line, in: diff) { self.draft?.line = diff.lines[to] }
        let place = placing(key) { old.lines.indices.contains($0) ? Self.line(old.lines[$0], in: diff) : nil }
        let cursorLine: Int? = if case .line(key, let id)? = cursor { Self.line(old.lines[id], in: diff) } else { nil }
        let matchLine: Int? = if case .line(key, let id)? = match { Self.line(old.lines[id], in: diff) } else { nil }
        diffs[key] = diff
        self.tokens[key] = tokens
        if let cursorLine { cursor = .line(key, cursorLine) }
        if let matchLine { match = .line(key, matchLine) }
        if let cursor, !isAtLine(cursor) { self.cursor = nil }
        refreshMatches()
        place()
    }

    /// Where a line is in another diff of its file: the same one, else the nearest.
    private static func line(_ line: GitDiff.Line, in diff: GitDiff) -> Int? {
        if isCode(line), let same = diff.lines.firstIndex(where: { isCode($0) && $0.new == line.new && $0.old == line.old }) { return same }
        guard let number = line.new ?? line.old else { return diff.lines.firstIndex(where: isCode) }
        return diff.lines.indices.filter { isCode(diff.lines[$0]) }
            .min { abs((diff.lines[$0].new ?? diff.lines[$0].old ?? 0) - number) < abs((diff.lines[$1].new ?? diff.lines[$1].old ?? 0) - number) }
    }

    // MARK: Reverting

    /// What can be done with each file, by key: revert it, put it back, or
    /// nothing and why. A file not here is still being looked at.
    private(set) var revertStates: [String: TurnRevert.State] = [:]
    /// The files picked to revert together, by key.
    var selected: Set<String> = []
    /// Set while files are being written.
    private(set) var isReverting = false
    @ObservationIgnored private var lookingAtReverts = 0

    /// Every turn of every agent begun after this one: a file one of them
    /// changed is reverted there first.
    private var later: [TurnRevert.Later] {
        guard let roster = store?.roster else { return [] }
        return roster.agents.flatMap { agent in
            agent.turns.filter { $0.started > turn.started }.map { other in
                TurnRevert.Later(
                    name: agent.paneID == agentPane ? "turn \(other.id)" : "turn \(other.id) of \(agent.title)", turn: other)
            }
        }
    }

    /// Looks again at what each file allows: git is asked, off the main thread.
    func refreshReverts() {
        lookingAtReverts += 1
        let generation = lookingAtReverts
        let parts = turn.parts.filter { $0.files?.isEmpty == false }
        let running = turn.isRunning
        let later = later
        Task.detached(priority: .utility) { [weak self] in
            var found: [String: TurnRevert.State] = [:]
            for part in parts {
                for (path, state) in TurnRevert.states(of: part, running: running, later: later) {
                    found[ReviewModel.key(root: part.root, path: path)] = state
                }
            }
            await self?.lookedAtReverts(found, generation: generation)
        }
    }

    private func lookedAtReverts(_ found: [String: TurnRevert.State], generation: Int) {
        guard generation == lookingAtReverts else { return }
        if revertStates != found { revertStates = found }
        let still = selected.filter { found[$0] == .ready }
        if still != selected { selected = still }
    }

    /// The files that can be reverted now, by key.
    var revertable: [String] {
        files.map { ReviewModel.key(root: $0.part.root, path: $0.file.path) }.filter { revertStates[$0] == .ready }
    }

    var isAllSelected: Bool { !revertable.isEmpty && Set(revertable).isSubset(of: selected) }

    func toggleSelectAll() {
        selected = isAllSelected ? [] : Set(revertable)
    }

    func select(_ key: String, _ isSelected: Bool) {
        if isSelected { selected.insert(key) } else { selected.remove(key) }
    }

    /// Asks, listing the files and the turn's changes that stay, then reverts.
    func confirmRevert(_ keys: Set<String>) {
        let chosen = files.filter { keys.contains(ReviewModel.key(root: $0.part.root, path: $0.file.path)) }
            .filter { revertStates[ReviewModel.key(root: $0.part.root, path: $0.file.path)] == .ready }
        guard !chosen.isEmpty, !isReverting else { return }
        let kept = files.filter { item in
            let key = ReviewModel.key(root: item.part.root, path: item.file.path)
            if keys.contains(key) { return false }
            if case .reverted = revertStates[key] { return false }
            return true
        }
        let alert = NSAlert()
        alert.icon = Self.revertIcon
        alert.messageText =
            chosen.count == 1 ? "Revert \((chosen[0].file.path as NSString).lastPathComponent)?" : "Revert \(chosen.count) files?"
        alert.informativeText = ""
        alert.accessoryView = revertDetails(chosen: chosen.map(\.file.path), kept: kept.map(\.file.path))
        alert.addButton(withTitle: "Revert")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        write(chosen, putBack: false)
    }

    /// Puts the turn's version of a reverted file back.
    func putBack(root: String, path: String) {
        guard let item = files.first(where: { $0.part.root == root && $0.file.path == path }), !isReverting else { return }
        write([item], putBack: true)
    }

    /// A revert's icon in place of the app's, which a build run from the
    /// package does not have.
    static var revertIcon: NSImage {
        let arrow = Icon.undoBold.image(size: 32, color: .white)
        let image = NSImage(size: NSSize(width: 56, height: 56), flipped: false) { rect in
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: rect).fill()
            arrow.draw(in: rect.insetBy(dx: 12, dy: 12))
            return true
        }
        image.accessibilityDescription = "Revert"
        return image
    }

    /// The confirmation's body: bold headings, the files in the code font
    /// in a box that scrolls once it is tall, and the rest smaller.
    private func revertDetails(chosen: [String], kept: [String]) -> NSView {
        let width: CGFloat = 360
        func label(_ text: String, _ font: NSFont, _ color: NSColor = .labelColor) -> NSView {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font
            field.textColor = color
            field.preferredMaxLayoutWidth = width
            field.isSelectable = false
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            return field
        }
        let heading = NSFont.boldSystemFont(ofSize: 12)
        let small = NSFont.systemFont(ofSize: 11)
        var views: [NSView] = [label("Back as before turn \(turn.id)", heading), Self.fileBox(chosen, width: width, tallest: 90)]
        if !kept.isEmpty {
            views += [
                label("Stays as the turn left it", heading), label("These may depend on what is reverted.", small, .secondaryLabelColor),
                Self.fileBox(kept, width: width, tallest: 140),
            ]
        }
        views.append(
            label(
                "You can put the turn's version back from this tab as long as nothing changes the file. Claude hears of it when you send it your comments.",
                small, .secondaryLabelColor))
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        // A little more room before each heading after the first.
        for (index, view) in views.enumerated() where index > 0 && (view as? NSTextField)?.font == heading {
            stack.setCustomSpacing(12, after: views[index - 1])
        }
        stack.setCustomSpacing(12, after: views[views.count - 2])
        stack.frame.size = stack.fittingSize
        return stack
    }

    /// Paths one to a line in the code font, selectable, scrolling past `tallest`.
    private static func fileBox(_ paths: [String], width: CGFloat, tallest: CGFloat) -> NSView {
        let inset = NSSize(width: 6, height: 5)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = inset
        text.isVerticallyResizable = true
        text.autoresizingMask = .width
        text.textContainer?.widthTracksTextView = true
        let wrapping = NSMutableParagraphStyle()
        wrapping.lineBreakMode = .byCharWrapping
        text.textStorage?.setAttributedString(
            NSAttributedString(
                string: paths.joined(separator: "\n"),
                attributes: [
                    .font: NSFont(name: "Monaco", size: 11) ?? .monospacedSystemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor.labelColor, .paragraphStyle: wrapping,
                ]))
        var height = inset.height * 2
        if let layout = text.layoutManager, let container = text.textContainer {
            layout.ensureLayout(for: container)
            height += layout.usedRect(for: container).height
        }
        text.frame.size.height = height
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(height, tallest)))
        scroll.documentView = text
        scroll.hasVerticalScroller = height > tallest
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: min(height, tallest)).isActive = true
        return scroll
    }

    private func write(_ chosen: [(part: Agent.Turn.Part, file: GitSnapshot.File)], putBack: Bool) {
        let byRoot = Dictionary(grouping: chosen, by: \.part.root).map { ($0.value[0].part, $0.value.map(\.file.path)) }
        let later = later
        isReverting = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let results = byRoot.map { part, paths in
                (part.root, paths, putBack ? TurnRevert.putBack(paths, in: part, later: later) : TurnRevert.revert(paths, in: part, later: later))
            }
            await self?.wrote(results, putBack: putBack)
        }
    }

    private func wrote(_ results: [(root: String, asked: [String], reverted: [String]?)], putBack: Bool) {
        isReverting = false
        var failed = false
        var leftAlone = 0
        for result in results {
            guard let reverted = result.reverted else {
                failed = true
                continue
            }
            guard let index = turn.snapshots.firstIndex(where: { $0.root == result.root }) else { continue }
            let was = Set(turn.snapshots[index].reverted ?? [])
            let now = Set(reverted)
            let done = putBack ? was.subtracting(now) : now.subtracting(was)
            leftAlone += result.asked.count - done.count
            turn.snapshots[index].reverted = reverted.isEmpty ? nil : reverted
            note(putBack ? .putBack : .reverted, root: result.root, paths: done)
            if live != nil {
                store?.set(reverted: reverted, root: result.root, turn: turnID, paneID: agentPane)
            } else if let session = turn.sessionID {
                store?.saveReverted(reverted, root: result.root, session: session, turn: turn.started)
            }
        }
        selected.removeAll()
        refreshReverts()
        if failed || leftAlone > 0 {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.icon = Self.revertIcon
            alert.messageText = failed ? "Git could not write every file" : "Some files were left alone"
            alert.informativeText =
                failed
                ? "Some files may have been written and others not. Check the working tree before going on."
                : "\(leftAlone == 1 ? "One file" : "\(leftAlone) files") changed while you looked, so writing over \(leftAlone == 1 ? "it" : "them") would have lost that."
            alert.runModal()
        }
    }

    /// Word for Claude of files reverted or put back. Undoing what is not
    /// yet sent takes that word back instead of adding to it.
    private func note(_ action: ReviewComment.Action, root: String, paths: Set<String>) {
        guard !paths.isEmpty else { return }
        let opposite: ReviewComment.Action = action == .reverted ? .putBack : .reverted
        var changed = comments
        for path in paths.sorted() {
            if let unsentOpposite = changed.firstIndex(where: {
                $0.isUnsent && $0.action == opposite && $0.root == root && $0.path == path
            }) {
                changed.remove(at: unsentOpposite)
            } else {
                changed.append(.note(action, root: root, path: path))
            }
        }
        update(changed)
    }

    // MARK: Saving

    /// What a review tab saves, to come back after a relaunch.
    struct Saved: Codable {
        var agentPane: String
        var agentTitle: String
        var session: String?
        var number: Int
        var prompt: String
        var message: String?
        var started: Date
        var ended: Date?
        var reviewed: Bool
        var parts: [Agent.Turn.Part]
        var comments: [ReviewComment]?
    }

    var saved: Saved {
        Saved(
            agentPane: agentPane, agentTitle: agentTitle, session: turn.sessionID, number: turn.id, prompt: turn.prompt, message: turn.message,
            started: turn.started, ended: turn.ended, reviewed: turn.reviewed, parts: turn.parts,
            comments: turn.comments)
    }

    convenience init?(saved: Saved, store: AgentStore?) {
        var turn = Agent.Turn(id: saved.number, prompt: saved.prompt, sessionID: saved.session, started: saved.started)
        turn.message = saved.message
        // A turn saved while it ran is over now: its Claude did not come back with it.
        turn.ended = saved.ended ?? saved.started
        turn.end = .finished
        turn.reviewed = saved.reviewed
        turn.comments = saved.comments
        turn.snapshots = saved.parts
        turn.touched = Set(saved.parts.map(\.root))
        turn.looked = true
        self.init(agentPane: saved.agentPane, turn: turn, agentTitle: saved.agentTitle, store: store)
    }
}

/// A tab that reviews one agent turn: the prompt, every changed file's
/// diff one under another, and Claude's closing message.
final class ReviewPane: NSObject, Pane {
    static let kind = "review"

    let model: ReviewModel
    private let padded = PaddedView()
    private let hosting: ReviewHostingView

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(model: ReviewModel, appearance: Appearance) {
        self.model = model
        hosting = ReviewHostingView(rootView: ReviewView(model: model))
        hosting.sizingOptions = []
        super.init()
        model.onRemoved = { [weak self] in self?.onClose?() }
        padded.contentInset = 0
        padded.content = hosting
        apply(appearance)
    }

    /// A review tab as it was saved, or nil when what was saved cannot be read.
    convenience init?(settings: [String: String], store: AgentStore?, appearance: Appearance) {
        guard let json = settings["turn"].map({ Data($0.utf8) }),
            let saved = try? JSONDecoder().decode(ReviewModel.Saved.self, from: json),
            let model = ReviewModel(saved: saved, store: store)
        else { return nil }
        self.init(model: model, appearance: appearance)
    }

    var view: NSView { padded }
    var keyView: NSView { hosting }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }

    var title: String {
        let prompt = model.turn.prompt.split(separator: "\n").first.map(String.init) ?? ""
        return prompt.isEmpty ? "Review: turn \(model.turnID)" : "Review: \(prompt.prefix(40))"
    }

    /// The repository the turn worked in last, so the Git panel shows it.
    var currentDirectory: String? { model.turn.parts.last(where: { $0.files?.isEmpty == false })?.root }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        guard let json = try? JSONEncoder().encode(model.saved) else { return nil }
        return ["turn": String(decoding: json, as: UTF8.self)]
    }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.codeFont = appearance.diffFont
        model.codeColors = CodeColors(appearance)
        model.wraps = appearance.diffWraps
        if model.colorsSyntax != appearance.diffColorsSyntax {
            model.colorsSyntax = appearance.diffColorsSyntax
            model.load(force: true)
        }
        model.background = Color(nsColor: appearance.backgroundColor)
        model.submitsComments = appearance.agentSubmitsReview
    }

    /// Find, from the menu or its keys. False for what a review does not do.
    func performFind(_ action: NSTextFinder.Action) -> Bool {
        switch action {
        case .showFindInterface: model.startFinding()
        case .nextMatch: model.stepMatch(1)
        case .previousMatch: model.stepMatch(-1)
        case .hideFindInterface: model.stopFinding()
        default: return false
        }
        return true
    }

    func viewDidAttach() {}
    func terminate() {}
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}

/// Sends the comments on Command-Shift-Return. Not a SwiftUI shortcut: Shift
/// types the same Return, and SwiftUI can take the key for a button's
/// Command-Return, which only keeps the comment being written.
private final class ReviewHostingView: NSHostingView<ReviewView> {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard event.type == .keyDown, [36, 76].contains(event.keyCode), modifiers == [.command, .shift] else {
            return super.performKeyEquivalent(with: event)
        }
        if !rootView.model.saveAndSend() { NSSound.beep() }
        return true
    }
}

struct ReviewView: View {
    let model: ReviewModel
    @FocusState private var focused: Bool
    @State private var spot = MatchSpot()
    @State private var heights = DiffHeights()
    @State private var room: Room?

    /// How wide the files are; nil until they are laid out. In one with the
    /// line below, so what is drawn at a width has that width's line.
    private struct Room: Equatable {
        var width: CGFloat
        /// The line that was at the top of the screen as the width changed, and
        /// where. It stays made, as only then can it be scrolled to.
        var line: ReviewModel.Place?
        var anchor = UnitPoint.top
        /// Goes up to have the line put back though the width is the same.
        var count = 0
    }
    /// The width of the whole pane: the keys are beside the review when there is room.
    @State private var paneWidth: CGFloat = 0
    private var showsKeys: Bool { paneWidth >= 760 }

    /// The space of all that scrolls.
    private static let whole = "whole review"
    /// Between the files, and between a file's name and its lines.
    private static let gap: CGFloat = 12

    private var font: Font { Font(model.font as CTFont) }
    private var codeFont: Font { Font(model.codeFont as CTFont) }

    var body: some View {
        let turn = model.turn
        VStack(spacing: 0) {
            if model.isFinding {
                @Bindable var model = model
                FindBar(
                    text: $model.findText, options: $model.findOptions, focuses: model.findCount,
                    step: model.stepMatch, close: stopFinding)
            }
            // Its keys are its own: typed in the Find bar, they are text.
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if showsKeys { ReviewKeys(model: model) }
                    ScrollViewReader { reader in
                        ScrollView {
                            // Not lazy: SwiftUI guesses the heights of what a lazy stack has not made,
                            // so the scroll bar jumps and a scroll misses. Here each file leaves out
                            // what is far from the screen, and an empty space takes its exact height.
                            ExactWidth {
                                VStack(alignment: .leading, spacing: 0) {
                                    header(turn).padding(.bottom, Self.gap)
                                    let names = turn.parts.filter { $0.files?.isEmpty == false }.count > 1
                                    ForEach(turn.parts) { part in
                                        if let files = part.files, !files.isEmpty {
                                            if names {
                                                Label(PathDisplay.abbreviated(part.root, home: NSHomeDirectory()), icon: .branch)
                                                    .foregroundStyle(Color.part(.secondaryText, on: .center))
                                                    .padding(.top, 6)
                                                    .padding(.bottom, Self.gap)
                                            }
                                            ForEach(files) { file in
                                                fileSection(part, file)
                                            }
                                        }
                                    }
                                    if turn.parts.allSatisfy({ $0.files?.isEmpty != false }) {
                                        Text(turn.parts.isEmpty && turn.looked ? "Not in a git repository." : turn.isRunning ? "No files changed yet." : "This turn changed no files.")
                                            .foregroundStyle(Color.part(.faintText, on: .center))
                                    }
                                    if let message = turn.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                                        VStack(alignment: .leading, spacing: 6) {
                                            caption("Claude said")
                                            MarkdownView(
                                                text: message, font: model.font, codeFont: model.codeFont, found: model.found,
                                                isTarget: model.match == .message)
                                                .textSelection(.enabled)
                                        }
                                        .padding(.top, 8)
                                        .background { spot.mark(.message, of: model) }
                                        .id(ReviewModel.Place.message)
                                    }
                                }
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { resize(to: $0) }
                            .padding(20)
                            .frame(maxWidth: 1100, alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .coordinateSpace(name: Self.whole)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MatchSpot.space)) } action: {
                                model.view.offset = -$0.minY
                                model.view.whole = $0.height
                            }
                        }
                        .coordinateSpace(name: MatchSpot.space)
                        .background {
                            GeometryReader { geometry in
                                Color.clear.onChange(of: geometry.size.height, initial: true) {
                                    spot.height = geometry.size.height
                                    model.view.height = geometry.size.height
                                }
                            }
                        }
                        .task(id: room) { await resized(reader) }
                        .onChange(of: model.scrollTarget) { scrollToFile(reader) }
                        .onChange(of: model.hasLoaded) { scrollToFile(reader) }
                        .task(id: CursorStop(line: model.cursor, isCommenting: model.draft != nil)) { await scrollToCursor(reader) }
                        .task(id: model.matchCount) {
                            guard let match = model.match else { return }
                            await scroll(reader, to: match)
                        }
                        .onAppear { scrollToFile(reader) }
                    }
                }
                footer(turn)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear {
                focused = true
                model.refreshReverts()
            }
            .onKeyPress(.escape) {
                guard model.draft == nil else { return .ignored }
                if model.isFinding { stopFinding() } else if model.cursor != nil { model.leaveLines() } else { return .ignored }
                return .handled
            }
            .onKeyPress(keys: [.return]) { press in
                guard press.modifiers.isEmpty, model.draft == nil else { return .ignored }
                let top = room.flatMap { spot.topLine(of: model, heights: heights, width: $0.width) }
                return model.enterLines(below: top?.place) ? .handled : .ignored
            }
            .onKeyPress(keys: ["c", "C"]) { _ in
                guard model.draft == nil else { return .ignored }
                return model.commentAtCursor() ? .handled : .ignored
            }
            .background {
                Button("Whole File", action: toggleWhole)
                    .keyboardShortcut("\\", modifiers: .command)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // The box to write in had the keyboard.
            .onChange(of: model.draft == nil) { _, isClosed in
                if isClosed { focused = true }
            }
            .onKeyPress(keys: ["j", "J"]) { _ in
                guard model.draft == nil else { return .ignored }
                model.step(1)
                return .handled
            }
            .onKeyPress(keys: ["k", "K"]) { _ in
                guard model.draft == nil else { return .ignored }
                model.step(-1)
                return .handled
            }
            .onKeyPress(keys: ["x", "X"]) { _ in
                guard model.draft == nil else { return .ignored }
                return model.toggleMarkedSelected() ? .handled : .ignored
            }
        }
        .font(font)
        .background(model.background)
        .environment(\.surface, .center)
    }

    /// Brings the file asked for to the top, once every file has its place. At
    /// once: an animation makes each step wait for it, and drags as a key is held.
    private func scrollToFile(_ reader: ScrollViewProxy) {
        guard let target = model.scrollTarget, model.hasLoaded, room != nil else { return }
        model.scrollTarget = nil
        // After the view has the diffs just read, or the file just unfolded.
        DispatchQueue.main.async { reader.scrollTo(target, anchor: .top) }
    }

    /// Takes a new width, after noting the line at the top of the screen.
    private func resize(to width: CGFloat) {
        // While the last one is still being put back, it is that line that is being read.
        guard !spot.isRestoring else {
            room?.width = width
            return
        }
        let top = room.flatMap { spot.topLine(of: model, heights: heights, width: $0.width) }
        spot.isRestoring = top != nil
        room = Room(width: width, line: top?.place, anchor: top?.anchor ?? .top, count: room?.count ?? 0)
    }

    /// Shows the marked file whole or not, with the line being read in its place.
    private func toggleWhole() {
        let isDone = model.toggleWhole { key, moved in
            // The line the keys are at, or the one at the top of the screen.
            var line: (place: ReviewModel.Place, anchor: UnitPoint)?
            if let cursor = model.cursorFrame, cursor.place == model.cursor, cursor.rect.maxY > 0, cursor.rect.minY < spot.height, spot.height > cursor.rect.height {
                line = (cursor.place, UnitPoint(x: 0, y: cursor.rect.minY / (spot.height - cursor.rect.height)))
            } else {
                line = room.flatMap { spot.topLine(of: model, heights: heights, width: $0.width) }
            }
            // One of a file above does not move.
            guard let line, case .line(key, let id) = line.place, let to = moved(id) else { return {} }
            return {
                spot.isRestoring = true
                room?.line = .line(key, to)
                room?.anchor = line.anchor
                room?.count += 1
            }
        }
        if !isDone { NSSound.beep() }
    }

    /// Puts that line back where it was. A scroll can go by where the line was
    /// before the files took the new width, so it goes on until one moves nothing.
    private func resized(_ reader: ScrollViewProxy) async {
        guard let room else { return }
        if let line = room.line {
            var last: CGFloat?
            for _ in 0..<20 {
                reader.scrollTo(line, anchor: room.anchor)
                guard (try? await Task.sleep(for: .milliseconds(20))) != nil else { return }
                let now = spot.top(of: line)
                if now != nil, now == last { break }
                last = now
            }
        }
        spot.isRestoring = false
        scrollToFile(reader)
    }

    /// When the cursor's line has to be looked for: as it moves, and as a box
    /// opens or closes under it.
    private struct CursorStop: Equatable {
        var line: ReviewModel.Place?
        var isCommenting: Bool
    }

    /// Scrolls as little as shows the cursor's line, clear of the pinned name.
    private func scrollToCursor(_ reader: ScrollViewProxy) async {
        guard let line = model.cursor else { return }
        for tries in 0..<400 {
            if spot.isRestoring {
                // It would be brought to where the lines are only for now.
            } else if let frame = model.cursorFrame, frame.place == line {
                let (top, bottom) = (MatchSpot.nameHeight + 8, spot.height - 12)
                let room = spot.height - frame.rect.height
                // One taller than the screen shows its start.
                let y: CGFloat? =
                    if frame.rect.minY < top || frame.rect.height > bottom - top { top }
                    else if frame.rect.maxY > bottom { bottom - frame.rect.height }
                    else { nil }
                guard let y, room > 0, abs(frame.rect.minY - y) > 1 else {
                    // On the screen it is made anyway.
                    if model.sought != nil { model.sought = nil }
                    return
                }
                // The same point of the line and of the screen are put together.
                reader.scrollTo(line, anchor: UnitPoint(x: 0, y: y / room))
            } else if tries >= 2, model.sought != line {
                model.sought = line
            }
            guard (try? await Task.sleep(for: .milliseconds(15))) != nil else { return }
        }
    }

    /// Brings a match into view. A scroll is sometimes lost, so it goes on
    /// until the match is seen to stay. Many tries: a busy main thread can take several to draw one.
    private func scroll(_ reader: ScrollViewProxy, to match: ReviewModel.Place) async {
        var seen = 0
        for _ in 0..<400 {
            // A task canceled as its sleep ends would scroll to the old match.
            guard !Task.isCancelled, model.match == match else { return }
            seen = spot.shows(match) ? seen + 1 : 0
            if seen == 2 { return }
            if seen == 0 {
                if case .path(let key) = match { reader.scrollTo(key, anchor: .top) } else { reader.scrollTo(match, anchor: .center) }
            }
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
    }

    private func stopFinding() {
        model.stopFinding()
        focused = true
    }

    private func caption(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.part(.faintText, on: .center))
    }

    private func header(_ turn: Agent.Turn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                caption("Turn \(turn.id) · \(model.agentTitle)")
                if turn.reviewed {
                    Label("Reviewed", icon: .checkmarkCircleFilled, size: 12)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.part(.added, on: .center))
                }
            }
            Text(marked(turn.prompt.isEmpty ? "(no text)" : turn.prompt, .prompt))
                .font(Font(NSFont.systemFont(ofSize: model.font.pointSize + 2, weight: .medium) as CTFont))
                .foregroundStyle(Color.part(.text, on: .center))
                .textSelection(.enabled)
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let (label, color) = TurnCard.label(turn)
                HStack(spacing: 6) {
                    Text(label).foregroundStyle(color)
                    Text(AgentTime.elapsed((turn.ended ?? timeline.date).timeIntervalSince(turn.started))).monospacedDigit()
                    if turn.toolCount > 0 {
                        Text("·")
                        Text(turn.toolCount == 1 ? "1 tool call" : "\(turn.toolCount) tool calls").monospacedDigit()
                    }
                    let failed = turn.failedCommands.count
                    if failed > 0 {
                        Text("·")
                        Text(failed == 1 ? "1 command failed" : "\(failed) commands failed")
                            .foregroundStyle(Color.part(.blocked, on: .center))
                    }
                }
                .foregroundStyle(Color.part(.faintText, on: .center))
            }
        }
        .padding(.bottom, 4)
        .background { spot.mark(.prompt, of: model) }
        .id(ReviewModel.Place.prompt)
    }

    private func marked(_ text: String, _ place: ReviewModel.Place) -> AttributedString {
        FoundWords.mark(AttributedString(text), model.found, current: model.match == place)
    }

    private func fileSection(_ part: Agent.Turn.Part, _ file: GitSnapshot.File) -> some View {
        let key = ReviewModel.key(root: part.root, path: file.path)
        let isFolded = model.folded.contains(key)
        // As tall as its text or its box, and the same for a name not made.
        let nameHeight = max(16, ceil(model.font.ascender - model.font.descender + model.font.leading)) + 14
        return WhenNear { isNear in
            // What a scroll to the file goes to. On macOS 27 one to all of the file goes nowhere.
            Color.clear.frame(height: 0).id(key)
            Group {
                if isNear { fileName(part, file, key: key, isFolded: isFolded).frame(height: nameHeight) } else { Color.clear.frame(height: nameHeight) }
            }
            .modifier(PinnedToTop())
            Color.clear.frame(height: Self.gap)
            if !isFolded {
                if file.isTooLarge == true {
                    Text("Untracked and over \(GitSnapshot.largestUntracked / 1_048_576) MB, so left out of the snapshots: changed, with no diff to show.")
                        .foregroundStyle(Color.part(.faintText, on: .center))
                        .padding(.horizontal, 10)
                } else if model.missing.contains(part.root) {
                    Text("This turn's snapshot is no longer in the repository: git has pruned it.")
                        .foregroundStyle(Color.part(.faintText, on: .center))
                        .padding(.horizontal, 10)
                } else if let diff = model.diffs[key] {
                    lines(diff, part: part, file: file, isNear: isNear)
                } else {
                    Text("Loading…").foregroundStyle(Color.part(.faintText, on: .center)).padding(.horizontal, 10)
                }
                Color.clear.frame(height: Self.gap)
            }
        }
        .coordinateSpace(name: PinnedToTop.space)
        .overlay(alignment: .leading) { MarkedBar(model: model, key: key).padding(.bottom, Self.gap) }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.whole)).minY } action: { model.view.tops[key] = $0 }
    }

    private func fileName(_ part: Agent.Turn.Part, _ file: GitSnapshot.File, key: String, isFolded: Bool) -> some View {
        HStack(spacing: 8) {
            revertMark(key)
            Button {
                model.toggleFolded(key)
            } label: {
                HStack(spacing: 8) {
                    IconView(isFolded ? .chevronRight : .chevronDown, size: 12)
                        .frame(width: 12)
                        .foregroundStyle(Color.part(.faintText, on: .center))
                        .help(isFolded ? "Show Changes" : "Hide Changes")
                    Text(marked(file.path, .path(key)))
                        .fontWeight(.medium)
                        .foregroundStyle(Color.part(isReverted(key) ? .faintText : .text, on: .center))
                        .strikethrough(isReverted(key), color: Color.part(.faintText, on: .center))
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 8)
                    if let added = file.added, let deleted = file.deleted {
                        if added > 0 { Text("+\(added)").foregroundStyle(Color.part(.added, on: .center)) }
                        if deleted > 0 { Text("−\(deleted)").foregroundStyle(Color.part(.deleted, on: .center)) }
                    } else {
                        Text(file.isTooLarge == true ? "too large" : "binary").foregroundStyle(Color.part(.faintText, on: .center))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if model.whole.contains(key) {
                Text("Whole file").foregroundStyle(Color.part(.faintText, on: .center)).help("Command-Backslash shows only the changes again")
            }
            noteStatus(key, root: part.root, path: file.path)
            revertActions(key, root: part.root, path: file.path)
        }
        .monospacedDigit()
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 6).fill(model.background))
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.part(.text, on: .center).opacity(0.07)).padding(-0.5))
        .background { spot.mark(.path(key), of: model) }
    }

    private func isReverted(_ key: String) -> Bool {
        if case .reverted = model.revertStates[key] { return true }
        return false
    }

    /// Before a file's name: a box to pick it for reverting, or a lock
    /// saying why it cannot be.
    @ViewBuilder private func revertMark(_ key: String) -> some View {
        switch model.revertStates[key] {
        case .ready:
            Toggle("", isOn: Binding(get: { model.selected.contains(key) }, set: { model.select(key, $0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(model.isReverting)
                .help("Pick it to revert with others")
        case .locked(let lock):
            IconView(.lock, size: 14)
                .frame(width: 14)
                .foregroundStyle(Color.part(.faintText, on: .center))
                .help(lock.reason(reverted: false))
        case .reverted, nil:
            Color.clear.frame(width: 14, height: 1)
        }
    }

    /// What was done to a file and whether Claude has heard of it:
    /// "Reverted · not sent", "Put back · in Claude's prompt", "Reverted · sent 18:02".
    @ViewBuilder private func noteStatus(_ key: String, root: String, path: String) -> some View {
        let note = model.note(root: root, path: path)
        if note != nil || isReverted(key) {
            let done = (note?.action ?? .reverted) == .reverted ? "Reverted" : "Put back"
            let heard: String? =
                if let note {
                    if let sent = note.sent { "sent \(sent.formatted(date: .omitted, time: .shortened))" }
                    else if note.typed != nil { "in Claude's prompt" }
                    else { "not sent" }
                } else { nil }
            Text(heard.map { "\(done) · \($0)" } ?? done)
                .foregroundStyle(Color.part(.faintText, on: .center))
                .help(noteHelp(note))
        }
    }

    private func noteHelp(_ note: ReviewComment?) -> String {
        guard let note else { return "Reverted to before the turn" }
        let told = note.action == .reverted ? "that you reverted this file" : "that you put its change back"
        if note.sent != nil { return "Claude was told \(told)" }
        if note.typed != nil { return "Typed into Claude's prompt: Claude hears \(told) once you submit it" }
        return "Claude hears \(told) when you send your comments"
    }

    /// After a file's counts: revert it alone, or put the turn's version back.
    @ViewBuilder private func revertActions(_ key: String, root: String, path: String) -> some View {
        switch model.revertStates[key] {
        case .ready:
            Button { model.confirmRevert([key]) } label: { IconView(.undo) }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.secondaryText, on: .center))
                .disabled(model.isReverting)
                .help("Revert this file to before the turn")
        case .reverted(let lock):
            Button("Put Back") { model.putBack(root: root, path: path) }
                .buttonStyle(.plain)
                .foregroundStyle(lock == nil ? Color.part(.accent, on: .center) : Color.part(.faintText, on: .center))
                .disabled(lock != nil || model.isReverting)
                .help(lock?.reason(reverted: true) ?? "Put the turn's version of this file back")
        default:
            EmptyView()
        }
    }

    /// A file's lines, in chunks the view makes as they come near the screen:
    /// a line whose text can be selected takes far more memory than its text.
    @ViewBuilder private func lines(_ diff: GitDiff, part: Agent.Turn.Part, file: GitSnapshot.File, isNear: Bool) -> some View {
        let key = ReviewModel.key(root: part.root, path: file.path)
        let comments = model.comments(root: part.root, path: file.path)
        // Comments on lines the diff does not show: a running turn moved on, or the file was shown whole.
        let stray = comments.filter { comment in !diff.lines.contains { ReviewModel.isShown(comment, on: $0) } }
        let kept = model.keptLines(root: part.root, path: file.path, comments: comments, also: room?.line)
        let measured = heights.lines(of: diff, key: key, width: room?.width ?? 1060, font: model.codeFont)
        let tokens = model.tokens[key]
        VStack(alignment: .leading, spacing: 0) {
            if diff.lines.isEmpty {
                Text("No change left in this file.").foregroundStyle(Color.part(.faintText, on: .center)).padding(10)
            } else if !isNear, kept.isEmpty {
                Color.clear.frame(height: measured.height)
            } else {
                ForEach(ReviewModel.chunks(of: diff), id: \.lowerBound) { chunk in
                    let first = ReviewModel.Place.line(key, chunk.lowerBound)
                    ExactWidth {
                        WhenNear(changed: { if $0 { model.madeChunks.insert(first) } else { model.madeChunks.remove(first) } }) { isNear in
                            ForEach(LinePiece.pieces(of: diff, in: chunk, isNear: isNear, kept: kept)) { piece in
                                switch piece {
                                case .line(let line):
                                    lineRow(line, tokens: tokens?[line.id], comments: comments, numberWidth: measured.numberWidth, part: part, file: file)
                                case .space(let range): Color.clear.frame(height: measured.height(range))
                                }
                            }
                        }
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MatchSpot.space)) } action: { spot.moved(.init(file: key, start: chunk.lowerBound), to: $0) }
                    .onDisappear {
                        spot.left(.init(file: key, start: chunk.lowerBound))
                        model.madeChunks.remove(first)
                    }
                }
            }
            if !stray.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    caption("On lines not shown in this diff")
                    ForEach(stray) { CommentCard(model: model, comment: $0, line: nil, spot: spot) }
                }
                .textSelection(.enabled)
                .padding(10)
            }
        }
        .font(codeFont)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(Color.part(.separator, on: .center)).allowsHitTesting(false)
        }
    }

    private func lineRow(
        _ line: GitDiff.Line, tokens: [CodeToken]?, comments: [ReviewComment], numberWidth: CGFloat, part: Agent.Turn.Part, file: GitSnapshot.File
    ) -> some View {
        let place = ReviewModel.Place.line(ReviewModel.key(root: part.root, path: file.path), line.id)
        let on = comments.filter { ReviewModel.isShown($0, on: line) }
        return ReviewLineRow(model: model, root: part.root, path: file.path, line: line, comments: on, spot: spot) {
            let row = DiffLineRow(
                line: line, tokens: tokens, colors: model.codeColors, numberWidth: numberWidth, wraps: true,
                found: model.found, isCurrent: model.match == place)
            // A line of code sees to its own: its numbers and sign are not worth a text field each.
            if line.kind == .hunk || line.kind == .note { row.textSelection(.enabled) } else { row }
        }
        .background { spot.mark(place, of: model) }
        .background { CursorPlace(model: model, place: place) }
        .id(place)
    }

    /// What the keys do now, in short, for a pane too narrow to list them beside the review.
    private var keys: String {
        if model.cursor != nil { return "j/k lines · c comments · esc files" }
        return model.revertable.isEmpty ? "j/k files · return lines" : "j/k files · x selects · return lines"
    }

    private func footer(_ turn: Agent.Turn) -> some View {
        HStack(spacing: 10) {
            // What there is no room for beside the buttons goes, the keys first.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    counts(turn)
                    foldAndSelect
                    if !showsKeys { Text(keys).lineLimit(1).foregroundStyle(Color.part(.faintText, on: .center)) }
                }
                HStack(spacing: 10) {
                    counts(turn)
                    foldAndSelect
                }
                HStack(spacing: 10) { counts(turn) }
                Color.clear.frame(width: 0, height: 0)
            }
            .foregroundStyle(Color.part(.secondaryText, on: .center))
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                if !model.selected.isEmpty {
                    let count = model.selected.count
                    Button(role: .destructive) { model.confirmRevert(model.selected) } label: {
                        Label(count == 1 ? "Revert 1 File…" : "Revert \(count) Files…", icon: .undo)
                            .foregroundStyle(Color.part(.deleted, on: .center))
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isReverting)
                    .help("Put the picked files back as they were before the turn")
                }
                sendButtons
                if model.canResume {
                    Button { model.resumeSession() } label: { Label(model.isResuming ? "Resuming…" : "Resume", icon: .play) }
                        .buttonStyle(.bordered)
                        .disabled(model.isResuming)
                        .help("Resume this turn's Claude session in a new tab")
                }
                ReviewButton(reviewed: turn.reviewed) { model.toggleReviewed() }
                // While a comment is written, Command-Return keeps it instead.
                .keyboardShortcut(model.draft == nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .disabled(turn.isRunning)
            .help(
                turn.isRunning
                    ? "The turn is still running"
                    : turn.reviewed ? "Click to mark it not reviewed (Command-Return)" : "Command-Return")
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(Color.part(.card, on: .center))
        .overlay(alignment: .top) { Rectangle().fill(Color.part(.separator, on: .center)).frame(height: 1) }
    }

    @ViewBuilder private func counts(_ turn: Agent.Turn) -> some View {
        let totals = turn.totals
        Text(totals.files == 1 ? "1 file" : "\(totals.files) files").monospacedDigit()
        if totals.added > 0 { Text("+\(totals.added)").foregroundStyle(Color.part(.added, on: .center)).monospacedDigit() }
        if totals.deleted > 0 { Text("−\(totals.deleted)").foregroundStyle(Color.part(.deleted, on: .center)).monospacedDigit() }
    }

    @ViewBuilder private var foldAndSelect: some View {
        if model.turn.totals.files > 1 {
            Button(model.isAllFolded ? "Expand All" : "Collapse All") { model.toggleAllFolded() }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.text, on: .center))
                .help(model.isAllFolded ? "Show every file's changes" : "Fold every file down to its name")
        }
        if !model.revertable.isEmpty {
            Button(model.isAllSelected ? "Deselect All" : "Select All") { model.toggleSelectAll() }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.text, on: .center))
                .disabled(model.isReverting)
                .help(model.isAllSelected ? "Pick no files to revert" : "Pick every file that can be reverted")
        }
    }
}

/// The keys, beside the review: those of what the user is at, then those that always work.
private struct ReviewKeys: View {
    let model: ReviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if model.draft != nil {
                title("Comment")
                key("⌘↩", "Save")
                key("⇧⌘↩", "Save and send all")
                key("esc", "Cancel")
            } else {
                if model.cursor != nil {
                    title("Lines")
                    key("J", "Next line")
                    key("K", "Previous line")
                    key("C", "Comment")
                    key("esc", "Back to files")
                } else {
                    title("Files")
                    key("J", "Next file")
                    key("K", "Previous file")
                    key("↩", "Go into its lines")
                }
                title("This file").padding(.top, 10)
                if !model.revertable.isEmpty { key("X", "Select to revert") }
                key("⌘\\", model.marked.map(model.whole.contains) == true ? "Only its changes" : "Whole file")
                title("Review").padding(.top, 10)
                key("⌘F", "Find")
                key("⇧⌘↩", "Send comments")
                key("⌘↩", model.turn.reviewed ? "Not reviewed" : "Mark reviewed")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 20)
        .frame(width: 184, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .clipped()
        .background(Color.part(.card, on: .center))
        .overlay(alignment: .trailing) { Rectangle().fill(Color.part(.separator, on: .center)).frame(width: 1) }
    }

    private func title(_ text: String) -> some View {
        Text(text).fontWeight(.semibold).foregroundStyle(Color.part(.text, on: .center))
    }

    private func key(_ key: String, _ does: String) -> some View {
        HStack(spacing: 8) {
            Text(key)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(Color.part(.text, on: .center))
                .padding(.horizontal, 5)
                .frame(minWidth: 20, minHeight: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.part(.text, on: .center).opacity(0.1)))
                .frame(width: 48, alignment: .leading)
            Text(does).foregroundStyle(Color.part(.secondaryText, on: .center)).lineLimit(1)
        }
    }
}

/// Down the left edge of the file the keys work on. A view of its own, so that
/// only the bars are drawn again as the mark moves.
private struct MarkedBar: View {
    let model: ReviewModel
    let key: String

    var body: some View {
        if model.marked == key {
            RoundedRectangle(cornerRadius: 1.5).fill(Color.part(.accent, on: .center)).frame(width: 3).allowsHitTesting(false)
        }
    }
}

/// Around the line the keys are at. A view of its own, as `MarkedBar` is.
private struct CursorMark: View {
    let model: ReviewModel
    let place: ReviewModel.Place

    var body: some View {
        if model.cursor == place {
            Rectangle().fill(Color.part(.accent, on: .center).opacity(0.18))
                .overlay { Rectangle().strokeBorder(Color.part(.accent, on: .center), lineWidth: 1) }
                .allowsHitTesting(false)
        }
    }
}

/// Behind the line the keys are at and its comments: keeps where they are.
private struct CursorPlace: View {
    let model: ReviewModel
    let place: ReviewModel.Place

    var body: some View {
        if model.cursor == place {
            Color.clear
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MatchSpot.space)) } action: { model.cursorFrame = (place, $0) }
                .onDisappear { if model.cursorFrame?.place == place { model.cursorFrame = nil } }
        }
    }
}

/// What is in a chunk of a file's lines: lines, and the space of those not made.
private enum LinePiece: Identifiable {
    case line(GitDiff.Line)
    case space(Range<Int>)

    enum ID: Hashable {
        case line(Int)
        case space(Int)
    }

    var id: ID {
        switch self {
        case .line(let line): .line(line.id)
        case .space(let range): .space(range.lowerBound)
        }
    }

    /// Near the screen every line; elsewhere only those kept.
    static func pieces(of diff: GitDiff, in chunk: Range<Int>, isNear: Bool, kept: Set<Int>) -> [LinePiece] {
        if isNear { return diff.lines[chunk].map(LinePiece.line) }
        var pieces: [LinePiece] = []
        var start = chunk.lowerBound
        for index in chunk where kept.contains(diff.lines[index].id) {
            if start < index { pieces.append(.space(start..<index)) }
            pieces.append(.line(diff.lines[index]))
            start = index + 1
        }
        if start < chunk.upperBound { pieces.append(.space(start..<chunk.upperBound)) }
        return pieces
    }
}

/// A stack that knows whether it is on the screen or close to it.
private struct WhenNear<Content: View>: View {
    /// How far from the screen it still counts as near.
    private static var margin: CGFloat { 600 }
    var changed: (_ isNear: Bool) -> Void = { _ in }
    @ViewBuilder let content: (_ isNear: Bool) -> Content
    @State private var isNear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content(isNear) }
            .onGeometryChange(for: Bool.self) { geometry in
                guard let screen = geometry.bounds(of: .scrollView) else { return false }
                return screen.minY - Self.margin < geometry.size.height && screen.maxY + Self.margin > 0
            } action: {
                isNear = $0
                changed($0)
            }
    }
}

/// Takes the width given and no more. Text comes out a fraction of a point
/// wider than its room, which would then count as the room.
private struct ExactWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: proposal.width.map { $0.isFinite ? $0 : size.width } ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: proposal.height))
    }
}

/// Keeps a file's name at the top of the screen while its lines pass under it.
private struct PinnedToTop: ViewModifier {
    /// The file it stays within.
    static let space = "file"

    func body(content: Content) -> some View {
        content
            .visualEffect { content, geometry in
                let above = -geometry.frame(in: .scrollView).minY
                let room = (geometry.bounds(of: .named(Self.space))?.maxY ?? 0) - geometry.size.height
                return content.offset(y: min(max(above, 0), max(room, 0)))
            }
            .zIndex(1)
    }
}

/// Where the match Find is at has been drawn. Not observed, so scrolling
/// draws nothing again.
@MainActor
private final class MatchSpot {
    static let space = "review"
    var place: ReviewModel.Place?
    /// Whether a line is being put back in its place, after a new width or a file shown whole.
    var isRestoring = false
    /// Room for the name pinned to the top.
    static let nameHeight: CGFloat = 36
    /// Its place in the scroll view, whose height is `height`.
    var frame: CGRect?
    var height: CGFloat = 0

    /// Lines of a file that are made together, by the first of them.
    struct Chunk: Hashable {
        var file: String
        var start: Int
    }
    /// The chunks of the files near the screen, in the scroll view, and where
    /// each was at the width before: a new width moves them before it is heard of.
    private var chunks: [Chunk: (now: CGRect, before: CGRect?)] = [:]

    func moved(_ chunk: Chunk, to frame: CGRect) {
        let last = chunks[chunk]
        chunks[chunk] = (frame, last.flatMap { $0.now.width == frame.width ? $0.before : $0.now })
    }

    /// Where the chunk that holds a line is now.
    func top(of place: ReviewModel.Place) -> CGFloat? {
        guard case .line(let key, let id) = place else { return nil }
        // A line's id is its index: see `GitDiff`.
        return chunks.first { $0.key.file == key && $0.key.start == id - id % ReviewModel.chunkSize }?.value.now.minY
    }

    func left(_ chunk: Chunk) { chunks[chunk] = nil }

    /// The line at the top of the screen at a width, and the anchor that scrolls
    /// it back to where it was. Nil at the very top, and where no lines are.
    func topLine(of model: ReviewModel, heights: DiffHeights, width: CGFloat) -> (place: ReviewModel.Place, anchor: UnitPoint)? {
        // Clear of the pinned name.
        let edge: CGFloat = 40
        let tops = chunks.compactMapValues { [$0.now, $0.before].compactMap(\.self).first { $0.width == width }?.minY }
        guard let (chunk, top) = tops.filter({ $0.value <= edge }).max(by: { $0.value < $1.value }), let diff = model.diffs[chunk.file],
            chunk.start < diff.lines.count
        else { return nil }
        let range = chunk.start..<min(chunk.start + ReviewModel.chunkSize, diff.lines.count)
        let lines = heights.lines(of: diff, key: chunk.file, width: width, font: model.codeFont)
        func y(_ index: Int) -> CGFloat { top + lines.height(range.lowerBound..<index) }
        // Comments are not in the heights: with one in the chunk, only its first line's place is known.
        let isPlain = !range.contains { index in model.comments.contains { ReviewModel.isShown($0, on: diff.lines[index]) } } && model.draft == nil
        let index = isPlain ? range.last { y($0) <= edge } ?? range.lowerBound : range.lowerBound
        // The same point of the line and of the screen are put together.
        let room = height - lines.height(index..<index + 1)
        guard room > 0 else { return nil }
        return (.line(chunk.file, diff.lines[index].id), UnitPoint(x: 0, y: y(index) / room))
    }

    /// Whether a match is on screen, clear of the pinned file name. One
    /// taller than the screen only has to reach into it.
    func shows(_ match: ReviewModel.Place) -> Bool {
        guard place == match, let frame else { return false }
        // A file's name is pinned to the top while any of it shows.
        let top: CGFloat = if case .path = match { 0 } else { 40 }
        return frame.height > height - top ? frame.maxY > top && frame.minY < height : frame.minY >= top && frame.maxY <= height
    }

    /// Behind the view of a place: keeps its frame while Find is at it.
    @ViewBuilder func mark(_ place: ReviewModel.Place, of model: ReviewModel) -> some View {
        if model.match == place {
            GeometryReader { geometry in
                Color.clear
                    .onChange(of: geometry.frame(in: .named(Self.space)), initial: true) { _, frame in
                        self.place = place
                        self.frame = frame
                    }
                    .onDisappear { if self.place == place { self.place = nil } }
            }
        }
    }
}

extension ReviewView {
    /// Copy and Send for the comments not yet sent; nothing when there are none.
    @ViewBuilder fileprivate var sendButtons: some View {
        let typed = model.typed.count
        if typed > 0 {
            Text(typed == 1 ? "1 in Claude's prompt" : "\(typed) in Claude's prompt")
                .foregroundStyle(Color.part(.faintText, on: .center))
                .help("Typed into Claude's prompt: sent once you submit it. Your next prompt settles which went.")
            Button("Mark Unsent") { model.markUnsent() }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.text, on: .center))
                .help("You cleared the prompt: send them again later")
        }
        let count = model.unsent.count
        if count > 0 {
            Button { model.copyComments() } label: { IconView(.copy) }
                .buttonStyle(.plain)
                .foregroundStyle(Color.part(.text, on: .center))
                .help("Copy the comments as the prompt Send would type")
            let state = model.sendState
            Button { model.sendComments() } label: {
                Label(sendLabel(count), icon: .send)
            }
            .buttonStyle(.bordered)
            .disabled(state != .ready)
            .help(sendHelp(state))
        }
    }

    /// What waits, by kind: "Send 2 Comments", "Send 1 Comment, 1 Revert", "Send 2 Put Backs".
    private func sendLabel(_ count: Int) -> String {
        let waiting = model.unsent
        let kinds: [(Int, String, String)] = [
            (waiting.filter { $0.action == nil }.count, "Comment", "Comments"),
            (waiting.filter { $0.action == .reverted }.count, "Revert", "Reverts"),
            (waiting.filter { $0.action == .putBack }.count, "Put Back", "Put Backs"),
        ]
        let parts = kinds.filter { $0.0 > 0 }.map { "\($0.0) \($0.0 == 1 ? $0.1 : $0.2)" }
        return "Send " + parts.joined(separator: ", ")
    }

    private func sendHelp(_ state: ReviewModel.SendState) -> String {
        switch state {
        case .ready:
            model.submitsComments
                ? "Send the comments to Claude as one prompt (Command-Shift-Return)"
                : "Type the comments into Claude's prompt as one message, for you to send (Command-Shift-Return)"
        case .gone: "Claude is no longer running in the agent's pane: resume the session, or copy the comments"
        case .busy: "Claude is busy: send them once it is done, or copy them"
        }
    }
}

/// One line of a review's diff: a button to comment on it under the
/// pointer, its comments under it, and the box to write one.
private struct ReviewLineRow<Row: View>: View {
    let model: ReviewModel
    let root: String
    let path: String
    let line: GitDiff.Line
    let comments: [ReviewComment]
    let spot: MatchSpot
    @ViewBuilder let row: () -> Row
    @State private var isHovered = false

    private var isDrafting: Bool {
        guard let draft = model.draft, draft.editing == nil else { return false }
        return draft.root == root && draft.path == path && draft.line.id == line.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row()
                .overlay(alignment: .leading) {
                    if isHovered, line.kind != .hunk, !isDrafting {
                        Button { model.startComment(root: root, path: path, on: line) } label: {
                            IconView(.addBold, size: 12)
                                .foregroundStyle(Color.over(.accent, on: .center))
                                .frame(width: 15, height: 15)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.part(.accent, on: .center)))
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 2)
                        .help("Comment on this line")
                    }
                }
                .overlay { CursorMark(model: model, place: .line(ReviewModel.key(root: root, path: path), line.id)) }
                .onHover { isHovered = $0 }
            if !comments.isEmpty || isDrafting {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(comments) { CommentCard(model: model, comment: $0, line: line, spot: spot) }
                    if isDrafting { CommentComposer(model: model) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
    }
}

/// A comment as written, or the box to change it while it is open.
private struct CommentCard: View {
    let model: ReviewModel
    let comment: ReviewComment
    /// The diff line it sits on; nil when the diff no longer shows it.
    let line: GitDiff.Line?
    let spot: MatchSpot

    private var place: ReviewModel.Place { .comment(ReviewModel.key(root: comment.root, path: comment.path), comment.id) }

    var body: some View {
        if model.draft?.editing == comment.id {
            CommentComposer(model: model)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if line == nil {
                        Text(comment.location(showingRoot: false))
                            .font(Font(model.codeFont as CTFont))
                            .foregroundStyle(Color.part(.faintText, on: .center))
                    }
                    if let sent = comment.sent {
                        Label("Sent \(sent.formatted(date: .omitted, time: .shortened))", icon: .send, size: 12)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.part(.faintText, on: .center))
                    } else if comment.typed != nil {
                        Label("In Claude's prompt", icon: .keyboard, size: 12)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.part(.faintText, on: .center))
                            .help("Typed into Claude's prompt: sent once you submit it")
                    }
                    Spacer(minLength: 4)
                    if let line {
                        Button { model.edit(comment, on: line) } label: { IconView(.edit) }
                            .buttonStyle(.plain)
                            .help("Change the comment")
                    }
                    Button { model.remove(comment) } label: { IconView(.delete) }
                        .buttonStyle(.plain)
                        .help("Remove the comment")
                }
                .foregroundStyle(Color.part(.secondaryText, on: .center))
                Text(FoundWords.mark(AttributedString(comment.text), model.found, current: model.match == place))
                    .font(Font(model.font as CTFont))
                    .foregroundStyle(Color.part(.text, on: .center))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.part(.card, on: .center)))
            .overlay(alignment: .leading) {
                Rectangle().fill(Color.part(.accent, on: .center).opacity(comment.sent == nil ? 0.8 : 0.3)).frame(width: 2)
            }
            .opacity(comment.sent == nil ? 1 : 0.6)
            .background { spot.mark(place, of: model) }
            .id(place)
        }
    }
}

/// The box a comment is written in: Command-Return keeps it, Escape drops it.
private struct CommentComposer: View {
    @Bindable var model: ReviewModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextEditor(text: $model.draftText)
                .font(Font(model.font as CTFont))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 54, maxHeight: 160)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.part(.card, on: .center)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.part(.accent, on: .center).opacity(focused ? 0.7 : 0.3)))
                .focused($focused)
            HStack(spacing: 10) {
                Button("Cancel") { model.cancelDraft() }
                    .keyboardShortcut(.cancelAction)
                Button(model.draft?.editing == nil ? "Comment" : "Save") { model.saveDraft() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.draft?.editing == nil && model.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .onAppear { focused = true }
    }
}

/// The footer's review button, one of macOS: the prominent one until the turn
/// is reviewed, then a plain one with a mark, which takes it back on a click.
struct ReviewButton: View {
    let reviewed: Bool
    let action: () -> Void

    var body: some View {
        if reviewed {
            Button(action: action) { Label("Reviewed", icon: .checkmark) }.buttonStyle(.bordered)
        } else {
            Button("Mark Reviewed", action: action).buttonStyle(.borderedProminent)
        }
    }
}
