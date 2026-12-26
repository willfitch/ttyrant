import Foundation
import Testing

@testable import TTYrantKit

@Suite struct DockPanelsTests {
    private static let home: [(id: String, home: DockPlace)] = [
        ("workspaces", DockPlace(.left)), ("git", DockPlace(.left)), ("agents", DockPlace(.left)),
        ("agentDetail", DockPlace(.right)), ("diff", DockPlace(.right)),
    ]

    private func arranged() -> WindowLayout {
        var layout = WindowLayout()
        layout.arrangePanels(Self.home)
        return layout
    }

    @Test func panelsNoDockHoldsGoHome() {
        let layout = arranged()
        #expect(layout.docks[.left]?.panels == ["workspaces", "git", "agents"])
        #expect(layout.docks[.right]?.panels == ["agentDetail", "diff"])
        #expect(layout.docks[.left]?.selectedPanel == "workspaces")
        #expect(layout.docks[.bottom] == nil)
        #expect(layout.place(of: "diff") == DockPlace(.right))
        #expect(!layout.isShowing("workspaces"))
    }

    @Test func arrangingDropsUnknownAndRepeatedPanelsAndFixesSelection() {
        var layout = WindowLayout()
        var left = Dock()
        left.panels = ["gone", "git"]
        left.selectedPanel = "gone"
        left.isVisible = true
        left.lower = DockGroup(panels: ["git", "agents"], selectedPanel: "agents", isVisible: true)
        layout.docks[.left] = left
        var bottom = Dock()
        bottom.lower = DockGroup(panels: ["diff"])
        layout.docks[.bottom] = bottom
        layout.arrangePanels(Self.home)

        #expect(layout.docks[.left]?.panels == ["git", "workspaces"])
        // The panel it showed is gone: it shows the first one left.
        #expect(layout.docks[.left]?.selectedPanel == "git")
        #expect(layout.docks[.left]?[.lower].panels == ["agents"])
        #expect(layout.isShowing("agents"))
        // The bottom dock has no lower slot.
        #expect(layout.docks[.bottom]?.panels == ["diff"])
        #expect(layout.docks[.bottom]?.lower == nil)
        #expect(layout.docks[.right]?.panels == ["agentDetail"])
    }

    @Test func aPanelTogglesWhereItLives() {
        var layout = arranged()
        layout.togglePanel("diff")
        #expect(layout.isShowing("diff"))
        layout.togglePanel("agentDetail")
        #expect(layout.isShowing("agentDetail") && !layout.isShowing("diff"))
        layout.togglePanel("agentDetail")
        #expect(!layout.isShowing("agentDetail"))
        layout.showPanel("git")
        layout.showPanel("git")
        #expect(layout.isShowing("git"))
        layout.hidePanel("git")
        #expect(!layout.isShowing("git"))
    }

    @Test func aMovedPanelStaysOnShowAndItsOldSlotCloses() {
        var layout = arranged()
        layout.showPanel("git")
        layout.movePanel("git", to: DockPlace(.left, .lower), at: 0)
        #expect(layout.place(of: "git") == DockPlace(.left, .lower))
        #expect(layout.isShowing("git"))
        #expect(layout.docks[.left]?.isVisible == false)
        #expect(layout.docks[.left]?.selectedPanel == "workspaces")
        #expect(layout.docks[.left]?.isOpen == true)

        // Both slots of a side show at once.
        layout.showPanel("agents")
        #expect(layout.shownPanels == [DockPlace(.left): "agents", DockPlace(.left, .lower): "git"])
    }

    @Test func aPanelMovesToAnotherEdgeAtAPlaceAmongItsPanels() {
        var layout = arranged()
        layout.movePanel("agents", to: DockPlace(.right), at: 1)
        #expect(layout.docks[.right]?.panels == ["agentDetail", "agents", "diff"])
        #expect(layout.docks[.left]?.panels == ["workspaces", "git"])
        // Hidden it moves hidden.
        #expect(!layout.isShowing("agents"))

        layout.movePanel("diff", to: DockPlace(.bottom, .lower), at: 9)
        #expect(layout.place(of: "diff") == DockPlace(.bottom))
        #expect(layout.docks[.bottom]?.panels == ["diff"])
        #expect(layout.docks[.bottom]?.selectedPanel == "diff")

        // Within its own slot, the index counts the others.
        layout.movePanel("workspaces", to: DockPlace(.left), at: 1)
        #expect(layout.docks[.left]?.panels == ["git", "workspaces"])
    }

    @Test func docksWithoutAPanelLeaveItOutAndTheLayoutKeepsItsPlace() {
        var layout = arranged()
        layout.showPanel("git")
        let docks = layout.docks(without: ["git", "diff"])
        #expect(docks[.left]?.panels == ["workspaces", "agents"])
        #expect(docks[.left]?.isOpen == false)
        #expect(docks[.right]?.panels == ["agentDetail"])
        #expect(layout.docks[.left]?.panels == ["workspaces", "git", "agents"])
        #expect(layout.docks(without: []) == layout.docks)
    }

    @Test func aMoveCountsOnlyThePanelsThatAreThere() {
        var layout = arranged()
        // Seen: git, agents. Before agents is after git, whatever is off.
        layout.movePanel("diff", to: DockPlace(.left), at: 1, without: ["workspaces"])
        #expect(layout.docks[.left]?.panels == ["workspaces", "git", "diff", "agents"])
        layout.movePanel("agentDetail", to: DockPlace(.left), at: 9, without: ["workspaces"])
        #expect(layout.docks[.left]?.panels.last == "agentDetail")
    }

    @Test func emptyingASlotLeavesNothingSelected() {
        var layout = arranged()
        layout.movePanel("diff", to: DockPlace(.left, .lower), at: 0)
        layout.movePanel("diff", to: DockPlace(.bottom), at: 0)
        #expect(layout.docks[.left]?.lower == nil)
    }

    @Test func aDockWithSlotsSurvivesAFile() throws {
        var layout = arranged()
        layout.movePanel("git", to: DockPlace(.right, .lower), at: 0)
        layout.showPanel("git")
        layout.docks[.right]?.upperShare = 0.4
        layout.docks[.bottom] = Dock()
        layout.movePanel("agents", to: DockPlace(.bottom), at: 0)
        let reread = try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout))
        #expect(reread == layout)
    }

    /// A state file as 0.2.1 wrote it, at version 1: docks without slots,
    /// and the docks for a new window as `leftDock`.
    @Test func aVersionOneStateUpgradesAndReads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("state.json")
        let pane = "6F1B2C3D-0000-4000-8000-000000000001"
        let v1 = """
            {"endedCleanly": true, "version": 1,
             "leftDock": {"isVisible": true, "length": 317, "panels": ["workspaces", "git", "agents", "connections"], "selectedPanel": "agents"},
             "windows": [{"frame": {"height": 600, "width": 900, "x": 10, "y": 20},
               "layout": {
                 "docks": ["right", {"isVisible": true, "length": 416, "panels": ["agentDetail", "diff"], "selectedPanel": "agentDetail"},
                           "left", {"isVisible": true, "length": 317, "panels": ["workspaces", "git", "agents", "connections"], "selectedPanel": "agents"}],
                 "selectedWorkspace": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000002"},
                 "workspaces": [{"id": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000002"},
                   "selectedTab": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000003"},
                   "tabs": [{"activePane": {"rawValue": "\(pane)"}, "id": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000003"},
                             "root": {"pane": {"_0": {"rawValue": "\(pane)"}}}}],
                   "title": "Workspace 1"}]},
               "panes": [{"directory": "/tmp", "id": {"rawValue": "\(pane)"}}]}]}
            """
        try Data(v1.utf8).write(to: url)
        let state = try #require(SavedState.load(from: url))
        #expect(FileManager.default.fileExists(atPath: url.path + ".v1.bak"))
        #expect(state.lastDocks?[.left]?.selectedPanel == "agents")
        let layout = state.windows[0].layout
        #expect(layout.isShowing("agents"))
        #expect(layout.isShowing("agentDetail"))
        #expect(layout.docks[.left]?.lower == nil)
        #expect(layout.docks[.right]?.length == 416)
    }

    /// A state file at version 2, before the ticket on show was kept, and
    /// one with a ticket saved before there was a count of comments.
    @Test func aVersionTwoStateUpgradesAndATicketReads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("state.json")
        let id = #"{"rawValue": "6F1B2C3D-0000-4000-8000-000000000001"}"#
        func file(_ version: Int, _ ticket: String = "") -> Data {
            Data("""
                {"endedCleanly": true, "version": \(version),
                 "windows": [{"frame": {"height": 600, "width": 900, "x": 10, "y": 20}, \(ticket)
                   "layout": {"docks": [], "selectedWorkspace": \(id), "workspaces": [{"id": \(id), "selectedTab": \(id),
                     "tabs": [{"activePane": \(id), "id": \(id), "root": {"pane": {"_0": \(id)}}}], "title": "Workspace 1"}]},
                   "panes": [{"directory": "/tmp", "id": \(id)}]}]}
                """.utf8)
        }
        try file(2).write(to: url)
        let old = try #require(SavedState.load(from: url))
        #expect(old.windows.count == 1 && old.windows.first?.ticket == nil)
        #expect(FileManager.default.fileExists(atPath: url.path + ".v2.bak"))

        try file(3, """
            "ticket": {"plugin": "p", "ticket": "1", "key": "KEY-1", "title": "One", "url": "https://example.com/1",
              "status": "Open", "progress": "toDo", "reason": "pasted", "isRemoved": false},
            """).write(to: url)
        let ticket = try #require(SavedState.load(from: url)?.windows.first?.ticket)
        #expect(ticket.key == "KEY-1" && ticket.commentCount == nil)
    }
}
