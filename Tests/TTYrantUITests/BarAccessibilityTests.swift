import AppKit
import Testing

@testable import TTYrantKit
@testable import TTYrantUI

/// What VoiceOver is told of the tabs, the strip's buttons and the broadcast's chips.
@MainActor @Suite struct BarAccessibilityTests {
    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    private func element(_ role: NSAccessibility.Role, _ label: String, in view: NSView) -> NSView? {
        views(in: view).first { $0.accessibilityRole() == role && $0.accessibilityLabel() == label }
    }

    private final class Chosen: TabBarDelegate {
        var selected: [TabID] = []
        func tabBar(_ bar: TabBarView, select id: TabID) { selected.append(id) }
        func tabBar(_ bar: TabBarView, close id: TabID) {}
        func tabBar(_ bar: TabBarView, move id: TabID, to index: Int) {}
        func tabBarNewTab(_ bar: TabBarView) {}
        func tabBarGoBack(_ bar: TabBarView) {}
        func tabBarGoForward(_ bar: TabBarView) {}
        func tabBarSearchTabs(_ bar: TabBarView) {}
        func tabBar(_ bar: TabBarView, tearOff id: TabID, at screenPoint: NSPoint) {}
        func tabBar(_ bar: TabBarView, give id: TabID, to target: TabBarView, at index: Int) {}
        func tabBar(_ bar: TabBarView, menuFor id: TabID) -> NSMenu? { nil }
        func tabBar(_ bar: TabBarView, hoverOutsideAt screenPoint: NSPoint?) {}
        func tabBar(_ bar: TabBarView, drop id: TabID, outsideAt screenPoint: NSPoint) -> Bool { false }
    }

    @Test func aTabTellsWhetherItIsSelectedAndWhatItsDotSays() throws {
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 1200, height: TabBarView.height))
        let chosen = Chosen()
        bar.delegate = chosen
        var items = ["one", "two", "three", "four"].map { TabBarItem(id: TabID(), title: $0) }
        items[1].attention = .blocked
        items[2].command = .failed
        items[3].command = .succeeded
        bar.update(items: items, selected: items[0].id)
        let one = try #require(element(.radioButton, "one", in: bar))
        let two = try #require(element(.radioButton, "two, An agent here needs you", in: bar))
        #expect(element(.radioButton, "three, A command failed", in: bar) != nil)
        #expect(element(.radioButton, "four, A command finished", in: bar) != nil)
        #expect(one.accessibilityValue() as? Bool == true && two.accessibilityValue() as? Bool == false)

        #expect(two.accessibilityPerformPress() && chosen.selected == [items[1].id])
        items[1].attention = nil
        bar.update(items: items, selected: items[1].id)
        #expect(one.accessibilityValue() as? Bool == false && two.accessibilityValue() as? Bool == true)
        #expect(two.accessibilityLabel() == "two")
        // The one on show stays, as with a click.
        #expect(two.accessibilityPerformPress() && chosen.selected.count == 1)
    }

    @Test func aStripButtonTellsWhetherItsPanelIsOnShow() throws {
        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        let controller = TerminalWindowController(app: app, docks: [:])
        controller.newTab(directory: nil)
        let content = try #require(controller.window?.contentView)
        let area = try #require(views(in: content).compactMap { $0 as? DockAreaView }.first)
        let agents = try #require(element(.button, "Agents", in: content))
        let before = try #require(agents.accessibilityValue() as? String)
        #expect(["Shown", "Hidden"].contains(before))
        controller.togglePanel(TerminalWindowController.agentsPanel)
        let after = before == "Shown" ? "Hidden" : "Shown"
        #expect(agents.accessibilityValue() as? String == after)
        area.setBadge(1, panel: TerminalWindowController.agentsPanel)
        #expect(agents.accessibilityValue() as? String == "\(after), 1 needs you")
        area.setBadge(12, panel: TerminalWindowController.agentsPanel)
        #expect(agents.accessibilityValue() as? String == "\(after), 12 need you")
        area.setBadge(0, panel: TerminalWindowController.agentsPanel)
        #expect(agents.accessibilityValue() as? String == after)
    }

    @Test func aChipInAPanesCornerHasANameAndCanBePressed() throws {
        let pane = TerminalPane(id: PaneID(), directory: nil, appearance: Appearance())
        defer { pane.terminate() }
        var pressed = 0
        pane.onBroadcastChipClick = { pressed += 1 }
        pane.broadcastChip = (2, "zsh", true)
        let chip = try #require(element(.checkBox, "Pane 2, zsh", in: pane.view))
        #expect(chip.accessibilityValue() as? Bool == true)
        #expect(chip.accessibilityPerformPress() && pressed == 1)
        pane.broadcastChip = (1, "vim", false)
        #expect(chip.accessibilityLabel() == "Pane 1, vim" && chip.accessibilityValue() as? Bool == false)
    }
}
