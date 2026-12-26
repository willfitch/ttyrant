import AppKit
import Foundation
import os
import PluginHost
import PluginKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// Finding tickets, from what the hooks report to what the detail lists. The
/// plugin is made up, and so is its platform: the app knows none.
@MainActor
struct TicketFinderTests {
    /// What the plugin answers, and what it was asked.
    private final class Platform: Sendable {
        struct State {
            var answers: [String: TicketAnswer] = [:]
            var asked: [String] = []
            /// The tickets read again.
            var read: [String] = []
            var fails = false
        }
        let state = OSAllocatedUnfairLock(initialState: State())

        func set(_ text: String, _ answer: TicketAnswer) { state.withLock { $0.answers[text] = answer } }
        var asked: [String] { state.withLock(\.asked) }
        var read: [String] { state.withLock(\.read) }

        var plugin: TicketPlugin {
            TicketPlugin(
                id: "made-up",
                matcher: TicketMatcher([
                    .init(label: "Keys", expression: #"\bTKT-[0-9]+"#, places: [.prompt, .branch, .title, .pasted])
                ]),
                resolve: { [state] text, place, remote in
                    try state.withLock {
                        $0.asked.append("\(text) \(place.rawValue) \(remote ?? "-")")
                        if $0.fails { throw CancellationError() }
                        return $0.answers[text] ?? TicketAnswer()
                    }
                },
                ticket: { [state] id in
                    try state.withLock {
                        $0.read.append(id)
                        if $0.fails { throw CancellationError() }
                        return $0.answers[id] ?? TicketAnswer()
                    }
                })
        }
    }

    private static func ticket(_ key: String, _ status: String = "Open") -> TicketAnswer {
        TicketAnswer(ticket: Ticket(
            id: key, key: key, title: "Title of \(key)", url: "https://example.com/\(key)",
            status: .init(name: status, category: .toDo)))
    }

    private static let refused = TicketAnswer(standing: TicketStanding(
        .notAuthorized, message: "An owner of acme has to approve TTYrant.", url: "https://example.com/approve"))

    private func open(_ platform: Platform, archive: URL? = nil) -> AgentStore {
        // No `gh` there: nothing is asked of GitHub.
        let store = AgentStore(archive: archive, cli: GitHubCLI(places: ["/nonexistent"]))
        store.tickets.plugins = { [platform.plugin] }
        return store
    }

    private func send(_ json: String, to store: AgentStore) throws {
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
    }

    private func start(_ store: AgentStore, _ reason: String = "startup", folder: String? = nil) throws {
        let cwd = folder.map { #","cwd":"\#($0)""# } ?? ""
        try send(#"{"hook_event_name":"SessionStart","source":"\#(reason)","session_id":"s"\#(cwd)}"#, to: store)
    }

    private func prompt(_ text: String, to store: AgentStore, folder: String? = nil) throws {
        let cwd = folder.map { #","cwd":"\#($0)""# } ?? ""
        try send(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt":"\#(text)"\#(cwd)}"#, to: store)
    }

    @Test func aPromptOnlyMentionsATicket() async throws {
        let platform = Platform()
        platform.set("TKT-1", Self.ticket("TKT-1"))
        let store = open(platform)
        try start(store)
        try prompt("see TKT-1, and TKT-2 which is none", to: store)
        await waitUntil { store.roster["p"]?.mentionedTickets.count == 1 && store.roster["p"]?.ticketQuestions.isEmpty == true }
        #expect(store.roster["p"]?.mentionedTickets.map(\.key) == ["TKT-1"])
        #expect(store.roster["p"]?.tickets.isEmpty == true)
        // The plugin gets what matched, not the prompt.
        #expect(platform.asked == ["TKT-1 prompt -", "TKT-2 prompt -"])

        let id = try #require(store.roster["p"]?.mentionedTickets.first?.id)
        store.link(ticket: id, paneID: "p")
        #expect(store.roster["p"]?.tickets.map(\.reason) == [.linked])
        store.remove(ticket: id, earlier: false, paneID: "p")
        #expect(store.roster["p"]?.tickets.isEmpty == true)
    }

    @Test func whatClaudeSaysAndRunsNamesNoTicket() async throws {
        let platform = Platform()
        let store = open(platform)
        try start(store)
        try send(
            #"{"hook_event_name":"PostToolUse","session_id":"s","tool_name":"Bash","tool_input":{"command":"echo TKT-1"},"tool_response":{"stdout":"TKT-1"}}"#,
            to: store)
        try send(#"{"hook_event_name":"Stop","session_id":"s","last_assistant_message":"Did TKT-1"}"#, to: store)
        try prompt("TKT-9", to: store)
        await waitUntil { !platform.asked.isEmpty }
        #expect(platform.asked == ["TKT-9 prompt -"])
    }

    /// The branch of the tree it works in is proof, with the remote to look
    /// in, and the default branch is not.
    @Test func theBranchLinksATicket() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-tickets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for command in [
            ["init", "-q", "-b", "fix/TKT-3-login"],
            ["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "a"],
            ["remote", "add", "origin", "https://me:secret@example.com/acme/shop.git"],
        ] { #expect(Git.run(command, in: repo.path) != nil) }
        let platform = Platform()
        platform.set("TKT-3", Self.ticket("TKT-3"))
        let store = open(platform)
        for _ in 0..<2 {
            store.tickets.look(inBranchesOf: [repo.path], session: "s", pane: "p")
        }
        try start(store)
        store.tickets.look(inBranchesOf: [repo.path], session: "s", pane: "p")
        await waitUntil { store.roster["p"]?.tickets.isEmpty == false }
        #expect(store.roster["p"]?.tickets.map(\.reason) == [.branch])
        #expect(platform.asked.contains("TKT-3 branch https://example.com/acme/shop.git"))

        // The branch the remote calls its default.
        #expect(Git.run(["update-ref", "refs/remotes/origin/fix/TKT-3-login", "HEAD"], in: repo.path) != nil)
        #expect(Git.run(
            ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/fix/TKT-3-login"], in: repo.path) != nil)
        let other = Platform()
        let second = open(other)
        try start(second)
        second.tickets.look(inBranchesOf: [repo.path], session: "s", pane: "p")
        try prompt("TKT-8", to: second)
        await waitUntil { !other.asked.isEmpty }
        #expect(!other.asked.contains { $0.contains("branch") })
    }

    @Test func theTitleOfAPullRequestLinksATicketInItsRepository() async throws {
        let platform = Platform()
        platform.set("TKT-4", Self.ticket("TKT-4"))
        let store = open(platform)
        try start(store)
        store.tickets.look(inTitles: ["https://example.com/acme/shop/pull/7": "TKT-4: fix"], session: "s", pane: "p")
        await waitUntil { store.roster["p"]?.tickets.isEmpty == false }
        #expect(store.roster["p"]?.tickets.map(\.reason) == [.title])
        #expect(platform.asked == ["TKT-4 title https://example.com/acme/shop"])
    }

    /// Kept aside with the reason to show, also across a relaunch, and listed
    /// once the plugin can tell.
    @Test func whatCannotBeKnownYetIsAskedAgain() async throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-tickets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: archive) }
        let platform = Platform()
        platform.set("TKT-5", Self.refused)
        let first = open(platform, archive: archive)
        try start(first)
        try prompt("do TKT-5", to: first)
        func note(_ store: AgentStore) -> TicketStanding? { store.roster["p"].flatMap(store.tickets.note) }
        await waitUntil { note(first) != nil }
        #expect(note(first) == Self.refused.standing)
        #expect(first.roster["p"]?.mentionedTickets.isEmpty == true)
        // Not before its time.
        first.tickets.retry()
        first.tickets.dismiss(try #require(note(first)))
        #expect(note(first) == nil)
        first.saveNow(synchronously: true)
        #expect(TurnArchive.load(sessionID: "s", from: archive)?.ticketQuestions?.map(\.text) == ["TKT-5"])

        let second = open(platform, archive: archive)
        try start(second, "resume")
        await waitUntil { note(second) != nil }
        platform.set("TKT-5", Self.ticket("TKT-5"))
        second.tickets.retry(now: true)
        await waitUntil { second.roster["p"]?.mentionedTickets.isEmpty == false }
        #expect(note(second) == nil)
        second.saveNow(synchronously: true)
        let saved = try #require(TurnArchive.load(sessionID: "s", from: archive))
        #expect(saved.tickets?.map(\.key) == ["TKT-5"] && saved.ticketQuestions == nil)
    }

    @Test func aFailureIsNotTriedAgainAtOnce() async throws {
        let platform = Platform()
        platform.state.withLock { $0.fails = true }
        let store = open(platform)
        try start(store)
        try prompt("TKT-6", to: store)
        await waitUntil { platform.asked.count == 1 }
        // Until its answer is in, a retry is turned away for being under way.
        for _ in 0..<20 {
            store.tickets.retry()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(platform.asked.count == 1)
        #expect(store.roster["p"]?.ticketQuestions.count == 1)
    }

    /// Two agents on one ticket, whose detail is open.
    @Test func whatIsOnScreenIsReadAgainOnceForEventsCloseTogether() async throws {
        let platform = Platform()
        platform.set("TKT-1", Self.ticket("TKT-1"))
        let store = open(platform)
        for pane in ["p", "q"] {
            for event in [#""SessionStart","source":"startup""#, #""UserPromptSubmit","prompt":"TKT-1""#] {
                store.apply(try #require(AgentEvent(
                    paneID: pane, payload: Data(#"{"session_id":"\#(pane)","hook_event_name":\#(event)}"#.utf8))))
            }
        }
        func statuses() -> [String] { ["p", "q"].flatMap { store.roster[$0]?.mentionedTickets.map(\.status) ?? [] } }
        await waitUntil { statuses() == ["Open", "Open"] }
        let finder = store.tickets
        // Dates of its own, as the tests may wait long for the main thread.
        let asked = Date() + 1000
        let later = asked + TicketFinder.recentDelay
        finder.wasRead(try #require(store.roster["p"]?.mentionedTickets.first?.id), at: asked)

        // Closed, they are left alone.
        finder.refreshShown(at: later)
        let details = ["p", "q"].map { pane in Task { await finder.keepCurrent(pane: pane) } }
        defer { details.forEach { $0.cancel() } }
        // Lets both begin. Asked about just now, the ticket is not read for that.
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read.isEmpty)

        platform.set("TKT-1", Self.ticket("TKT-1", "Closed"))
        for _ in 0..<3 { finder.refreshShown(at: later) }
        await waitUntil { statuses() == ["Closed", "Closed"] }
        finder.refreshShown(at: later + TicketFinder.recentDelay - 1)
        // The events themselves, all within the time.
        store.isInFront(true)
        store.wokeUp()
        try send(#"{"hook_event_name":"Stop","session_id":"p"}"#, to: store)
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read == ["TKT-1"])

        // One that cannot be read stays as it was.
        platform.state.withLock { $0.fails = true }
        finder.refreshShown(at: later + TicketFinder.recentDelay)
        finder.refreshShown(at: later + TicketFinder.recentDelay)
        await waitUntil { platform.read.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(statuses() == ["Closed", "Closed"])

        for detail in details {
            detail.cancel()
            await detail.value
        }
        finder.refreshShown(at: later + 1000)
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read.count == 2)
    }

    /// Each event reaches the tickets of a detail that is open.
    @Test(arguments: ["front", "wake", "turn", "opened"]) func anEventReadsTheTicketsAgain(_ event: String) async throws {
        let platform = Platform()
        platform.set("TKT-1", Self.ticket("TKT-1"))
        let store = open(platform)
        try start(store)
        try prompt("TKT-1", to: store)
        await waitUntil { store.roster["p"]?.mentionedTickets.isEmpty == false }
        let finder = store.tickets
        let id = try #require(store.roster["p"]?.mentionedTickets.first?.id)
        var detail: Task<Void, Never>?
        defer { detail?.cancel() }
        func openDetail() { detail = Task { await finder.keepCurrent(pane: "p") } }
        if event != "opened" {
            finder.wasRead(id, at: Date() + 1000)
            openDetail()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(platform.read.isEmpty)
        finder.wasRead(id, at: Date() - TicketFinder.recentDelay - 1)
        switch event {
        case "front": store.isInFront(true)
        case "wake": store.wokeUp()
        case "turn": try send(#"{"hook_event_name":"Stop","session_id":"s"}"#, to: store)
        default: openDetail()
        }
        await waitUntil { !platform.read.isEmpty }
        #expect(platform.read == ["TKT-1"])
    }

    /// The panels themselves, taken out of the window and put back as the docks do it.
    @Test(arguments: ["detail", "ticket"]) func aClosedPanelAsksNothingUntilItIsOpenedAgain(_ panel: String) async throws {
        let platform = Platform()
        platform.set("TKT-1", Self.ticket("TKT-1"))
        let store = open(platform)
        try start(store)
        try prompt("TKT-1", to: store)
        await waitUntil { store.roster["p"]?.mentionedTickets.isEmpty == false }
        let ticket = try #require(store.roster["p"]?.mentionedTickets.first)
        let agents = AgentsPanelModel(store: store)
        agents.activePane = "p"
        let tickets = TicketsPanelModel(finder: store.tickets)
        tickets.restore(ticket)
        let view = panel == "detail" ? AgentDetailView.hosted(agents) : TicketsPanelView.hosted(tickets)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let dock = try #require(window.contentView)
        view.frame = dock.bounds
        window.orderFrontRegardless()
        /// Long enough ago for an event to ask again, and not for the timer.
        func age() {
            let date = Date() - TicketFinder.recentDelay - 1
            store.tickets.wasRead(ticket.id, at: date)
            tickets.isTried(at: date)
        }
        age()
        dock.addSubview(view)
        #expect(await waitUntil { platform.read.count == 1 && !tickets.isLoading })

        view.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(200))
        age()
        tickets.refreshShown()
        store.isInFront(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(platform.read.count == 1)

        age()
        dock.addSubview(view)
        #expect(await waitUntil { platform.read.count == 2 })
    }

    /// Thrown or said, as the plugins say when there is no network.
    @Test(arguments: [true, false]) func aReadingThatFailedIsSoonTriedAgain(_ isThrown: Bool) async throws {
        let platform = Platform()
        platform.set("TKT-1", Self.ticket("TKT-1"))
        let store = open(platform)
        try start(store)
        #expect(await store.tickets.add(pasted: "TKT-1", pane: "p") == nil)
        let finder = store.tickets
        let id = try #require(store.roster["p"]?.tickets.first?.id)
        let now = Date() + 1000
        finder.wasRead(id, at: now)
        let detail = Task { await finder.keepCurrent(pane: "p") }
        defer { detail.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        if isThrown { platform.state.withLock { $0.fails = true } }
        platform.set("TKT-1", TicketAnswer(standing: TicketStanding(.unreachable, message: "No network.")))
        let woke = now + TicketFinder.recentDelay
        finder.refreshShown(at: woke)
        await waitUntil { platform.read.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.roster["p"]?.tickets.map(\.status) == ["Open"])
        // Not at each switch back and forth.
        finder.refreshShown(at: woke + TicketFinder.failedReadDelay - 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read.count == 1)

        platform.state.withLock { $0.fails = false }
        platform.set("TKT-1", Self.ticket("TKT-1", "Closed"))
        finder.refreshShown(at: woke + TicketFinder.failedReadDelay)
        await waitUntil { store.roster["p"]?.tickets.map(\.status) == ["Closed"] }
        #expect(platform.read.count == 2)
    }

    /// Of two readings under way, only what the later one says counts.
    @Test func anOlderAnswerDoesNotReplaceANewerOne() async throws {
        let platform = Platform()
        platform.set("TKT-1", Self.ticket("TKT-1"))
        let store = open(platform)
        try start(store)
        #expect(await store.tickets.add(pasted: "TKT-1", pane: "p") == nil)
        let finder = store.tickets
        let id = try #require(store.roster["p"]?.tickets.first?.id)
        func status() -> String? { store.roster["p"]?.tickets.first?.status }
        let older = finder.beginReading(id)
        let newer = finder.beginReading(id)
        finder.finish(newer, with: Self.ticket("TKT-1", "Closed"), reason: .pasted)
        finder.finish(older, with: Self.ticket("TKT-1", "Open"), reason: .pasted)
        #expect(status() == "Closed")

        // While one is under way, an event starts no other.
        let detail = Task { await finder.keepCurrent(pane: "p") }
        defer { detail.cancel() }
        let slow = finder.beginReading(id)
        try await Task.sleep(for: .milliseconds(50))
        finder.refreshShown(at: Date() + 1000)
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read.isEmpty)
        finder.finish(slow, with: Self.ticket("TKT-1", "Open"), reason: .pasted)
        #expect(status() == "Open")
        finder.refreshShown(at: Date() + 1000)
        #expect(await waitUntil { platform.read.count == 1 })
    }

    /// Done before the user last asked something, or cleared: the detail has no row for it.
    @Test func anEventDoesNotReadWhatWasDoneLongAgo() async throws {
        let platform = Platform()
        for key in ["TKT-1", "TKT-2"] { platform.set(key, Self.ticket(key)) }
        let store = open(platform)
        try start(store)
        for key in ["TKT-1", "TKT-2"] { #expect(await store.tickets.add(pasted: key, pane: "p") == nil) }
        let finder = store.tickets
        let done = TicketAnswer(ticket: Ticket(
            id: "TKT-1", key: "TKT-1", title: "Title", url: "https://example.com", status: .init(name: "Done", category: .done)))
        let ids = try #require(store.roster["p"]?.tickets.map(\.id))
        finder.finish(finder.beginReading(ids[0]), with: done, reason: .pasted)
        try prompt("next", to: store)
        let now = Date() + 1000
        for id in ids { finder.wasRead(id, at: now) }
        let detail = Task { await finder.keepCurrent(pane: "p") }
        defer { detail.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        finder.refreshShown(at: now + 1000)
        await waitUntil { !platform.read.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read == ["TKT-2"])
    }

    /// Also with the detail closed.
    @Test func theEndOfATurnReachesThePanelsWithTheAgentsTickets() async throws {
        let platform = Platform()
        platform.set("TKT-1", Self.ticket("TKT-1"))
        let store = open(platform)
        try start(store)
        #expect(await store.tickets.add(pasted: "TKT-1", pane: "p") == nil)
        let ticket = try #require(store.roster["p"]?.tickets.first)
        var other = ticket
        other.ticket = "TKT-2"
        let panels = [ticket, other].map { ticket in
            let panel = TicketsPanelModel(finder: store.tickets)
            panel.restore(ticket)
            panel.isTried(at: Date() + 1000)
            return panel
        }
        store.tickets.onRefresh = { ids, date in panels.forEach { $0.refreshShown(among: ids, at: date) } }
        let keepers = panels.map { panel in Task { await panel.keepCurrent() } }
        defer { keepers.forEach { $0.cancel() } }
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read.isEmpty)
        panels.forEach { $0.isTried(at: Date() - TicketFinder.recentDelay) }
        try send(#"{"hook_event_name":"Stop","session_id":"s"}"#, to: store)
        #expect(await waitUntil { panels[0].shown?.ticket != nil })
        try await Task.sleep(for: .milliseconds(50))
        #expect(platform.read == ["TKT-1"])
    }

    @Test func pastingLinksOrSaysWhyNot() async throws {
        let platform = Platform()
        platform.set("TKT-7", Self.ticket("TKT-7"))
        platform.set("TKT-5", Self.refused)
        let store = open(platform)
        try start(store)
        #expect(await store.tickets.add(pasted: "hello", pane: "p")?.message == "This does not look like a ticket.")
        #expect(await store.tickets.add(pasted: "TKT-404", pane: "p")?.message == "There is no ticket TKT-404, or you cannot see it.")
        #expect(await store.tickets.add(pasted: " TKT-7\n", pane: "p") == nil)
        #expect(store.roster["p"]?.tickets.map(\.reason) == [.pasted])
        // Removed and pasted again: the user means it.
        store.remove(ticket: .init(plugin: "made-up", ticket: "TKT-7"), earlier: false, paneID: "p")
        #expect(await store.tickets.add(pasted: "TKT-7", pane: "p") == nil)
        #expect(store.roster["p"]?.tickets.count == 1)
        // The note says why, and what was typed stays.
        let problem = await store.tickets.add(pasted: "TKT-5", pane: "p")
        #expect(problem == .init(message: "TKT-5 could not be looked up now. TTYrant will try again.", isWaiting: true))
        #expect(store.roster["p"].flatMap(store.tickets.note) == Self.refused.standing)
    }

    /// The plugin only knows that it was given no sign-in.
    @Test func aSignInThatCouldNotBeReadIsTheReasonGiven() async throws {
        let platform = Platform()
        platform.set("TKT-8", TicketAnswer(standing: TicketStanding(.signedOut, message: "Sign in.", url: "https://example.com")))
        let store = open(platform)
        try start(store)
        func note() -> TicketStanding? { store.roster["p"].flatMap(store.tickets.note) }
        #expect(await store.tickets.add(pasted: "TKT-8", pane: "p")?.isWaiting == true)
        #expect(note()?.message == "Sign in.")

        let trouble = SignInTrouble()
        store.tickets.signInTrouble = { $0 == "made-up" ? trouble : nil }
        #expect(await store.tickets.add(pasted: "TKT-8", pane: "p")?.isWaiting == true)
        #expect(note() == TicketStanding(.signedOut, message: "The GitHub sign-in could not be read from the Keychain."))
        // Other trouble is not explained away.
        #expect(store.tickets.explained(Self.refused.standing, by: "made-up") == Self.refused.standing)

        // Read after all: what waited is linked.
        store.tickets.signInTrouble = { _ in nil }
        platform.set("TKT-8", Self.ticket("TKT-8"))
        store.tickets.retry(now: true)
        await waitUntil { store.roster["p"]?.tickets.isEmpty == false }
        #expect(store.roster["p"]?.tickets.map(\.key) == ["TKT-8"])
        #expect(note() == nil)
    }

    /// Two made-up platforms: which one takes a text comes from their patterns alone.
    @Test func whoTakesATextIsKnownBeforeAnybodyIsAsked() async throws {
        let platform = Platform()
        var one = platform.plugin
        one.name = "One"
        let two = TicketPlugin(
            id: "two", name: "Two",
            matcher: TicketMatcher([
                .init(label: "Numbers", expression: "^[0-9]+$", places: [.pasted]),
                .init(label: "Keys too", expression: "^TKT-7$", places: [.pasted]),
            ]),
            resolve: { _, _, _ in TicketAnswer() }, ticket: { _ in TicketAnswer() })
        let finder = TicketFinder()
        finder.plugins = { [one, two] }
        #expect(await finder.takers(of: " ") == [.init(id: "made-up", name: "One"), .init(id: "two", name: "Two")])
        #expect(await finder.takers(of: "12\n") == [.init(id: "two", name: "Two", labels: ["Numbers"])])
        #expect(await finder.takers(of: "TKT-1") == [.init(id: "made-up", name: "One", labels: ["Keys"])])
        #expect(await finder.takers(of: "TKT-7").map(\.labels) == [["Keys"], ["Keys too"]])
        #expect(await finder.takers(of: "hello").isEmpty)
        #expect(platform.asked.isEmpty)
    }

    @Test func aRowCountsOnlyCommentsThereAre() {
        var ticket = AgentTicket(
            plugin: "p", ticket: "1", key: "TKT-1", title: "Login fails", url: "https://example.com", status: "Open",
            progress: .toDo, reason: .branch)
        #expect(TicketRow.shownComments(ticket) == nil)
        ticket.commentCount = 0
        #expect(TicketRow.shownComments(ticket) == nil)
        #expect(TicketRow.spoken(ticket) == "Login fails, TKT-1, Open")
        ticket.commentCount = 1
        #expect(TicketRow.spoken(ticket) == "Login fails, TKT-1, Open, 1 comment")
        ticket.commentCount = 4
        #expect(TicketRow.shownComments(ticket) == 4)
    }

    /// Drawn off screen. Set TICKET_ROWS to a folder to look at the pictures.
    @Test func aLongTitleNeverWidensTheRow() throws {
        func ticket(_ key: String, _ title: String, _ status: String, _ progress: AgentTicket.Progress, _ comments: Int?) -> AgentTicket {
            AgentTicket(
                plugin: "p", ticket: key, key: key, title: title, url: "https://example.com", status: status, progress: progress,
                commentCount: comments, reason: .branch)
        }
        let long = "Keep a custom terminal background out of the app's bars, frame and panels"
        let tickets = [
            ticket("octo/app#" + "490", long, "In progress", .inProgress, 3),
            ticket("PROJ-1234", "Login fails", "Waiting for somebody in another department", .toDo, 12),
            ticket("octo/app#" + "7", "Done and quiet", "Closed", .done, 0),
        ]
        for width in [200.0, 340, 600] {
            let rows = VStack(alignment: .leading, spacing: 4) {
                ForEach(tickets) { TicketRow(ticket: $0, mark: Icon.gitHub.image(size: 20, color: .white), show: {}, remove: {}) }
            }
            let view = NSHostingView(rootView: rows.font(.system(size: 12)).foregroundStyle(Color.part(.text)))
            // Wider than what it is offered, it would push out of the panel.
            let taken = NSHostingController(rootView: rows).sizeThatFits(in: NSSize(width: width, height: 1000))
            #expect(taken.width <= width + 0.5)
            view.frame = NSRect(x: 0, y: 0, width: width, height: view.fittingSize.height)
            view.layoutSubtreeIfNeeded()
            #expect(view.fittingSize.height < 140)
            guard let folder = ProcessInfo.processInfo.environment["TICKET_ROWS"] else { continue }
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try #require(image.representation(using: .png, properties: [:]))
                .write(to: URL(filePath: folder).appending(path: "rows-\(Int(width)).png"))
        }
    }

    @Test func theBlockShowsOnlyWithAPluginOrTickets() throws {
        let store = AgentStore()
        try start(store)
        let agent = try #require(store.roster["p"])
        let work = SessionWork(agent: agent, pulls: AgentPulls())
        #expect(!TicketsBlock.isShown(for: agent, work: work, finder: store.tickets))
        store.tickets.plugins = { [Platform().plugin] }
        #expect(TicketsBlock.isShown(for: agent, work: work, finder: store.tickets))
    }
}
