import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
struct ScrollbackDropTests {
    private var unlimited: Appearance {
        var appearance = Appearance()
        appearance.scrollbackIsUnlimited = true
        appearance.scrollbackLines = 20_000
        return appearance
    }

    @Test func turningUnlimitedOffAsksOnlyWhenLinesWouldGo() throws {
        let off: (inout Appearance) -> Void = { $0.scrollbackIsUnlimited = false }
        let drop = try #require(ScrollbackDrop(from: unlimited, linesOver: { 21_500 - $0 }, change: off))
        #expect(drop.lines == 1_500 && drop.message.contains(1_500.formatted()))
        #expect(ScrollbackDrop(from: unlimited, linesOver: { _ in 0 }, change: off) == nil)
        var changed = unlimited
        drop.change(&changed)
        #expect(changed.scrollbackLimit == 20_000)
    }

    /// It goes back to the default number, not to the one that was set.
    @Test func restoringTheDefaultsAsksToo() throws {
        let drop = try #require(ScrollbackDrop(from: unlimited, linesOver: { 21_500 - $0 }) { $0 = $0.withDefaultTerminal })
        #expect(drop.lines == 16_500)
    }

    @Test func otherChangesDoNotAsk() {
        #expect(ScrollbackDrop(from: Appearance(), linesOver: { _ in 9 }) { $0.scrollbackIsUnlimited = true } == nil)
        #expect(ScrollbackDrop(from: Appearance(), linesOver: { _ in 9 }) { $0.scrollbackLines = 100 } == nil)
        #expect(ScrollbackDrop(from: unlimited, linesOver: { _ in 9 }) { $0.copyOnSelect = true } == nil)
    }

    @Test func theLinesOfEveryTerminalInAWindowAreCounted() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        for _ in 0..<2 {
            controller.newTab(directory: nil)
            let pane = try #require(controller.activePaneName.flatMap { controller.terminalPane(named: $0) })
            pane.engine.setScrollback(nil)
            pane.engine.feed(Array(String(repeating: "line\r\n", count: 1_000).utf8)[...])
        }
        let counts = controller.panes.values.compactMap { ($0 as? TerminalPane)?.engine.scrollbackCount }
        #expect(counts.count { $0 > 500 } == 2)
        #expect(controller.scrollbackLines(over: 400) == counts.reduce(0) { $0 + max(0, $1 - 400) })
        #expect(controller.scrollbackLines(over: 5_000) == 0)
    }
}
