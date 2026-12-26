import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// Suites that must not run beside each other: one changes the theme of the
/// whole process, which rightly draws again what the other counts.
@Suite(.serialized) enum SharedThemeTests {}

extension SharedThemeTests {
/// The panels' clocks move the elapsed times and nothing else. Serialized,
/// as the previews built are kept for the whole process.
@MainActor
@Suite(.serialized) struct AgentPanelsRedrawTests {
    private func send(_ json: String, to store: AgentStore) throws {
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
    }

    /// An agent with finished turns, each with a message in Markdown.
    private func model(turns: Int = 3) throws -> AgentsPanelModel {
        let store = AgentStore()
        try send(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#, to: store)
        for turn in 0..<turns { try finishTurn(turn, in: store) }
        let model = AgentsPanelModel(store: store)
        model.activePane = "p"
        return model
    }

    private func finishTurn(_ turn: Int, in store: AgentStore) throws {
        try send(#"{"hook_event_name":"UserPromptSubmit","prompt":"ask \#(turn)","session_id":"s"}"#, to: store)
        try send(
            #"{"hook_event_name":"Stop","session_id":"s","last_assistant_message":"**Redrawn** in `turn` \#(turn)"}"#,
            to: store)
    }

    private func show(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 800), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        return window
    }

    /// Panels showing the same agent: its detail, and its row in the list.
    private func panels(_ model: AgentsPanelModel) -> [NSView] {
        [AgentDetailView.hosted(model), AgentsPanelView.hosted(model)]
    }

    /// How many of this suite's previews have been built: other suites show
    /// agents in the same process.
    private var built: Int { MarkdownPreview.built.count { $0.hasPrefix("**Redrawn**") } }

    /// Waits for previews to be built.
    private func previewsAreBuilt() async throws -> Bool {
        await waitUntil { built > 0 }
    }

    @Test func theClockBuildsNoPreviewAgain() async throws {
        let model = try model()
        for panel in panels(model) {
            MarkdownPreview.built = []
            let window = show(panel)
            defer { window.close() }
            #expect(try await previewsAreBuilt())
            try await Task.sleep(for: .milliseconds(500))
            let before = built
            try await Task.sleep(for: .milliseconds(2500))
            #expect(built == before)
        }
    }

    /// A tool call changes the running turn, and no finished one.
    @Test func aToolCallDrawsOnlyTheRunningCardAgain() async throws {
        let model = try model()
        try send(#"{"hook_event_name":"UserPromptSubmit","prompt":"running","session_id":"s"}"#, to: model.store)
        TurnCard.built = []
        let window = show(AgentDetailView.hosted(model))
        defer { window.close() }
        #expect(try await cardsAreBuilt("ask 0"))
        try await Task.sleep(for: .milliseconds(500))

        // Another suite may change the theme meanwhile, which draws every
        // card again: one call that draws only the running one will do.
        var drewOnlyTheRunning = false
        for call in 0..<8 where !drewOnlyTheRunning {
            TurnCard.built = []
            try send(
                #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls \#(call)"},"tool_use_id":"t\#(call)","session_id":"s"}"#,
                to: model.store)
            #expect(try await cardsAreBuilt("running"))
            try await Task.sleep(for: .milliseconds(300))
            drewOnlyTheRunning = !TurnCard.built.contains { $0.hasPrefix("ask") }
        }
        #expect(drewOnlyTheRunning)

        // A finished one that did change is drawn again.
        TurnCard.built = []
        let first = try #require(model.store.roster["p"]?.turns.first)
        model.show(FoundTurn(pane: "p", turn: first.id, query: SearchQuery("ask")))
        #expect(try await cardsAreBuilt("ask 0"))
    }

    /// What a card shows, and the pane its buttons act on, tell cards apart.
    @Test func cardsAreComparedByWhatTheyShowAndTheirPane() throws {
        let turns = try #require(try model().store.roster["p"]?.turns)
        let card = TurnCard(pane: "p", turn: turns[0])
        #expect(card == TurnCard(pane: "p", turn: turns[0], remove: { Issue.record("not called") }))
        #expect(card != TurnCard(pane: "q", turn: turns[0]))
        #expect(card != TurnCard(pane: "p", turn: turns[1]))
        #expect(card != TurnCard(pane: "p", turn: turns[0], font: .systemFont(ofSize: 20)))
        #expect(card != TurnCard(pane: "p", turn: turns[0], found: SearchQuery("ask")))
        var reviewed = turns[0]
        reviewed.reviewed.toggle()
        #expect(card != TurnCard(pane: "p", turn: reviewed))
    }

    /// Waits for the card with a prompt to be built.
    private func cardsAreBuilt(_ prompt: String) async throws -> Bool {
        await waitUntil { TurnCard.built.contains(prompt) }
    }

    /// Changing tabs shows another agent's turns: the cards out of view are
    /// not waited for.
    @Test func aLongSessionBuildsOnlyTheCardsNearTheView() async throws {
        let model = try model(turns: 60)
        MarkdownPreview.built = []
        let window = show(AgentDetailView.hosted(model))
        defer { window.close() }
        #expect(try await previewsAreBuilt())
        try await Task.sleep(for: .milliseconds(500))
        #expect(built < 30)
    }

    /// Scrolling moves nothing of how the agent stands or what it asks, which
    /// leave the rest half the panel however many calls wait.
    @Test(arguments: [0, 60]) func theRestScrollsUnderWhatStaysInPlace(asked: Int) async throws {
        let model = try model(turns: 60)
        // Of the rest, however many there are.
        for id in 0..<60 {
            try send(
                #"{"hook_event_name":"SubagentStart","agent_id":"a\#(id)","agent_type":"Explore","session_id":"s"}"#,
                to: model.store)
        }
        for id in 0..<asked {
            var request = try #require(AgentEvent(paneID: "p", payload: Data(
                #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","session_id":"s","tool_input":{"command":"make \#(id)"}}"#.utf8)))
            request.requestID = "r\(id)"
            model.store.apply(request)
        }
        #expect(model.store.roster["p"]?.approvals.count == asked)
        let view = AgentDetailView.hosted(model)
        let window = show(view)
        defer { window.close() }
        func scrolls(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        func fromTop(_ scroll: NSScrollView) -> CGRect {
            let frame = scroll.convert(scroll.bounds, to: nil)
            return CGRect(x: frame.minX, y: view.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        }
        #expect(await waitUntil { scrolls(in: view).count == 2 })
        try await Task.sleep(for: .milliseconds(500))
        view.layoutSubtreeIfNeeded()
        let found = scrolls(in: view).sorted { fromTop($0).minY < fromTop($1).minY }
        try #require(found.count == 2)
        let (pinned, cards) = (found[0], found[1])
        let before = fromTop(pinned)
        let contents = try #require(pinned.documentView).frame.height
        #expect(before.height > 0)
        #expect(asked > 0 ? contents > before.height : abs(contents - before.height) <= 1)
        #expect(fromTop(cards).minY >= before.maxY)
        #expect(fromTop(cards).height > view.bounds.height / 3)

        cards.contentView.scroll(to: CGPoint(x: 0, y: 400))
        cards.reflectScrolledClipView(cards.contentView)
        try await Task.sleep(for: .milliseconds(300))
        #expect(cards.contentView.bounds.minY > 0)
        #expect(pinned.contentView.bounds.minY == 0)
        #expect(fromTop(pinned) == before)
    }

    @Test func aNewMessageAndANewFontBuildPreviews() async throws {
        let model = try model()
        for (index, panel) in panels(model).enumerated() {
            MarkdownPreview.built = []
            let window = show(panel)
            defer { window.close() }
            #expect(try await previewsAreBuilt())
            try await Task.sleep(for: .milliseconds(500))

            MarkdownPreview.built = []
            try finishTurn(10 + index, in: model.store)
            #expect(try await previewsAreBuilt())
            try await Task.sleep(for: .milliseconds(500))

            MarkdownPreview.built = []
            model.font = .systemFont(ofSize: CGFloat(20 + index))
            #expect(try await previewsAreBuilt())
        }
    }

    /// What a view looks like now.
    private func picture(of view: NSView) throws -> Data {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try #require(bitmap.tiffRepresentation)
    }

    /// The tick is waited for: on a busy machine a fixed sleep can end before
    /// the main thread has drawn it.
    @Test func anElapsedTimeCountsUntilItEnds() async throws {
        let start = Date(timeIntervalSinceNow: -5)
        for (end, counts) in [(nil, true), (start.addingTimeInterval(3), false)] as [(Date?, Bool)] {
            let view = NSHostingView(rootView: ElapsedTime(since: start, until: end).frame(width: 80, height: 30))
            let window = show(view)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(500))
            let before = try picture(of: view)
            if counts {
                #expect(try await waitUntil(every: .milliseconds(100)) { try picture(of: view) != before })
            } else {
                try await Task.sleep(for: .milliseconds(2200))
                #expect(try picture(of: view) == before)
            }
        }
    }
}
}
