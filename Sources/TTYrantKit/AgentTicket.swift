import Foundation

/// A ticket a session works on, or was only told of, as its plugin last
/// said it stands.
public struct AgentTicket: Codable, Equatable, Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        public var plugin: String
        public var ticket: String

        public init(plugin: String, ticket: String) {
            self.plugin = plugin
            self.ticket = ticket
        }
    }

    /// Why the session has it.
    public enum Reason: String, Codable, Sendable {
        /// The user pasted it into the panel.
        case pasted
        /// It was in a prompt, and the user said that the session works on it.
        case linked
        /// It is in the branch of a tree the session works in.
        case branch
        /// It is in the title of a pull request the session opened.
        case title
        /// It was in a prompt, which proves no work on it.
        case prompt
    }

    public enum Progress: String, Codable, Sendable {
        case toDo, inProgress, done
    }

    /// The id of the plugin it is from.
    public var plugin: String
    /// What the plugin knows it by, which means nothing to the app.
    public var ticket: String
    public var key: String
    public var title: String
    public var url: String
    /// The platform's own word for how it stands.
    public var status: String
    public var progress: Progress
    /// Nil when its plugin does not say, or it was saved before they did.
    public var commentCount: Int?
    public var reason: Reason
    /// The user has said that it is not the session's. It is kept, so that
    /// finding it again does not list it again.
    public var isRemoved = false
    /// When it was seen to be done; nil when it is not, or was already when
    /// it was found. Not saved.
    public internal(set) var finished: Date?

    private enum CodingKeys: String, CodingKey {
        case plugin, ticket, key, title, url, status, progress, commentCount, reason, isRemoved
    }

    public init(
        plugin: String, ticket: String, key: String, title: String, url: String, status: String, progress: Progress,
        commentCount: Int? = nil, reason: Reason
    ) {
        self.plugin = plugin
        self.ticket = ticket
        self.key = key
        self.title = title
        self.url = url
        self.status = status
        self.progress = progress
        self.commentCount = commentCount
        self.reason = reason
    }

    public var id: ID { ID(plugin: plugin, ticket: ticket) }
    /// The key without the repository in front of a number, which a list has no room for.
    public var shortKey: String {
        guard let sign = key.lastIndex(of: "#"), key[sign...].dropFirst().wholeMatch(of: /[0-9]+/) != nil else { return key }
        return String(key[sign...])
    }
    /// Whether the session works on it, or only had it mentioned.
    public var isLinked: Bool { reason != .prompt }

    /// Takes how another copy says it stands, and nothing else of it.
    public mutating func update(from other: AgentTicket) {
        if other.progress != .done { finished = nil } else if progress != .done { finished = other.finished ?? Date() }
        (key, title, url) = (other.key, other.title, other.url)
        (status, progress, commentCount) = (other.status, other.progress, other.commentCount)
    }
}

/// A text that looks like a ticket, of which its plugin has not said yet
/// whether it is one.
public struct TicketQuestion: Codable, Hashable, Sendable {
    /// The id of the plugin whose pattern matched.
    public var plugin: String
    public var text: String
    /// What the session has to do with it if it is one.
    public var reason: AgentTicket.Reason
    /// The remote of the repository it was seen in, without credentials.
    public var remote: String?

    public init(plugin: String, text: String, reason: AgentTicket.Reason, remote: String?) {
        self.plugin = plugin
        self.text = text
        self.reason = reason
        self.remote = remote
    }
}

/// One session's tickets.
public struct SessionTickets: Equatable, Sendable {
    /// Oldest first, those the user has removed among them.
    public private(set) var all: [AgentTicket]
    /// What is still to be looked up, oldest first.
    public private(set) var questions: [TicketQuestion]
    /// Those that were done and the user has cleared. The session
    /// keeps them, and is found by them. Not saved: resuming the session
    /// takes this back.
    var hidden: Set<AgentTicket.ID> = []

    /// How many questions are kept while there is no answer; the oldest go first.
    public static let questionLimit = 50

    public init(all: [AgentTicket] = [], questions: [TicketQuestion] = []) {
        self.all = all
        self.questions = questions
    }

    public var linked: [AgentTicket] { all.filter { $0.isLinked && !$0.isRemoved } }
    public var mentioned: [AgentTicket] { all.filter { !$0.isLinked && !$0.isRemoved } }

    public mutating func ask(_ asked: [TicketQuestion]) {
        for question in asked where !questions.contains(question) { questions.append(question) }
        if questions.count > Self.questionLimit { questions.removeFirst(questions.count - Self.questionLimit) }
    }

    /// The plugin has answered: with a ticket, or that there is none.
    public mutating func answer(_ question: TicketQuestion, with ticket: AgentTicket?) {
        questions.removeAll { $0 == question }
        if let ticket { add(ticket) }
    }

    /// Adds a ticket, or what is new of one it has. Proof of work links one
    /// that was only mentioned. One the user removed stays removed, until
    /// they paste it themselves.
    public mutating func add(_ ticket: AgentTicket) {
        guard let index = all.firstIndex(where: { $0.id == ticket.id }) else {
            all.append(ticket)
            return
        }
        all[index].update(from: ticket)
        if ticket.reason == .pasted {
            if all[index].isRemoved || !all[index].isLinked { all[index].reason = .pasted }
            all[index].isRemoved = false
            hidden.remove(ticket.id)
        } else if !all[index].isLinked {
            all[index].reason = ticket.reason
        }
    }

    mutating func link(_ id: AgentTicket.ID) {
        guard let index = all.firstIndex(where: { $0.id == id }), !all[index].isLinked else { return }
        all[index].reason = .linked
    }

    mutating func remove(_ id: AgentTicket.ID) {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        all[index].isRemoved = true
    }

    /// Asked again by its id, the plugin says how a ticket stands now.
    mutating func update(_ id: AgentTicket.ID, from ticket: AgentTicket) {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        all[index].update(from: ticket)
    }

    /// Adds what is known now to what was saved, dropping nothing.
    static func merged(saved: SessionTickets, found: SessionTickets) -> SessionTickets {
        var merged = SessionTickets(all: saved.all)
        for ticket in found.all {
            merged.add(ticket)
            if ticket.isRemoved { merged.remove(ticket.id) }
        }
        merged.ask(saved.questions + found.questions)
        merged.hidden = found.hidden
        return merged
    }
}

extension AgentEvent {
    /// What the user asked, when that is what this event reports: not a
    /// subagent's prompt, nor one the app or background work woke Claude with.
    public var askedByUser: String? {
        guard name == "UserPromptSubmit", subagentID == nil, let prompt, PullRequestNews.lines(in: prompt) == nil,
            Agent.TaskNotification.all(in: prompt).isEmpty
        else { return nil }
        return prompt
    }
}

extension Agent {
    /// The tickets the current session works on, oldest first.
    public var tickets: [AgentTicket] { sessionTickets[sessionID ?? ""]?.linked ?? [] }
    /// Those only mentioned in its prompts.
    public var mentionedTickets: [AgentTicket] { sessionTickets[sessionID ?? ""]?.mentioned ?? [] }
    /// What the current session waits to have looked up.
    public var ticketQuestions: [TicketQuestion] { sessionTickets[sessionID ?? ""]?.questions ?? [] }
    /// Those its sessions before a `/clear` worked on, without any the current
    /// one works on too or the user has hidden or removed, in the order of
    /// `earlierPullRequests`.
    public var earlierTickets: [AgentTicket] {
        var seen = Set(tickets.map(\.id))
        return earlierSessions(of: sessionTickets.keys).flatMap { session in
            sessionTickets[session].map { held in held.linked.filter { !held.hidden.contains($0.id) } } ?? []
        }.filter { seen.insert($0.id).inserted }
    }

    /// Whether the user has cleared one of the current session's from the list.
    public func hides(ticket id: AgentTicket.ID) -> Bool { sessionTickets[sessionID ?? ""]?.hidden.contains(id) == true }

    /// Takes a ticket off the current session, or off those before a `/clear`
    /// that show it: one that others have too stays theirs.
    mutating func remove(ticket id: AgentTicket.ID, earlier: Bool) {
        let current = sessionID ?? ""
        for (session, held) in sessionTickets where (session != current) == earlier {
            // One only mentioned before the `/clear` is not on show there.
            guard !earlier || held.linked.contains(where: { $0.id == id }) && !held.hidden.contains(id) else { continue }
            sessionTickets[session]?.remove(id)
        }
    }

    /// Whether it still has a session: a new Claude in its pane drops those before it.
    func has(session: String) -> Bool {
        session == sessionID ?? "" || heldSessions.contains(session) || sessionTickets[session] != nil
    }
}

extension AgentRoster {
    /// Changes the tickets of a session, which need not be the pane's current
    /// one: an answer can come after a `/clear`.
    public mutating func change(
        ticketsOf session: String, paneID: String, _ body: (inout SessionTickets) -> Void
    ) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }), agents[agent].has(session: session) else { return }
        var held = agents[agent].sessionTickets[session] ?? SessionTickets()
        body(&held)
        if held != agents[agent].sessionTickets[session] ?? SessionTickets() { agents[agent].sessionTickets[session] = held }
    }

    /// Says in every session that has a ticket how it stands now.
    public mutating func update(ticket id: AgentTicket.ID, from ticket: AgentTicket) {
        for agent in agents.indices {
            for session in agents[agent].sessionTickets.keys { agents[agent].sessionTickets[session]?.update(id, from: ticket) }
        }
    }

    /// The user says that the pane's session works on a ticket it had mentioned.
    public mutating func link(ticket id: AgentTicket.ID, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].sessionTickets[agents[agent].sessionID ?? ""]?.link(id)
    }

    /// The user says a ticket is not the session's, or not that of the
    /// sessions before a `/clear`.
    public mutating func remove(ticket id: AgentTicket.ID, earlier: Bool, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].remove(ticket: id, earlier: earlier)
    }
}
