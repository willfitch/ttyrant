import AppKit
import Foundation
import PluginKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// The Tickets panel, with a made-up plugin that answers when it is told to.
@MainActor
@Suite struct TicketsPanelTests {
    private struct Failure: Error {}

    /// Holds each question until the test answers it.
    @MainActor private final class Platform {
        var tickets: [(id: String, answer: CheckedContinuation<TicketAnswer, any Error>)] = []
        var comments: [(id: String, answer: CheckedContinuation<TicketComments, any Error>)] = []
        var isOn = true
        var readsComments = true
        /// Nil for a plugin that moves no tickets.
        var moves: Result<TicketMoves, any Error>? = .success(TicketMoves(moves: TicketsPanelTests.moves))
        var moveAnswer: Result<TicketChange, any Error> = .success(TicketChange(.done))
        var moved: [String] = []
        var addsComments = true
        var replies = false
        var addAnswer: Result<TicketChange, any Error> = .success(TicketChange(.done))
        var added: [(ticket: String, body: String, parent: String?)] = []

        var plugin: TicketPlugin {
            var plugin = TicketPlugin(
                id: "made-up", matcher: .init([]), resolve: { _, _, _ in TicketAnswer() },
                ticket: { [weak self] in try await self?.ticket($0) ?? TicketAnswer() })
            if readsComments { plugin.comments = { [weak self] in try await self?.comments(on: $0) ?? TicketComments() } }
            plugin.describe = { _ in "It broke." }
            if let moves {
                plugin.moves = { _ in try moves.get() }
                plugin.move = { [weak self] in try await self?.move($0, by: $1) ?? TicketChange(.refused) }
            }
            if addsComments {
                plugin.addComment = { [weak self] in try await self?.add($1, to: $0, under: $2) ?? TicketChange(.refused) }
            }
            plugin.replies = replies
            return plugin
        }

        private func move(_ ticket: String, by move: String) throws -> TicketChange {
            moved.append("\(ticket) \(move)")
            return try moveAnswer.get()
        }

        private func add(_ body: String, to ticket: String, under parent: String?) throws -> TicketChange {
            added.append((ticket, body, parent))
            return try addAnswer.get()
        }

        /// Answers the next time the ticket is asked for, with a status.
        func answerTicket(_ key: String, status: String = "Doing") async {
            guard await waitUntil({ !self.tickets.isEmpty }) else {
                Issue.record("The plugin was not asked for the ticket.")
                return
            }
            tickets.removeFirst().answer.resume(returning: TicketAnswer(ticket: TicketsPanelTests.ticket(key, status: status)))
        }

        private func ticket(_ id: String) async throws -> TicketAnswer {
            try await withCheckedThrowingContinuation { tickets.append((id, $0)) }
        }

        private func comments(on id: String) async throws -> TicketComments {
            try await withCheckedThrowingContinuation { comments.append((id, $0)) }
        }

        func answer(_ ticket: Result<TicketAnswer, any Error>, _ comments: Result<TicketComments, any Error>) async {
            guard await waitUntil({ !self.tickets.isEmpty && !self.comments.isEmpty }) else {
                Issue.record("The plugin was not asked.")
                return
            }
            self.tickets.removeFirst().answer.resume(with: ticket)
            self.comments.removeFirst().answer.resume(with: comments)
        }
    }

    private static let moves = [
        TicketMove(id: "done", name: "Resolve", status: .init(name: "Done", category: .done)),
        TicketMove(id: "fix", name: "Close", status: .init(name: "Done", category: .done), asksForMore: true),
    ]

    fileprivate static func ticket(_ key: String, status: String = "Doing", unavailable: [String: String]? = nil) -> Ticket {
        Ticket(
            id: key, key: key, title: "Title of \(key)", url: "https://example.com/\(key)",
            status: .init(name: status, category: .inProgress), type: "Bug", assignee: .init(name: "Dana"),
            description: "<!-- Say what is wrong -->\n\nIt **fails**.", extra: [.init(label: "Sprint", value: "14")],
            unavailable: unavailable)
    }

    private static func listed(_ key: String) -> AgentTicket {
        AgentTicket(
            plugin: "made-up", ticket: key, key: key, title: "Old title", url: "https://example.com/\(key)", status: "Open",
            progress: .toDo, reason: .branch)
    }

    private func open(_ platform: Platform) -> TicketsPanelModel {
        let finder = TicketFinder()
        finder.plugins = { platform.isOn ? [platform.plugin] : [] }
        return TicketsPanelModel(finder: finder)
    }

    @Test func whatIsKnownShowsAtOnceAndTheRestAsItArrives() async throws {
        let platform = Platform()
        let model = open(platform)
        model.show(Self.listed("A-1"))
        #expect(model.shown?.listed.title == "Old title")
        #expect(model.isLoading)
        try #require(await waitUntil { !platform.tickets.isEmpty && !platform.comments.isEmpty })
        platform.tickets.removeFirst().answer.resume(returning: TicketAnswer(ticket: Self.ticket("A-1")))
        await waitUntil { model.shown?.ticket != nil }
        #expect(model.shown?.listed.title == "Title of A-1")
        #expect(model.shown?.listed.status == "Doing")
        // The template's note is left out.
        #expect(model.shown?.description.count == 1)
        #expect(model.shown?.comments == nil && model.isLoading)
        platform.comments.removeFirst().answer.resume(
            returning: TicketComments(comments: [TicketComment(id: "1", body: "One")], omitted: 2))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.comments?.map(\.id) == ["1"])
        #expect(model.shown?.omitted == 2)
        #expect(model.shown?.problem == nil && model.shown?.commentsProblem == nil)
    }

    @Test func whatWasReadStaysWhenThePluginFailsOrIsOff() async throws {
        let platform = Platform()
        let model = open(platform)
        model.show(Self.listed("A-1"))
        await platform.answer(
            .success(TicketAnswer(ticket: Self.ticket("A-1"))),
            .success(TicketComments(comments: [TicketComment(id: "1", body: "One")])))
        await waitUntil { !model.isLoading }
        model.load()
        await platform.answer(.failure(Failure()), .failure(Failure()))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.problem?.message == "It broke." && model.shown?.commentsProblem?.message == "It broke.")
        #expect(model.shown?.ticket != nil && model.shown?.read != nil && model.shown?.comments?.count == 1)
        platform.isOn = false
        model.load()
        #expect(!model.isLoading)
        #expect(model.shown?.problem?.message == "The plugin this ticket is from is off.")
        #expect(model.shown?.ticket != nil && model.readsComments)
    }

    @Test func theTicketOnShowIsReadAgainButNotAtEachSwitch() async throws {
        let platform = Platform()
        let model = open(platform)
        // Dates of its own, as the tests may wait long for the main thread.
        let start = Date()
        func later() -> Date { Date() + TicketFinder.recentDelay }
        model.restore(Self.listed("A-1"))
        // Hidden, it is left alone.
        model.refreshShown(at: later())
        #expect(!model.isLoading)
        let panel = Task { await model.keepCurrent() }
        defer { panel.cancel() }
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .success(TicketComments()))
        await waitUntil { !model.isLoading }
        model.refreshShown(at: start + TicketFinder.recentDelay - 1)
        #expect(!model.isLoading)
        model.refreshShown(at: later())
        #expect(model.isLoading)
        // One reading is under way.
        model.refreshShown(at: later())
        await platform.answer(
            .success(TicketAnswer(ticket: Self.ticket("A-1", status: "Done"))),
            .success(TicketComments(comments: [TicketComment(id: "1", body: "One")])))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.ticket?.status.name == "Done" && model.shown?.comments?.count == 1)
        #expect(platform.tickets.isEmpty && platform.comments.isEmpty)
        panel.cancel()
        await panel.value
        model.refreshShown(at: later() + 1000)
        #expect(!model.isLoading)
    }

    /// As when the dock moves the panel: the new task begins before the old one has ended.
    @Test func aPanelThatWasMovedIsStillKeptCurrent() async throws {
        let platform = Platform()
        let model = open(platform)
        model.restore(Self.listed("A-1"))
        model.isTried(at: Date() + 1000)
        let old = Task { await model.keepCurrent() }
        let new = Task { await model.keepCurrent() }
        defer { new.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        old.cancel()
        await old.value
        model.refreshShown(at: Date() + 2000)
        #expect(model.isLoading)
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .success(TicketComments()))
        await waitUntil { !model.isLoading }
    }

    @Test func anEventDuringAMoveReadsNothing() async throws {
        let platform = Platform()
        let model = await shown(platform)
        model.isTried(at: Date() + 1000)
        let panel = Task { await model.keepCurrent() }
        defer { panel.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        model.move(Self.moves[0])
        #expect(model.shown?.sending == .move)
        model.refreshShown(at: Date() + 2000)
        #expect(!model.isLoading)
        await platform.answerTicket("A-1")
        await answerReading(platform, model, status: "Done")
        #expect(platform.moved == ["A-1 done"] && model.shown?.ticket?.status.name == "Done")
        #expect(platform.tickets.isEmpty && platform.comments.isEmpty)
    }

    @Test func whatStandsInTheWayIsSaidWithWhereToGo() async throws {
        let platform = Platform()
        let model = open(platform)
        let standing = TicketStanding(.notAuthorized, message: "Ask acme.", url: "https://example.com/ask")
        model.show(Self.listed("A-1"))
        await platform.answer(.success(TicketAnswer(standing: standing)), .success(TicketComments(standing: standing)))
        await waitUntil { !model.isLoading }
        let problem = TicketsPanelModel.Problem(message: "Ask acme.", url: "https://example.com/ask")
        #expect(model.shown?.problem == problem && model.shown?.commentsProblem == problem)
        #expect(model.shown?.listed.title == "Old title")
    }

    @Test func aLateAnswerIsNotTakenForAnotherTicket() async throws {
        let platform = Platform()
        let model = open(platform)
        model.show(Self.listed("A-1"))
        try #require(await waitUntil { !platform.tickets.isEmpty && !platform.comments.isEmpty })
        model.show(Self.listed("B-2"))
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .failure(Failure()))
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("B-2"))), .success(TicketComments()))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.ticket?.key == "B-2")
        #expect(model.shown?.commentsProblem == nil && model.shown?.comments == [])
        // Shown again, one that was read is there at once.
        model.show(Self.listed("A-1"))
        #expect(model.shown?.ticket == nil)
        model.show(Self.listed("B-2"))
        #expect(model.shown?.ticket?.key == "B-2")
        await waitUntil { platform.tickets.count == 2 && platform.comments.count == 2 }
        for _ in 0..<2 { await platform.answer(.failure(Failure()), .failure(Failure())) }
    }

    @Test func commentsAreShownOnlyWhereThePluginReadsThem() {
        let platform = Platform()
        platform.readsComments = false
        #expect(!open(platform).readsComments)
    }

    @Test func aReplyComesUnderWhatItAnswers() async {
        func comment(_ id: String, _ parent: String? = nil) -> TicketComment { .init(id: id, parent: parent, body: id) }
        let threads = await TicketsPanelModel.threads([
            comment("1"), comment("2"), comment("3", "1"), comment("4", "3"), comment("5", "1"), comment("6", "gone"),
            comment("7", "8"), comment("8", "7"),
        ])
        #expect(threads.map(\.id) == ["1", "3", "4", "5", "2", "6", "7", "8"])
        #expect(threads.map(\.depth) == [0, 1, 2, 1, 0, 0, 0, 1])
    }

    @Test(arguments: ["2026-12-24T01:40:53Z", "2026-12-24T01:40:53.120Z", "2026-12-24T02:40:53+01:00"])
    func datesAreRead(_ text: String) throws {
        #expect(Int(try #require(TicketsPanelModel.date(text)).timeIntervalSince1970) == 1_766_540_453 + 365 * 86400)
    }

    /// An update draws in place: the scroll view stays the same and where it was.
    @Test func anUpdateKeepsTheScrollPosition() async throws {
        let platform = Platform()
        let model = open(platform)
        let view = TicketsPanelView.hosted(model)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func scroll() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? {
                (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
            }
            view.layoutSubtreeIfNeeded()
            return find(view)
        }
        func comments(_ count: Int) -> TicketComments {
            .init(comments: (1...count).map { .init(id: "\($0)", body: "Comment \($0)\n\nwith more\n\nin it") })
        }
        model.show(Self.listed("A-1"))
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .success(comments(20)))
        // Drawn late, on a slow machine, it would read the ticket again.
        model.isTried(at: Date() + 1000)
        await waitUntil { !model.isLoading && (scroll()?.documentView?.frame.height ?? 0) > 800 }
        let before = try #require(scroll())
        before.contentView.scroll(to: NSPoint(x: 0, y: 250))
        before.reflectScrolledClipView(before.contentView)
        try await Task.sleep(for: .milliseconds(100))
        let place = before.contentView.bounds.origin.y
        #expect(place > 0)
        model.load()
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1", status: "Done"))), .success(comments(21)))
        await waitUntil { !model.isLoading }
        try await Task.sleep(for: .milliseconds(100))
        #expect(scroll() === before)
        #expect(abs(before.contentView.bounds.origin.y - place) < 1)
    }

    @Test func clickingATicketOpensThePanel() {
        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        let controller = TerminalWindowController(app: app, docks: [:])
        defer { controller.window?.close() }
        controller.agentsModel.onShowTicket(Self.listed("A-1"))
        #expect(controller.layout.isShowing(TerminalWindowController.ticketsPanel))
        #expect(controller.ticketsModel.shown?.listed.key == "A-1")
    }

    // MARK: After a relaunch

    /// Quits with tickets in an agent's session and one on show, and finds
    /// them in both places once the app is open again.
    @Test func ticketsComeBackAfterARelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-tickets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("state.json")
        let platform = Platform()
        func launch(_ reason: String) throws -> AppDelegate {
            let store = AgentStore(archive: folder.appendingPathComponent("turns"), cli: GitHubCLI(places: ["/nonexistent"]))
            store.tickets.plugins = { [platform.plugin] }
            let start = #"{"hook_event_name":"SessionStart","source":"\#(reason)","session_id":"s"}"#
            store.apply(try #require(AgentEvent(paneID: "p", payload: Data(start.utf8))))
            return AppDelegate(connections: ConnectionStore(), panels: PanelStore(), agents: store)
        }

        let first = try launch("startup")
        first.agents.tickets.change {
            $0.change(ticketsOf: "s", paneID: "p") { held in
                for (key, reason) in [("A-1", AgentTicket.Reason.pasted), ("A-2", .prompt), ("A-3", .branch)] {
                    var ticket = Self.listed(key)
                    ticket.reason = reason
                    held.add(ticket)
                }
            }
        }
        first.agents.remove(ticket: Self.listed("A-3").id, earlier: false, paneID: "p")
        let source = TerminalWindowController(app: first, docks: [:])
        defer { source.window?.close() }
        source.newTab(directory: "/tmp")
        source.show(try #require(first.agents.roster["p"]?.tickets.first))
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .success(TicketComments()))
        await waitUntil { !source.ticketsModel.isLoading }
        first.agents.saveNow(synchronously: true)
        try SavedState(windows: [try #require(source.snapshot(logging: false))]).save(to: file)

        let second = try launch("resume")
        let copy = TerminalWindowController(app: second, docks: [:])
        defer { copy.window?.close() }
        #expect(copy.restore(try #require(SavedState.load(from: file)?.windows.first)))
        await waitUntil { second.agents.roster["p"]?.tickets.isEmpty == false }
        #expect(second.agents.roster["p"]?.tickets.map(\.key) == ["A-1"])
        #expect(second.agents.roster["p"]?.mentionedTickets.map(\.key) == ["A-2"])
        // There at once, as it was last read.
        #expect(copy.ticketsModel.shown?.listed.title == "Title of A-1")
        #expect(copy.ticketsModel.shown?.ticket == nil)
        // What the panel does once it is on screen.
        if !copy.ticketsModel.isLoading { copy.ticketsModel.refresh() }
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1", status: "Done"))), .success(TicketComments()))
        await waitUntil { !copy.ticketsModel.isLoading }
        #expect(copy.ticketsModel.shown?.listed.status == "Done")
        #expect(copy.ticketsModel.shown?.problem == nil)
    }

    @Test func aRestoredTicketThatCannotBeReadKeepsWhatWasSaved() async throws {
        let platform = Platform()
        platform.isOn = false
        let model = open(platform)
        model.restore(Self.listed("A-1"))
        model.refresh()
        #expect(model.shown?.listed == Self.listed("A-1") && !model.isLoading)
        #expect(model.shown?.problem?.message == "The plugin this ticket is from is off.")
        // Turned on, it is read, and is gone.
        platform.isOn = true
        model.pluginsReady()
        await platform.answer(.success(TicketAnswer()), .success(TicketComments()))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.listed == Self.listed("A-1"))
        #expect(model.shown?.problem?.message == "This ticket is not there anymore, or you can no longer see it.")
    }

    @Test func aTicketWithoutASignInIsReadOnceThereIsOne() async throws {
        let platform = Platform()
        let model = open(platform)
        model.finder.signInTrouble = { _ in SignInTrouble() }
        let signedOut = TicketStanding(.signedOut, message: "Sign in.")
        model.show(Self.listed("A-1"))
        await platform.answer(.success(TicketAnswer(standing: signedOut)), .success(TicketComments(standing: signedOut)))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.problem?.message == "The GitHub sign-in could not be read from the Keychain.")
        #expect(model.shown?.commentsProblem == model.shown?.problem)

        model.finder.signInTrouble = { _ in nil }
        model.pluginsReady()
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .success(TicketComments()))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.ticket != nil && model.shown?.problem == nil && model.shown?.commentsProblem == nil)
        // Nothing was missing, so another change reads nothing.
        model.pluginsReady()
        #expect(!model.isLoading)
    }

    @Test func aPluginThatIsStartingIsNotSaidToBeOff() async throws {
        let platform = Platform()
        platform.isOn = false
        let model = open(platform)
        var isStarting = true
        model.finder.isStarting = { _ in isStarting }
        model.restore(Self.listed("A-1"))
        model.refresh()
        #expect(model.isLoading && model.shown?.problem == nil)
        isStarting = false
        platform.isOn = true
        model.pluginsReady()
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .success(TicketComments()))
        await waitUntil { !model.isLoading }
        #expect(model.shown?.ticket != nil && model.shown?.problem == nil)
        // Another plugin that gets ready has nothing to do with it.
        model.pluginsReady()
        #expect(!model.isLoading)
    }

    // MARK: Changes

    /// A model with A-1 read and on show.
    private func shown(_ platform: Platform, unavailable: [String: String]? = nil) async -> TicketsPanelModel {
        let model = open(platform)
        model.show(Self.listed("A-1"))
        await platform.answer(
            .success(TicketAnswer(ticket: Self.ticket("A-1", unavailable: unavailable))),
            .success(TicketComments(comments: [TicketComment(id: "1", body: "One")])))
        await waitUntil { !model.isLoading }
        return model
    }

    /// Answers the reading that follows a change.
    private func answerReading(_ platform: Platform, _ model: TicketsPanelModel, status: String = "Doing") async {
        await platform.answer(
            .success(TicketAnswer(ticket: Self.ticket("A-1", status: status))), .success(TicketComments()))
        await waitUntil { !model.isLoading && model.shown?.sending == nil }
    }

    @Test func theMovesAreReadWithTheTicketAndAMoveIsMadeOnce() async throws {
        let platform = Platform()
        let model = await shown(platform)
        #expect(model.movesStatus)
        // Read with the ticket.
        #expect(model.shown?.moves == .init(from: .init(name: "Doing", category: .inProgress), list: Self.moves))

        model.move(Self.moves[0])
        #expect(model.shown?.sending == .move)
        // It is read first, and moved from where the user saw it.
        #expect(platform.moved.isEmpty)
        await platform.answerTicket("A-1")
        await waitUntil { !platform.moved.isEmpty }
        // Then it is read again.
        await answerReading(platform, model, status: "Done")
        #expect(platform.moved == ["A-1 done"])
        #expect(model.shown?.listed.status == "Done" && model.shown?.moveProblem == nil)
    }

    @Test func theMovesAreThereAgainAfterEachMove() async throws {
        let platform = Platform()
        let model = await shown(platform)
        for (status, next) in [("Doing", "Done"), ("Done", "Review"), ("Review", "Doing")] {
            #expect(model.shown?.moves?.from.name == status && model.shown?.moves?.list == Self.moves)
            model.move(Self.moves[0])
            await platform.answerTicket("A-1", status: status)
            await answerReading(platform, model, status: next)
        }
        #expect(platform.moved.count == 3)
    }

    /// The panel as it is drawn, in a window out of sight. No menu is opened: a real one takes the mouse and the
    /// keyboard from whoever is at the Mac. From macOS 27 on, SwiftUI draws the picker itself, with no button of
    /// AppKit's whose menu could be read: there, only what is drawn is checked, and the moves are made on the model.
    @Test func theStatusIsDrawnAndItsMenuMakesTheMoves() async throws {
        let platform = Platform()
        let model = await shown(platform)
        // On a slow machine it is drawn long after it was read, and would read it again.
        model.isTried(at: Date() + 1000)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let view = TicketsPanelView.hosted(model)
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        defer { window.close() }

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        /// The menu that lists the moves, and not the one of the button that only gives it its width.
        func menu(_ status: String) -> NSMenu? {
            views(in: view).lazy.compactMap { ($0 as? NSPopUpButton)?.menu }
                .first { $0.items.map(\.title) == [status, "", "Resolve → Done", "Close → Done, in the browser"] }
        }
        /// Far shorter than `waitUntil` when it is not there, but as many looks on a busy machine.
        func wait(for status: String) async throws -> NSMenu {
            for _ in 0..<200 {
                view.layoutSubtreeIfNeeded()
                if let menu = menu(status) { return menu }
                try await Task.sleep(for: .milliseconds(20))
            }
            let found = views(in: view).map { view in
                "\(type(of: view)) \(view.frame.size) \((view as? NSPopUpButton)?.itemTitles ?? [])"
            }
            Issue.record("No menu for \(status) on \(ProcessInfo.processInfo.operatingSystemVersionString). There is:\n\(found.joined(separator: "\n"))")
            throw Failure()
        }

        /// The sign of the status is blue, and nothing else in the panel is.
        func bluePixels() throws -> Int {
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            var blue = 0
            for x in 0..<image.pixelsWide {
                for y in 0..<image.pixelsHigh {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5,
                        color.saturationComponent > 0.4, color.blueComponent > color.redComponent + 0.3 { blue += 1 }
                }
            }
            return blue
        }
        func expectSign(_ comment: Comment) async throws {
            var blue = 0
            for _ in 0..<10 {
                blue = try bluePixels()
                if blue > 20 { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            Issue.record("\(comment): \(blue) blue pixels")
        }

        let hasMenu = if #available(macOS 27, *) { false } else { true }
        if hasMenu { _ = try await wait(for: "Doing") }
        try await expectSign("The status is not drawn")

        // SwiftUI makes the picker anew when the status changes.
        for (status, next) in [("Doing", "Done"), ("Done", "Review"), ("Review", "Doing")] {
            if hasMenu {
                try await wait(for: status).performActionForItem(at: 2)
            } else {
                model.move(Self.moves[0])
            }
            #expect(model.shown?.sending == .move, "nothing was moved from \(status)")
            await platform.answerTicket("A-1", status: status)
            await answerReading(platform, model, status: next)
        }
        #expect(platform.moved == ["A-1 done", "A-1 done", "A-1 done"])
        try await expectSign("The status is not drawn after the moves")
    }

    @Test func aMoveIsUnderWayUntilTheTicketWasReadAgain() async throws {
        let platform = Platform()
        let model = await shown(platform)
        model.move(Self.moves[0])
        await platform.answerTicket("A-1")
        await waitUntil { model.isLoading }
        // Made, but the status on show is still the old one.
        #expect(platform.moved.count == 1 && model.shown?.listed.status == "Doing")
        #expect(model.shown?.sending == .move)
        model.move(Self.moves[0])
        await answerReading(platform, model, status: "Done")
        #expect(platform.moved.count == 1)
        #expect(model.shown?.listed.status == "Done" && model.shown?.sending == nil)
    }

    @Test func aTicketSomebodyMovedMeanwhileIsNotMoved() async throws {
        let platform = Platform()
        let model = await shown(platform)
        model.move(Self.moves[0])
        await platform.answerTicket("A-1", status: "Review")
        await answerReading(platform, model, status: "Review")
        #expect(platform.moved.isEmpty)
        #expect(model.shown?.moveProblem?.message == "Somebody moved this ticket to Review in the meantime. Nothing was changed.")
        #expect(model.shown?.listed.status == "Review")
    }

    @Test func aMoveOfAMenuFromBeforeIsNotMade() async throws {
        let platform = Platform()
        let model = await shown(platform)
        // Somebody else moved the ticket, and it has other moves now.
        platform.moves = .success(TicketMoves(moves: [Self.moves[1]]))
        model.load()
        await answerReading(platform, model, status: "Review")
        #expect(model.shown?.moves == .init(from: .init(name: "Review", category: .inProgress), list: [Self.moves[1]]))
        model.move(Self.moves[0])
        #expect(model.shown?.sending == nil && platform.tickets.isEmpty)
    }

    @Test func aMoveThatAsksForMoreIsMadeInTheBrowser() async throws {
        let platform = Platform()
        let model = await shown(platform)
        var opened: [String] = []
        model.openInBrowser = { opened.append($0.key) }
        model.move(Self.moves[1])
        #expect(opened == ["A-1"])
        #expect(model.shown?.sending == nil)
        #expect(platform.moved.isEmpty && platform.tickets.isEmpty)
    }

    @Test(arguments: [
        (TicketChange(.refused, message: "You may not."), "You may not."),
        (TicketChange(.refused, standing: .init(.signedOut, message: "Sign in.", url: "https://example.com/in")), "Sign in."),
        (TicketChange(.unknown, message: "No answer."), "No answer. It is not known whether it was moved."),
        (nil, "It broke."),
    ] as [(TicketChange?, String)])
    func whatCameOfAMoveIsSaidAndItIsNotSentAgain(_ change: TicketChange?, _ message: String) async throws {
        let platform = Platform()
        platform.moveAnswer = change.map { .success($0) } ?? .failure(Failure())
        let model = await shown(platform)
        model.move(Self.moves[0])
        await platform.answerTicket("A-1")
        await answerReading(platform, model)
        #expect(platform.moved.count == 1)
        #expect(model.shown?.moveProblem?.message == message)
        #expect(model.shown?.moveProblem?.url == change?.standing?.url)
        // Another try takes the note away.
        model.move(Self.moves[0])
        #expect(model.shown?.moveProblem == nil)
    }

    @Test func whyTheMovesCouldNotBeReadIsSaid() async throws {
        let platform = Platform()
        platform.moves = .failure(Failure())
        let model = await shown(platform)
        #expect(model.shown?.moves?.problem?.message == "It broke." && model.shown?.moves?.list == nil)
    }

    @Test func whatAPluginOrATicketCannotDoIsNotOffered() async throws {
        let none = Platform()
        none.moves = nil
        none.addsComments = false
        var model = await shown(none)
        #expect(!model.movesStatus && model.statusUnavailable == nil)
        #expect(!model.addsComments && model.addingUnavailable == nil && !model.replies)
        model.draft = "Hello"
        model.addComment()
        #expect(model.shown?.moves == nil && model.shown?.sending == nil)

        let narrowed = Platform()
        narrowed.replies = true
        model = await shown(narrowed, unavailable: ["status.change": "Not yours.", "comments.add": "Only to read."])
        #expect(!model.movesStatus && model.statusUnavailable == "Not yours.")
        #expect(!model.addsComments && model.addingUnavailable == "Only to read." && !model.replies)
    }

    @Test func aCommentThatFailedToSendKeepsItsText() async throws {
        let platform = Platform()
        platform.addAnswer = .success(TicketChange(.unknown, message: "No answer."))
        let model = await shown(platform)
        model.draft = "  Hello\n"
        model.addComment()
        #expect(model.shown?.sending == .comment)
        // Not changed while it is on its way.
        model.draft = "Other"
        await answerReading(platform, model)
        #expect(model.shown?.draft == "  Hello\n")
        #expect(model.shown?.commentProblem?.message == "No answer. It is not known whether it was added.")
        #expect(platform.added.count == 1)

        platform.addAnswer = .failure(Failure())
        model.addComment()
        await answerReading(platform, model)
        #expect(model.shown?.draft == "  Hello\n" && model.shown?.commentProblem?.message == "It broke.")

        platform.addAnswer = .success(TicketChange(.done))
        model.addComment()
        await answerReading(platform, model)
        #expect(model.shown?.draft == "" && model.shown?.commentProblem == nil)
        #expect(platform.added.map(\.body) == ["Hello", "Hello", "Hello"])
        #expect(platform.added.allSatisfy { $0.ticket == "A-1" && $0.parent == nil })
        // Nothing but blanks is no comment.
        model.draft = " \n"
        model.addComment()
        #expect(model.shown?.sending == nil && platform.added.count == 3)
    }

    @Test func aReplyLandsUnderItsCommentAndNeverAtTheTopInstead() async throws {
        let flat = Platform()
        var model = await shown(flat)
        model.reply(to: "1")
        #expect(model.shown?.replyingTo == nil)

        let threaded = Platform()
        threaded.replies = true
        model = await shown(threaded)
        #expect(model.replies)
        model.draft = "Yes"
        model.reply(to: "1")
        #expect(model.shown?.replyingTo == "1" && model.shown?.draft == "Yes")
        model.addComment()
        await answerReading(threaded, model)
        #expect(threaded.added.map(\.parent) == ["1"])
        #expect(model.shown?.replyingTo == nil && model.shown?.draft == "")

        // The plugin stops replying while one is written: the text stays, and is not sent.
        model.draft = "Again"
        model.reply(to: "1")
        threaded.replies = false
        model.addComment()
        #expect(model.shown?.sending == nil && threaded.added.count == 1 && model.shown?.draft == "Again")
    }

    @Test func aChangeLandsOnItsOwnTicketWhenAnotherIsShownMeanwhile() async throws {
        let platform = Platform()
        let model = await shown(platform)
        model.draft = "Hello"
        model.addComment()
        model.show(Self.listed("B-2"))
        #expect(model.shown?.draft == "")
        model.draft = "For B"
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("B-2"))), .success(TicketComments()))
        await waitUntil { !model.isLoading && platform.added.count == 1 }
        #expect(platform.added.first?.ticket == "A-1")
        #expect(model.shown?.draft == "For B" && model.shown?.sending == nil)
        model.show(Self.listed("A-1"))
        await waitUntil { model.shown?.sending == nil }
        #expect(model.shown?.draft == "" && model.shown?.listed.key == "A-1")
        await platform.answer(.failure(Failure()), .failure(Failure()))
    }

    @Test func theMenuListsTheMovesWithWhereTheyLead() throws {
        let from = Ticket.Status(name: "Doing", category: .inProgress)
        let same = TicketMove(id: "review", name: "in review", status: .init(name: "In review", category: .inProgress))
        let bare = TicketMove(id: "x", name: "Archive")
        let moves = Self.moves + [same, bare]
        let lines = StatusLine.lines(.init(from: from, list: moves))
        // A move called what it leads to is the status alone. One that asks for more is made in the browser.
        #expect(lines.map(\.title) == ["Resolve → Done", "Close → Done, in the browser", "In review", "Archive"])
        #expect(lines.map(\.progress) == [.done, .done, .inProgress, nil])
        #expect(lines.map(\.action) == moves.map { .move($0) })
    }

    @Test func aStatusHasTheSignAndColorOfWhatItMeans() throws {
        for progress in [AgentTicket.Progress.toDo, .inProgress, .done] {
            let mark = progress.mark(size: 12, color: progress.nsColor)
            #expect(mark.size == NSSize(width: 12, height: 12))
        }
        #expect(Set([AgentTicket.Progress.toDo, .inProgress, .done].map(\.nsColor)).count == 3)
    }

    @Test func theMenuSaysWhyThereIsNothingToPick() throws {
        let from = Ticket.Status(name: "Doing", category: .inProgress)
        func lines(_ list: [TicketMove]? = nil, _ problem: TicketsPanelModel.Problem? = nil) -> [StatusLine] {
            StatusLine.lines(.init(from: from, list: list, problem: problem))
        }
        #expect(StatusLine.lines(nil) == lines() && lines().map(\.title) == ["Loading…"])
        #expect(lines([]).map(\.title) == ["This ticket cannot be moved from here."])
        #expect((lines() + lines([])).allSatisfy { $0.action == nil })
        let page = try #require(URL(string: "https://example.com/ask"))
        let problem = lines(nil, .init(message: "Ask acme.", url: page.absoluteString))
        #expect(problem.map(\.title) == ["Ask acme.", "Open in Browser"])
        #expect(problem.map(\.action) == [nil, .open(page)])
        // Only a page is opened.
        #expect(lines(nil, .init(message: "No.", url: "file:///etc/passwd")).map(\.title) == ["No."])
    }
}
