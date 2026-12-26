import AppKit
import Observation
import PluginHost
import PluginKit
import TTYrantKit

/// A plugin that is on and has tickets, as the finder asks it.
struct TicketPlugin: Sendable {
    var id: String
    var name = ""
    var matcher: TicketMatcher
    /// The ticket a matched text stands for, with the place it was in and the repository's remote.
    var resolve: @Sendable (String, TicketPattern.Place, String?) async throws -> TicketAnswer
    /// A ticket as it is now, by the plugin's own id for it.
    var ticket: @Sendable (String) async throws -> TicketAnswer
    /// Writes a line to the plugin's log.
    var note: @Sendable (String) -> Void = { _ in }
    /// The comments on a ticket, by the plugin's own id for it. Nil for a plugin that reads none.
    var comments: (@Sendable (String) async throws -> TicketComments)?
    /// The moves a ticket can make now, by the plugin's own id for it. Nil for a plugin that moves none.
    var moves: (@Sendable (String) async throws -> TicketMoves)?
    /// Makes a move: the ticket's id, then the move's. A failure is never tried again.
    var move: (@Sendable (String, String) async throws -> TicketChange)?
    /// Adds a comment: the ticket's id, the text, and the id of the comment it
    /// answers, if any. Nil for a plugin that adds none.
    var addComment: (@Sendable (String, String, String?) async throws -> TicketChange)?
    /// Whether a comment can be added under another.
    var replies = false
    /// What went wrong when it was asked, for the user.
    var describe: @MainActor @Sendable (any Error) -> String = { $0.localizedDescription }
}

/// Finds the tickets of the agents' sessions: matches what the plugins look
/// for, has them say which ticket it is, and gives it to the session it was
/// seen in. What cannot be known yet is asked again later.
@MainActor
@Observable
final class TicketFinder {
    /// Where to get the remote that a ticket's number alone goes by.
    enum Remote: Sendable {
        /// A folder in the repository.
        case folder(String?)
        case url(String?)

        fileprivate func load() -> String? {
            switch self {
            case .url(let url): return url.map(TicketSource.withoutCredentials)
            case .folder(let folder):
                guard let folder, let url = Git.run(["remote", "get-url", "origin"], in: folder) else { return nil }
                let text = String(decoding: url, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : TicketSource.withoutCredentials(text)
            }
        }
    }

    private struct Asked: Hashable {
        var session: String
        var question: TicketQuestion
    }

    /// The plugins to ask now.
    @ObservationIgnored var plugins: () -> [TicketPlugin] = { [] }
    /// Whether a plugin, by its id, is on but cannot be asked yet, as just after a launch.
    @ObservationIgnored var isStarting: (String) -> Bool = { _ in false }
    /// Why the app has no sign-in to give a plugin, by its id, though the user is signed in.
    @ObservationIgnored var signInTrouble: (String) -> SignInTrouble? = { _ in nil }
    /// The mark of a plugin, by its id; nil for one that has none or is gone.
    @ObservationIgnored var mark: (String) -> NSImage? = { _ in nil }
    @ObservationIgnored var agents: () -> [Agent] = { [] }
    @ObservationIgnored var change: ((inout AgentRoster) -> Void) -> Void = { _ in }

    /// How long after a plugin could not say, or failed, it is asked again.
    static let retryDelay: TimeInterval = 60
    static let failureDelay: TimeInterval = 10 * 60
    /// How old what is known of a listed ticket gets while it is on show.
    static let refreshDelay: TimeInterval = 5 * 60
    /// The same when something may have happened to it, as when the app comes to the front.
    static let recentDelay: TimeInterval = 30

    /// Why a question has no answer yet, as its plugin said.
    private var standings: [TicketQuestion: TicketStanding] = [:]
    /// The messages of those the user has dismissed.
    private var dismissed: Set<String> {
        didSet { defaults?.set(dismissed.sorted(), forKey: Self.dismissedKey) }
    }
    private static let dismissedKey = "dismissedTicketNotes"
    @ObservationIgnored private let defaults: UserDefaults?

    /// What was looked up in this run of the app, so that a branch seen every
    /// minute is asked of once.
    @ObservationIgnored private var asked: Set<Asked> = []
    @ObservationIgnored private var asking: Set<Asked> = []
    @ObservationIgnored private var nextTry: [TicketQuestion: Date] = [:]
    @ObservationIgnored private var refreshed: [AgentTicket.ID: Date] = [:]
    /// The panes whose tickets are on screen, and in how many places.
    @ObservationIgnored private var onScreen: [String: Int] = [:]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        dismissed = Set(defaults?.stringArray(forKey: Self.dismissedKey) ?? [])
    }

    /// Whether there is a plugin to find tickets with.
    var isAvailable: Bool { !plugins().isEmpty }

    // MARK: Looking

    /// Looks for tickets in what the user asked.
    func look(inPrompt prompt: String, folder: String?, session: String, pane: String) {
        look(in: [(prompt, .folder(folder))], reason: .prompt, session: session, pane: pane)
    }

    /// Looks in the titles of pull requests the session opened, by their URLs.
    func look(inTitles titles: [String: String], session: String, pane: String) {
        let texts = titles.sorted { $0.key < $1.key }.map { url, title in
            // The repository's own address, which is what its remote is too.
            (title, Remote.url(url.range(of: "/pull/", options: .backwards).map { String(url[..<$0.lowerBound]) }))
        }
        look(in: texts, reason: .title, session: session, pane: pane)
    }

    /// Looks in the branches checked out in the trees the session works in.
    func look(inBranchesOf roots: [String], session: String, pane: String) {
        guard !roots.isEmpty, isAvailable else { return }
        Task {
            let branches = await Task.detached(priority: .utility) {
                roots.compactMap { root -> (String, Remote)? in
                    guard FileManager.default.fileExists(atPath: root),
                        let head = Git.run(["symbolic-ref", "--short", "-q", "HEAD"], in: root)
                    else { return nil }
                    let branch = String(decoding: head, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    // The default branch is nobody's work on a ticket.
                    guard !branch.isEmpty, NewWorktree.base(in: root) != "origin/\(branch)" else { return nil }
                    return (branch, .folder(root))
                }
            }.value
            look(in: branches, reason: .branch, session: session, pane: pane)
        }
    }

    private func look(in texts: [(String, Remote)], reason: AgentTicket.Reason, session: String, pane: String) {
        let plugins = plugins()
        guard !plugins.isEmpty, !texts.isEmpty else { return }
        Task {
            let found = await Self.questions(in: texts, reason: reason, plugins: plugins)
            let new = found.filter { asked.insert(Asked(session: session, question: $0)).inserted }
            guard !new.isEmpty else { return }
            // Kept until answered, so that quitting the app loses none.
            change { $0.change(ticketsOf: session, paneID: pane) { $0.ask(new) } }
            for question in new { _ = await answer(question, session: session, pane: pane) }
        }
    }

    private nonisolated static func questions(
        in texts: [(String, Remote)], reason: AgentTicket.Reason, plugins: [TicketPlugin]
    ) async -> [TicketQuestion] {
        await Task.detached(priority: .utility) {
            var questions: [TicketQuestion] = []
            for (text, place) in texts {
                var found: [(plugin: String, text: String)] = []
                for plugin in plugins {
                    let matches = plugin.matcher.find(in: text, at: reason.place)
                    for label in matches.tooSlow { plugin.note("The pattern \"\(label)\" took too long and was stopped.") }
                    found += matches.matches.map { (plugin.id, $0) }
                }
                guard !found.isEmpty else { continue }
                let remote = place.load()
                for match in found {
                    let question = TicketQuestion(plugin: match.plugin, text: match.text, reason: reason, remote: remote)
                    if !questions.contains(question) { questions.append(question) }
                }
            }
            return questions
        }.value
    }

    // MARK: Asking

    private enum Outcome {
        case found
        case notFound
        /// Not known now: to be asked again.
        case unknown(TicketStanding?)
    }

    /// Nil when it is being asked already, or its plugin is off.
    private func answer(_ question: TicketQuestion, session: String, pane: String) async -> Outcome? {
        let key = Asked(session: session, question: question)
        guard let plugin = plugins().first(where: { $0.id == question.plugin }), asking.insert(key).inserted else { return nil }
        defer { asking.remove(key) }
        asked.insert(key)
        let answer: TicketAnswer
        do {
            answer = try await plugin.resolve(question.text, question.reason.place, question.remote)
        } catch {
            nextTry[question] = Date(timeIntervalSinceNow: Self.failureDelay)
            return .unknown(nil)
        }
        if answer.ticket == nil, let standing = explained(answer.standing, by: plugin.id), standing.state != .ready {
            nextTry[question] = Date(timeIntervalSinceNow: Self.retryDelay)
            if standings[question] != standing { standings[question] = standing }
            return .unknown(standing)
        }
        nextTry[question] = nil
        // Trouble that comes back is news again.
        if let message = standings.removeValue(forKey: question)?.message { dismissed.remove(message) }
        let ticket = answer.ticket.map { AgentTicket($0, plugin: plugin.id, reason: question.reason) }
        if let ticket { refreshed[ticket.id] = Date() }
        change { $0.change(ticketsOf: session, paneID: pane) { $0.answer(question, with: ticket) } }
        return ticket == nil ? .notFound : .found
    }

    /// A plugin without a sign-in can only say that there is none. The app may know better.
    func explained(_ standing: TicketStanding?, by plugin: String) -> TicketStanding? {
        guard standing?.state == .signedOut, let trouble = signInTrouble(plugin) else { return standing }
        return TicketStanding(.signedOut, message: trouble.message)
    }

    /// Asks again what had no answer, once its time has come, or at once when
    /// something has changed, such as the sign-in.
    func retry(pane: String? = nil, now: Bool = false) {
        if now { nextTry = [:] }
        for agent in agents() where pane == nil || agent.paneID == pane {
            let pane = agent.paneID
            for (session, held) in agent.sessionTickets {
                let due = held.questions.filter { isDue($0, session: session, pane: pane) }
                guard !due.isEmpty else { continue }
                Task {
                    // It may have been answered, or have failed, while those before it were asked.
                    for question in due where isDue(question, session: session, pane: pane) {
                        _ = await answer(question, session: session, pane: pane)
                    }
                }
            }
        }
    }

    private func isDue(_ question: TicketQuestion, session: String, pane: String) -> Bool {
        let held = agents().first { $0.paneID == pane }?.sessionTickets[session]
        return held?.questions.contains(question) == true && nextTry[question].map { $0 <= Date() } ?? true
    }

    /// Keeps a pane's tickets current for as long as they are on screen, until its task is canceled.
    func keepCurrent(pane: String) async {
        onScreen[pane, default: 0] += 1
        defer { onScreen[pane] = onScreen[pane].flatMap { $0 > 1 ? $0 - 1 : nil } }
        // Just opened, they are looked at now.
        refreshShown(pane: pane)
        while !Task.isCancelled {
            retry(pane: pane)
            refresh(pane: pane, olderThan: Self.refreshDelay)
            try? await Task.sleep(for: .seconds(60))
        }
    }

    /// Something may have happened to the tickets of a pane, or of all: asks
    /// about those on screen. The others are asked about once they are shown.
    func refreshShown(pane: String? = nil, at date: Date = Date()) {
        for shown in onScreen.keys where pane == nil || shown == pane {
            refresh(pane: shown, olderThan: Self.recentDelay, at: date)
        }
    }

    /// Somebody else asks about a ticket and passes on the answer.
    func isAsked(_ ticket: AgentTicket.ID, at date: Date = Date()) { refreshed[ticket] = date }

    /// Asks how a pane's tickets stand now, but for those asked about within `age`.
    private func refresh(pane: String, olderThan age: TimeInterval, at date: Date = Date()) {
        guard let agent = agents().first(where: { $0.paneID == pane }) else { return }
        let plugins = plugins()
        var due: [AgentTicket] = []
        for ticket in agent.tickets + agent.mentionedTickets + agent.earlierTickets {
            guard plugins.contains(where: { $0.id == ticket.plugin }),
                refreshed[ticket.id].map({ date.timeIntervalSince($0) >= age }) ?? true
            else { continue }
            // Noted at once, as another agent may have it too.
            refreshed[ticket.id] = date
            due.append(ticket)
        }
        guard !due.isEmpty else { return }
        Task {
            for ticket in due {
                // One that cannot be seen now stays as it was last seen.
                guard let plugin = plugins.first(where: { $0.id == ticket.plugin }),
                    let answer = try? await plugin.ticket(ticket.ticket), let now = answer.ticket
                else { continue }
                change { $0.update(ticket: ticket.id, from: AgentTicket(now, plugin: plugin.id, reason: ticket.reason)) }
            }
        }
    }

    // MARK: By hand

    /// A plugin that would be asked for what the user is typing.
    struct Taker: Equatable, Identifiable, Sendable {
        /// The plugin's.
        var id: String
        var name: String
        /// What it takes the text for, in its own words.
        var labels: [String] = []
    }

    /// The plugins that take a text for a ticket, without asking them; all of them while there is none.
    func takers(of text: String) async -> [Taker] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let plugins = plugins()
        guard !text.isEmpty else { return plugins.map { Taker(id: $0.id, name: $0.name) } }
        return await Task.detached(priority: .userInitiated) {
            plugins.compactMap { plugin in
                let labels = plugin.matcher.find(in: text, at: .pasted).labels
                return labels.isEmpty ? nil : Taker(id: plugin.id, name: plugin.name, labels: labels)
            }
        }.value
    }

    static let noTicket = "This does not look like a ticket."

    /// What to tell the user when a pasted ticket was not added.
    struct AddProblem: Equatable {
        var message: String
        /// It is kept, and added once it can be looked up.
        var isWaiting = false
    }

    /// Links the tickets in what the user pasted to the pane's session. Nil when that worked.
    func add(pasted text: String, pane: String) async -> AddProblem? {
        guard let agent = agents().first(where: { $0.paneID == pane }), let session = agent.sessionID else { return nil }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let questions = await Self.questions(in: [(text, .folder(agent.directory))], reason: .pasted, plugins: plugins())
        guard !questions.isEmpty else { return AddProblem(message: Self.noTicket) }
        change { $0.change(ticketsOf: session, paneID: pane) { $0.ask(questions) } }
        var problem: AddProblem?
        var isFound = false
        for question in questions {
            switch await answer(question, session: session, pane: pane) {
            case .found: isFound = true
            case .notFound: problem = problem ?? AddProblem(message: "There is no ticket \(question.text), or you cannot see it.")
            case .unknown(let standing):
                // The note says why, also when it was dismissed before.
                if let message = standing?.message { dismissed.remove(message) }
                problem = problem ?? AddProblem(
                    message: "\(question.text) could not be looked up now. TTYrant will try again.", isWaiting: true)
            case nil: break
            }
        }
        return isFound ? nil : problem
    }

    // MARK: What stands in the way

    /// Why a ticket of the pane's session could not be looked up, unless the
    /// user has dismissed that.
    func note(for agent: Agent) -> TicketStanding? {
        agent.ticketQuestions.lazy.compactMap { self.standings[$0] }.first { standing in
            standing.message.map { !self.dismissed.contains($0) } ?? false
        }
    }

    func dismiss(_ note: TicketStanding) {
        if let message = note.message { dismissed.insert(message) }
    }
}

extension AgentTicket.Reason {
    /// Where the app looked.
    fileprivate var place: TicketPattern.Place {
        switch self {
        case .pasted, .linked: .pasted
        case .branch: .branch
        case .title: .title
        case .prompt: .prompt
        }
    }
}

extension AgentTicket {
    init(_ ticket: Ticket, plugin: String, reason: Reason) {
        self.init(
            plugin: plugin, ticket: ticket.id, key: ticket.key, title: ticket.title, url: ticket.url,
            status: ticket.status.name, progress: Progress(ticket.status.category),
            commentCount: ticket.commentCount, reason: reason)
    }
}

extension AgentTicket.Progress {
    init(_ category: Ticket.Status.Category) {
        self =
            switch category {
            case .toDo: .toDo
            case .inProgress: .inProgress
            case .done: .done
            }
    }
}
