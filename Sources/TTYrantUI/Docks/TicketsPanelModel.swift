import AppKit
import Observation
import PluginHost
import PluginKit
import TTYrantKit

/// The ticket a window's Tickets panel shows, read through its plugin.
@MainActor
@Observable
final class TicketsPanelModel {
    /// Why something could not be read, for the user.
    struct Problem: Equatable {
        var message: String
        var url: String?
        var needsSignIn = false
    }

    /// A comment with its Markdown read, and how deep it is under those it answers.
    struct Comment: Identifiable, Equatable, Sendable {
        var id: String { comment.id }
        var comment: TicketComment
        var depth: Int
        var blocks: [MarkdownBlock]
        var created: Date?
    }

    /// The moves a ticket can make, as its plugin gave them when the ticket was read.
    struct Moves: Equatable {
        /// The status they are from.
        var from: Ticket.Status
        /// Nil until they arrived.
        var list: [TicketMove]?
        var problem: Problem?
    }

    /// A change on its way to the platform.
    enum Sending: Equatable {
        case move
        case comment
    }

    /// What is known of a ticket. What was read stays when reading it again fails.
    struct Known: Equatable {
        /// As the agent lists it, until its plugin has said more.
        var listed: AgentTicket
        var ticket: Ticket?
        var description: [MarkdownBlock] = []
        /// When the ticket was last read.
        var read: Date?
        var problem: Problem?
        /// Nil until they were read.
        var comments: [Comment]?
        /// What `comments` was made from.
        fileprivate var answer: TicketComments?
        var omitted = 0
        var commentsProblem: Problem?
        /// Why this ticket's comments cannot be read, though the plugin reads comments.
        var commentsUnavailable: String? { ticket?.unavailable?["comments.read"] }

        /// Read with the ticket, to be there when their menu opens.
        var moves: Moves?
        var sending: Sending?
        /// Why the last move was not made, or that it is not known whether it was.
        var moveProblem: Problem?
        /// The comment being written. It stays until it was added.
        var draft = ""
        /// The comment the draft answers, if any.
        var replyingTo: String?
        /// Why the draft was not added, or that it is not known whether it was.
        var commentProblem: Problem?
    }

    let finder: TicketFinder
    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    @ObservationIgnored var onHide: () -> Void = {}

    private(set) var shown: Known?
    private(set) var isLoading = false

    /// Those shown before, to have at once when they are shown again; the latest last.
    @ObservationIgnored private var earlier: [Known] = []
    private static let earlierLimit = 20
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var tried: Date?
    /// The reading of the ticket itself, until it has finished.
    @ObservationIgnored private var reading: (TicketFinder.Reading, AgentTicket.Reason)?
    /// How many tasks keep it current. Moved to another dock, the panel may
    /// have a new one before the old one has ended.
    @ObservationIgnored private var keepers = 0
    /// Whether the last reading found no plugin to ask.
    @ObservationIgnored private var lacksPlugin = false

    /// How long after a failure the ticket on show is read again.
    static let retryDelay: TimeInterval = 60

    init(finder: TicketFinder) { self.finder = finder }

    /// Whether the plugin of the ticket on show reads comments.
    var readsComments: Bool { plugin?.comments != nil || shown?.comments != nil }

    private var plugin: TicketPlugin? { finder.plugins().first { $0.id == shown?.listed.plugin } }

    /// Opens a ticket's page, which is where a move that asks for more is made.
    @ObservationIgnored var openInBrowser: (AgentTicket) -> Void = { $0.openInBrowser() }

    /// What a declared capability cannot be used for on the ticket on show; nil when it can.
    private func unavailable(_ capability: String) -> String? { shown?.ticket?.unavailable?[capability] }

    /// Whether the status on show opens a menu of moves. Not before the ticket was read.
    var movesStatus: Bool {
        plugin?.moves != nil && plugin?.move != nil && shown?.ticket != nil && statusUnavailable == nil
    }

    /// Why this ticket cannot be moved, though the plugin moves tickets.
    var statusUnavailable: String? { plugin?.move == nil ? nil : unavailable("status.change") }

    /// Whether a comment can be added to the ticket on show.
    var addsComments: Bool { plugin?.addComment != nil && shown?.ticket != nil && addingUnavailable == nil }

    /// Why no comment can be added to this ticket, though the plugin adds comments.
    var addingUnavailable: String? { plugin?.addComment == nil ? nil : unavailable("comments.add") }

    /// Whether a comment of the ticket on show can be answered.
    var replies: Bool { addsComments && plugin?.replies == true && unavailable("comments.reply") == nil }

    var draft: String {
        get { shown?.draft ?? "" }
        set { if shown != nil, shown?.sending != .comment { shown?.draft = newValue } }
    }

    /// Shows a ticket: what is known of it at once, and the rest as it arrives.
    func show(_ ticket: AgentTicket) {
        if shown?.listed.id != ticket.id {
            if let shown {
                earlier.append(shown)
                if earlier.count > Self.earlierLimit { earlier.removeFirst() }
            }
            let index = earlier.firstIndex { $0.listed.id == ticket.id }
            shown = index.map { earlier.remove(at: $0) } ?? Known(listed: ticket)
        }
        load()
    }

    /// Puts back the ticket that was on show when the app quit. It is read
    /// once the panel is on screen, so that a hidden one starts no plugin.
    func restore(_ ticket: AgentTicket) {
        guard shown == nil else { return }
        shown = Known(listed: ticket)
    }

    /// Reads the ticket on show if its plugin could not be asked before, or had no sign-in.
    func pluginsReady() {
        let lackedSignIn = [shown?.problem, shown?.commentsProblem].contains { $0?.needsSignIn == true }
        if lacksPlugin ? plugin != nil || isLoading : lackedSignIn { load() }
    }

    /// Why there is no sign-in for the ticket on show, though the user is signed in.
    var signInTrouble: SignInTrouble? { shown.flatMap { finder.signInTrouble($0.listed.plugin) } }

    /// Keeps the ticket on show current while the panel is on screen, until its task is canceled.
    func keepCurrent() async {
        keepers += 1
        defer { keepers -= 1 }
        // Nothing that happened while it was hidden was heard of.
        refreshShown()
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(for: .seconds(60))
        }
    }

    /// Something may have happened to the ticket on show, when it is among
    /// these: reads it again, unless that was just done. Nil is any ticket.
    func refreshShown(among ids: Set<AgentTicket.ID>? = nil, at date: Date = Date()) {
        // After a change it is read again anyway.
        guard keepers > 0, let shown, !isLoading, shown.sending == nil, ids?.contains(shown.listed.id) ?? true else { return }
        let failed = shown.problem != nil || shown.commentsProblem != nil
        let delay = failed ? TicketFinder.failedReadDelay : TicketFinder.recentDelay
        if tried.map({ date.timeIntervalSince($0) >= delay }) ?? true { load() }
    }

    /// For the tests, which cannot wait until it was a while ago.
    func isTried(at date: Date) { tried = date }

    /// Reads the ticket on show again, when that was a while ago or did not work.
    func refresh() {
        guard let shown, !isLoading else { return }
        let failed = shown.problem != nil || shown.commentsProblem != nil
        let delay = failed ? Self.retryDelay : TicketFinder.refreshDelay
        if tried.map({ -$0.timeIntervalSinceNow >= delay }) ?? true { load() }
    }

    /// Reads the ticket on show, instead of any reading under way.
    func load() {
        loading?.cancel()
        finishReading(with: nil)
        guard let listed = shown?.listed else { return }
        tried = Date()
        lacksPlugin = plugin == nil
        guard let plugin else {
            loading = nil
            isLoading = finder.isStarting(listed.plugin)
            shown?.problem = isLoading ? nil : Problem(message: "The plugin this ticket is from is off.")
            return
        }
        isLoading = true
        // The agents' lists are given the answer.
        reading = (finder.beginReading(listed.id), listed.reason)
        loading = Task {
            async let ticket: Void = readTicket(listed, plugin)
            async let comments: Void = readComments(listed, plugin)
            _ = await (ticket, comments)
            if !Task.isCancelled { isLoading = false }
        }
    }

    /// Nil is a reading that failed, or was given up for another.
    private func finishReading(with answer: TicketAnswer?) {
        guard let (reading, reason) = reading else { return }
        self.reading = nil
        finder.finish(reading, with: answer, reason: reason)
    }

    private func readTicket(_ listed: AgentTicket, _ plugin: TicketPlugin) async {
        do {
            let answer = try await plugin.ticket(listed.ticket)
            let blocks = await Self.blocks(answer.ticket?.description ?? "")
            // Canceled, another ticket may be on show.
            guard !Task.isCancelled else { return }
            // The agents' lists have it as it is now too.
            finishReading(with: answer)
            guard let ticket = answer.ticket else {
                shown?.problem = Self.problem(
                    finder.explained(answer.standing, by: plugin.id),
                    otherwise: "This ticket is not there anymore, or you can no longer see it.")
                return
            }
            let now = AgentTicket(ticket, plugin: plugin.id, reason: listed.reason)
            if shown?.ticket != ticket {
                // The moves on the menu were from where it was.
                if let moves = shown?.moves, moves.from != ticket.status { shown?.moves = nil }
                shown?.ticket = ticket
                shown?.description = blocks
                shown?.listed.update(from: now)
            }
            shown?.read = Date()
            shown?.problem = nil
            await readMoves(of: ticket, listed.id, plugin)
        } catch {
            guard !Task.isCancelled else { return }
            finishReading(with: nil)
            shown?.problem = Problem(message: plugin.describe(error))
        }
    }

    private func readComments(_ listed: AgentTicket, _ plugin: TicketPlugin) async {
        guard let read = plugin.comments else { return }
        do {
            let answer = try await read(listed.ticket)
            guard !Task.isCancelled else { return }
            if let standing = finder.explained(answer.standing, by: plugin.id), standing.state != .ready {
                shown?.commentsProblem = Self.problem(standing, otherwise: "The comments could not be read.")
                return
            }
            if shown?.answer != answer {
                let comments = await Self.threads(answer.comments)
                guard !Task.isCancelled else { return }
                shown?.comments = comments
                shown?.omitted = max(answer.omitted ?? 0, 0)
                shown?.answer = answer
            }
            shown?.commentsProblem = nil
        } catch {
            guard !Task.isCancelled else { return }
            shown?.commentsProblem = Problem(message: plugin.describe(error))
        }
    }

    // MARK: Changes, each only on the user's click

    /// Changes what is known of a ticket, on show or not: an answer may come after another one was shown.
    private func update(_ id: AgentTicket.ID, _ change: (inout Known) -> Void) {
        if shown?.listed.id == id, var known = shown {
            change(&known)
            shown = known
        } else if let index = earlier.firstIndex(where: { $0.listed.id == id }) {
            change(&earlier[index])
        }
    }

    /// Those read before stay until the answer is there.
    private func readMoves(of ticket: Ticket, _ id: AgentTicket.ID, _ plugin: TicketPlugin) async {
        guard movesStatus, let ask = plugin.moves, let listed = shown?.listed, listed.id == id else { return }
        var moves = Moves(from: ticket.status)
        do {
            let answer = try await ask(listed.ticket)
            if let standing = answer.standing, standing.state != .ready {
                moves.problem = Self.problem(standing, otherwise: "The moves could not be read.")
            } else {
                moves.list = answer.moves
            }
        } catch {
            moves.problem = Problem(message: plugin.describe(error))
        }
        guard !Task.isCancelled else { return }
        update(id) { if $0.ticket?.status == ticket.status { $0.moves = moves } }
    }

    /// Makes a move of the menu. One that asks for more is made in the browser.
    func move(_ move: TicketMove) {
        // A menu that was open while the ticket changed has moves that are no longer true.
        guard let shown, let moves = shown.moves, moves.list?.contains(move) == true, shown.sending == nil,
            let plugin, let send = plugin.move
        else { return }
        let from = moves.from
        self.shown?.moveProblem = nil
        if move.asksForMore == true {
            openInBrowser(shown.listed)
            return
        }
        let (id, ticket) = (shown.listed.id, shown.listed.ticket)
        self.shown?.sending = .move
        Task {
            let problem = await Self.make(move, from: from, of: ticket, plugin, send)
            update(id) { $0.moveProblem = problem }
            // Read again whatever came of it. Until then the status on show may be the old one, which no move is from.
            if self.shown?.listed.id == id {
                load()
                await loading?.value
            }
            update(id) { $0.sending = nil }
        }
    }

    /// Nil when the move was made.
    private static func make(
        _ move: TicketMove, from: Ticket.Status, of ticket: String, _ plugin: TicketPlugin,
        _ send: @Sendable (String, String) async throws -> TicketChange
    ) async -> Problem? {
        // Somebody else may have moved it since the menu was opened.
        do {
            let answer = try await plugin.ticket(ticket)
            guard let now = answer.ticket else {
                return problem(answer.standing, otherwise: "This ticket is not there anymore, or you can no longer see it.")
            }
            guard now.status == from else {
                return Problem(message: "Somebody moved this ticket to \(now.status.name) in the meantime. Nothing was changed.")
            }
        } catch {
            return Problem(message: plugin.describe(error))
        }
        do {
            return problem(try await send(ticket, move.id), "moved", plugin)
        } catch {
            return Problem(message: plugin.describe(error))
        }
    }

    /// Answers a comment with the draft, or stops answering one with nil. The draft stays.
    func reply(to comment: String?) {
        guard shown?.sending != .comment, comment == nil || replies else { return }
        shown?.replyingTo = comment
    }

    /// Adds the draft as a comment, under the one it answers. It is kept until it was added.
    func addComment() {
        guard addsComments, let shown, shown.sending == nil, let plugin, let send = plugin.addComment else { return }
        let text = shown.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Never at the top level in place of a reply.
        if shown.replyingTo != nil, !replies { return }
        let (id, ticket, parent) = (shown.listed.id, shown.listed.ticket, shown.replyingTo)
        self.shown?.sending = .comment
        self.shown?.commentProblem = nil
        Task {
            let problem: Problem?
            do {
                problem = Self.problem(try await send(ticket, text, parent), "added", plugin)
            } catch {
                problem = Problem(message: plugin.describe(error))
            }
            update(id) {
                $0.sending = nil
                $0.commentProblem = problem
                if problem == nil { ($0.draft, $0.replyingTo) = ("", nil) }
            }
            if self.shown?.listed.id == id { load() }
        }
    }

    /// What to tell the user of a change; nil when it was made.
    private static func problem(_ change: TicketChange, _ done: String, _ plugin: TicketPlugin) -> Problem? {
        switch change.outcome {
        case .done: nil
        case .refused:
            Problem(
                message: change.message ?? change.standing?.message ?? "\(plugin.name) refused. Nothing was changed.",
                url: change.standing?.url)
        case .unknown:
            Problem(message: [change.message, "It is not known whether it was \(done)."].compactMap(\.self).joined(separator: " "))
        }
    }

    private static func problem(_ standing: TicketStanding?, otherwise message: String) -> Problem {
        Problem(message: standing?.message ?? message, url: standing?.url, needsSignIn: standing?.state == .signedOut)
    }

    // MARK: Off the main thread

    @concurrent private nonisolated static func blocks(_ markdown: String) async -> [MarkdownBlock] { parse(markdown) }

    private nonisolated static func parse(_ markdown: String) -> [MarkdownBlock] {
        MarkdownBlock.parse(markdown).filter {
            // Notes to who writes the ticket, which templates are full of.
            guard case .html(let html) = $0 else { return true }
            let text = html.trimmingCharacters(in: .whitespacesAndNewlines)
            return !(text.hasPrefix("<!--") && text.hasSuffix("-->"))
        }
    }

    /// Each comment, with those that answer it right after it.
    @concurrent nonisolated static func threads(_ comments: [TicketComment]) async -> [Comment] {
        let ids = Set(comments.map(\.id))
        var replies: [String: [TicketComment]] = [:]
        var roots: [TicketComment] = []
        for comment in comments {
            if let parent = comment.parent, ids.contains(parent) {
                replies[parent, default: []].append(comment)
            } else {
                roots.append(comment)
            }
        }
        var threads: [Comment] = []
        var placed: Set<String> = []
        func place(_ start: TicketComment) {
            var waiting = [(start, 0)]
            while let (comment, depth) = waiting.popLast() {
                guard placed.insert(comment.id).inserted else { continue }
                threads.append(Comment(
                    comment: comment, depth: depth, blocks: parse(comment.body), created: comment.created.flatMap(date)))
                waiting += (replies[comment.id] ?? []).reversed().map { ($0, depth + 1) }
            }
        }
        roots.forEach(place)
        // Those that answer each other in a circle have no root. None is lost.
        comments.forEach { if !placed.contains($0.id) { place($0) } }
        return threads
    }

    nonisolated static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle().parse(text))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
    }
}
