import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PanelHistoryTests {
    /// Panels that go where they are told, but for places that are gone.
    private final class Panels {
        var at: [String: String] = [:]
        var gone: Set<String> = []
        func go(_ panel: String, _ place: String) -> Bool {
            guard !gone.contains(place), at[panel] != place else { return false }
            at[panel] = place
            return true
        }
    }

    private func visited(_ places: [(String, String)]) -> (PanelHistory<String>, Panels) {
        var history = PanelHistory<String>()
        let panels = Panels()
        for (panel, place) in places {
            history.visit(place, in: panel)
            panels.at[panel] = place
        }
        return (history, panels)
    }

    private static let rows = ["A", "B", "C", "D", "E"].map { ("tree", $0) }

    @Test func goesBackToTheFirstPlaceAndForwardAgain() {
        var (history, panels) = visited(Self.rows)
        var seen: [String?] = []
        while history.goBack(panels.go) { seen.append(panels.at["tree"]) }
        #expect(seen == ["D", "C", "B", "A"])
        #expect(!history.canGoBack && history.canGoForward)
        seen = []
        while history.goForward(panels.go) { seen.append(panels.at["tree"]) }
        #expect(seen == ["B", "C", "D", "E"])
        #expect(history.canGoBack && !history.canGoForward)
    }

    /// Five rows, then a ticket over an agent: each press changes something.
    @Test func coversAllPanelsInTheOrderTheyMoved() {
        var (history, panels) = visited([("agent", "detail")] + Self.rows + [("agent", "ticket")])
        var seen: [[String?]] = []
        for _ in 0..<4 {
            let went = history.goBack(panels.go)
            #expect(went)
            seen.append([panels.at["tree"], panels.at["agent"]])
        }
        #expect(seen == [["E", "detail"], ["D", "detail"], ["C", "detail"], ["B", "detail"]])
        while history.goForward(panels.go) {}
        #expect(panels.at == ["tree": "E", "agent": "ticket"])
    }

    @Test func goingSomewhereNewDropsWhatWasAhead() {
        var (history, panels) = visited(Self.rows)
        for _ in 0..<3 { history.goBack(panels.go) }
        history.visit("F", in: "tree")
        panels.at["tree"] = "F"
        #expect(!history.canGoForward)
        #expect(history.moves.map(\.to) == ["B", "F"])
        history.goBack(panels.go)
        #expect(panels.at["tree"] == "B")
    }

    @Test func goingWhereItIsChangesNothing() {
        var (history, panels) = visited(Self.rows)
        history.goBack(panels.go)
        history.visit("D", in: "tree")
        #expect(history.canGoForward)
        #expect(history.moves.count == 4)
    }

    @Test func passesOverPlacesThatAreGone() {
        var (history, panels) = visited(Self.rows)
        panels.gone = ["C", "D"]
        history.goBack(panels.go)
        #expect(panels.at["tree"] == "B")
        history.goForward(panels.go)
        #expect(panels.at["tree"] == "E")
        panels.gone = ["A", "B", "C", "D"]
        let before = history.position
        let went = history.goBack(panels.go)
        #expect(!went)
        #expect(history.position == before)
    }

    @Test func keepsTheLatestMovesOnly() {
        var history = PanelHistory<Int>()
        for place in 0...(PanelHistory<Int>.limit + 5) { history.visit(place, in: "tree") }
        #expect(history.moves.count == PanelHistory<Int>.limit)
        #expect(history.position == history.moves.count)
        #expect(history.moves.first?.from == 5)
    }

    @Test func theBracketsAreForTheHistoryAndWithControlForPanes() {
        let bindings = Keybindings().bindings
        #expect(bindings[KeyChord("cmd+[")!] == .action(.goBack))
        #expect(bindings[KeyChord("cmd+]")!] == .action(.goForward))
        #expect(bindings[KeyChord("ctrl+cmd+[")!] == .action(.focusPreviousPane))
        #expect(bindings[KeyChord("ctrl+cmd+]")!] == .action(.focusNextPane))
    }

    @Test func aBindingOfTheUsersOwnStays() {
        let bindings = Keybindings(userJSON: Data(#"{"cmd+[": "pane.focusPrevious"}"#.utf8))
        #expect(bindings.bindings[KeyChord("cmd+[")!] == .action(.focusPreviousPane))
        #expect(bindings.chord(for: .goBack) == nil)
    }
}
