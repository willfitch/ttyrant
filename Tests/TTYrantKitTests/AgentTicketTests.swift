import Foundation
import Testing
@testable import TTYrantKit

struct AgentTicketTests {
    private func ticket(_ number: Int, _ reason: AgentTicket.Reason, title: String = "T", status: String = "Open") -> AgentTicket {
        AgentTicket(
            plugin: "p", ticket: "o/r:\(number)", key: "KEY-\(number)", title: title, url: "https://example.com/i/\(number)",
            status: status, progress: .toDo, reason: reason)
    }

    private func event(_ json: String) throws -> AgentEvent {
        try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))
    }

    private func start(_ session: String, _ reason: String, in roster: inout AgentRoster) throws {
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"\#(reason)","session_id":"\#(session)"}"#))
    }

    @Test func proofOfWorkLinksWhatWasOnlyMentioned() {
        var held = SessionTickets()
        held.add(ticket(1, .prompt))
        #expect(held.linked.isEmpty)
        #expect(held.mentioned.map(\.key) == ["KEY-1"])
        held.add(ticket(1, .branch, title: "New"))
        #expect(held.linked.map(\.title) == ["New"])
        #expect(held.mentioned.isEmpty)
        // A mention takes nothing back.
        held.add(ticket(1, .prompt))
        #expect(held.linked.map(\.reason) == [.branch])
    }

    /// Seen to finish, it says when, and says nothing of it once saved.
    @Test func aTicketKnowsWhenItWasSeenToFinish() throws {
        var held = ticket(1, .branch), done = held
        done.progress = .done
        #expect(done.finished == nil)
        held.update(from: done)
        let finished = try #require(held.finished)
        held.update(from: done)
        #expect(held.finished == finished)
        #expect(try JSONDecoder().decode(AgentTicket.self, from: JSONEncoder().encode(held)).finished == nil)
        held.update(from: ticket(1, .branch))
        #expect(held.finished == nil)
    }

    @Test func aListShowsTheKeyWithoutItsRepository() {
        var ticket = ticket(1, .branch)
        #expect(ticket.shortKey == "KEY-1")
        ticket.key = "octo/app#12"
        #expect(ticket.shortKey == "#" + "12")
        ticket.key = "octo/app#"
        #expect(ticket.shortKey == "octo/app#")
    }

    @Test func theCommentsAreCountedAnewAndMayBeUnknown() throws {
        // As it was saved before there was a count.
        let saved = try JSONEncoder().encode(ticket(1, .branch))
        #expect(!String(decoding: saved, as: UTF8.self).contains("commentCount"))
        var held = SessionTickets(all: [try JSONDecoder().decode(AgentTicket.self, from: saved)])
        #expect(held.linked.map(\.commentCount) == [nil])
        var now = ticket(1, .branch)
        now.commentCount = 3
        held.update(now.id, from: now)
        #expect(held.linked.map(\.commentCount) == [3])
    }

    @Test func aRemovedTicketComesBackOnlyByHand() {
        var held = SessionTickets(all: [ticket(1, .prompt)])
        held.remove(ticket(1, .prompt).id)
        for reason in [AgentTicket.Reason.prompt, .branch, .title] {
            held.add(ticket(1, reason))
            #expect(held.linked.isEmpty && held.mentioned.isEmpty, "\(reason)")
        }
        held.add(ticket(1, .pasted))
        #expect(held.linked.map(\.reason) == [.pasted])
    }

    @Test func aLinkFindsThePanesThatWorkOnATicket() throws {
        var roster = AgentRoster()
        func start(_ pane: String, _ session: String, _ reason: String) throws {
            roster.apply(try #require(AgentEvent(paneID: pane, payload: Data(
                #"{"hook_event_name":"SessionStart","source":"\#(reason)","session_id":"\#(session)"}"#.utf8))))
            roster.apply(try #require(AgentEvent(paneID: pane, payload: Data(
                #"{"hook_event_name":"UserPromptSubmit","session_id":"\#(session)","prompt":"go"}"#.utf8))))
        }
        try start("a", "s1", "startup")
        try start("b", "s2", "startup")
        roster.change(ticketsOf: "s1", paneID: "a") { $0.add(ticket(1, .branch)) }
        roster.change(ticketsOf: "s2", paneID: "b") { $0.add(ticket(1, .prompt)) }
        // The one it was only mentioned to does not work on it.
        #expect(roster.panes(onTicket: "key-1") == ["a"])
        #expect(roster.panes(onTicket: "KEY-11").isEmpty)
        #expect(roster.panes(onTicket: "1").isEmpty)
        // One that works on it now comes before one that did before a `/clear`.
        try start("a", "s3", "clear")
        #expect(roster.panes(onTicket: "KEY-1") == ["a"])
        roster.link(ticket: ticket(1, .prompt).id, paneID: "b")
        #expect(roster.panes(onTicket: "KEY-1") == ["b", "a"])
        roster.remove(ticket: ticket(1, .prompt).id, earlier: false, paneID: "b")
        #expect(roster.panes(onTicket: "KEY-1") == ["a"])
    }

    @Test func aPastSessionIsFoundByATicketItWorkedOn() {
        let saved = TurnArchive(
            sessionID: "s", transcriptPath: "/t", turns: [], tickets: SessionTickets(all: [ticket(1, .branch), ticket(2, .prompt)]))
        #expect(SessionRecord(saved).works(onTicket: "key-1"))
        #expect(!SessionRecord(saved).works(onTicket: "KEY-2"))
    }

    @Test func onlyTheLatestQuestionsAreKept() {
        var held = SessionTickets()
        let questions = (0..<60).map { TicketQuestion(plugin: "p", text: "\($0)", reason: .prompt, remote: nil) }
        held.ask(questions)
        held.ask([questions[59]])
        #expect(held.questions == Array(questions.suffix(SessionTickets.questionLimit)))
        held.answer(questions[59], with: nil)
        #expect(held.questions.last == questions[58])
        #expect(held.all.isEmpty)
    }

    /// Each session keeps its own, and an answer can come after a `/clear`.
    @Test func aTicketStaysWithItsSession() throws {
        var roster = AgentRoster()
        try start("s1", "startup", in: &roster)
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"go"}"#))
        try start("s2", "clear", in: &roster)
        roster.change(ticketsOf: "s1", paneID: "p") { $0.add(ticket(1, .branch)); $0.add(ticket(2, .prompt)) }
        roster.change(ticketsOf: "s2", paneID: "p") { $0.add(ticket(3, .branch)) }
        roster.change(ticketsOf: "other", paneID: "p") { $0.add(ticket(4, .branch)) }
        var agent = try #require(roster["p"])
        #expect(agent.tickets.map(\.key) == ["KEY-3"])
        #expect(agent.earlierTickets.map(\.key) == ["KEY-1"])
        #expect(agent.sessionTickets["other"] == nil)

        roster.clearDone(pullRequests: [], tickets: [ticket(1, .branch).id], paneID: "p")
        agent = try #require(roster["p"])
        #expect(agent.earlierTickets.isEmpty && agent.clearedDone.tickets == [ticket(1, .branch).id])
        // Clear only hides: search still finds it.
        #expect(SessionRecord(agent).matchNames(SearchQuery("KEY-1")) != nil)
        roster.undoClearingDone(paneID: "p")
        #expect(roster["p"]?.earlierTickets.map(\.key) == ["KEY-1"])
        #expect(roster["p"]?.clearedDone.tickets == [])

        roster.remove(ticket: ticket(1, .branch).id, earlier: true, paneID: "p")
        agent = try #require(roster["p"])
        #expect(agent.earlierTickets.isEmpty && agent.tickets.count == 1)
        #expect(SessionRecord(agent).matchNames(SearchQuery("KEY-1")) == nil)

        try start("s3", "startup", in: &roster)
        #expect(roster["p"]?.sessionTickets.isEmpty == true)
    }

    @Test func linkingAndUpdating() throws {
        var roster = AgentRoster()
        try start("s1", "startup", in: &roster)
        roster.change(ticketsOf: "s1", paneID: "p") { $0.add(ticket(1, .prompt)) }
        roster.link(ticket: ticket(1, .prompt).id, paneID: "p")
        roster.update(ticket: ticket(1, .prompt).id, from: ticket(1, .prompt, status: "Closed"))
        #expect(roster["p"]?.tickets.map(\.status) == ["Closed"])
        #expect(roster["p"]?.tickets.map(\.reason) == [.linked])
    }

    @Test func restoringKeepsWhatWasSavedAndWhatWasFoundSince() throws {
        var saved = SessionTickets(all: [ticket(1, .prompt), ticket(2, .branch)])
        saved.remove(ticket(2, .branch).id)
        saved.ask([TicketQuestion(plugin: "p", text: "9", reason: .prompt, remote: nil)])
        var roster = AgentRoster()
        try start("s1", "resume", in: &roster)
        roster.change(ticketsOf: "s1", paneID: "p") { $0.add(ticket(1, .title)); $0.add(ticket(2, .branch)) }
        roster.restore(TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [], tickets: saved), paneID: "p")
        #expect(roster["p"]?.tickets.map(\.key) == ["KEY-1"])
        #expect(roster["p"]?.ticketQuestions.map(\.text) == ["9"])
    }

    @Test func onlyWhatTheUserTypedIsTheirs() throws {
        #expect(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt":"do 5"}"#).askedByUser == "do 5")
        #expect(try event(#"{"hook_event_name":"Stop","session_id":"s","prompt":"do 5"}"#).askedByUser == nil)
        #expect(try event(
            #"{"hook_event_name":"UserPromptSubmit","session_id":"s","agent_id":"a1","prompt":"do 5"}"#).askedByUser == nil)
        let woken = "<task-notification><task-id>b1</task-id><status>completed</status><summary>issue 5</summary></task-notification>"
        #expect(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt":"\#(woken)"}"#).askedByUser == nil)
    }

    @Test(arguments: ["key-12", "12", "issue 12", "ticket 12", "https://example.com/i/12", "example.com/i/12/", "https://www.example.com/i/12#note"])
    func aSessionIsFoundByItsTicket(text: String) throws {
        var saved = TurnArchive(sessionID: "s", transcriptPath: nil, turns: [], tickets: .init(all: [ticket(12, .branch)]))
        let linked = try #require(SessionRecord(saved).matchNames(SearchQuery(text)))
        #expect(linked.score.rank == .pullRequest)
        #expect(linked.detail == "Works on KEY-12 · T")
        saved.tickets = [ticket(12, .prompt)]
        let mentioned = try #require(SessionRecord(saved).matchNames(SearchQuery(text)))
        #expect(mentioned.score < linked.score)
        #expect(mentioned.detail == "Mentions KEY-12 · T")
    }

    @Test(arguments: ["key-1", "1", "https://example.com/i/1", "https://example.com/i/123"])
    func anotherNumberIsNotTheTicketAskedFor(text: String) {
        let saved = TurnArchive(sessionID: "s", transcriptPath: nil, turns: [], tickets: .init(all: [ticket(12, .branch)]))
        #expect(SessionRecord(saved).matchNames(SearchQuery(text))?.score.rank != .pullRequest)
    }
}
