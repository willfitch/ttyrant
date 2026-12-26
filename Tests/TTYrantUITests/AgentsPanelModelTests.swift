import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct AgentsPanelModelTests {
    private func model(agents panes: [String]) -> AgentsPanelModel {
        let store = AgentStore()
        for pane in panes { store.apply(AgentEvent(paneID: pane, name: "SessionStart")) }
        return AgentsPanelModel(store: store)
    }

    @Test func theDetailIsOfTheTabOnShow() {
        let model = model(agents: ["one", "two"])
        #expect(model.detailed == nil)
        model.activePane = "two"
        model.tabPanes = ["two"]
        #expect(model.detailed?.paneID == "two")
        // A shell beside an agent, in the same tab.
        model.activePane = "shell"
        model.tabPanes = ["shell", "one"]
        #expect(model.detailed?.paneID == "one")
        // A tab with none does not show one from elsewhere.
        model.tabPanes = ["shell"]
        #expect(model.detailed == nil)
        // A review is about its agent.
        model.activePane = "review"
        model.tabPanes = ["review"]
        model.subjectPane = "two"
        #expect(model.detailed?.paneID == "two")
    }

    @Test func aStepFromAPaneWithNoAgentGoesBackToTheLastOne() {
        let model = model(agents: ["one", "two", "three", "four"])
        // Never on an agent: from the near end.
        model.activePane = "shell"
        #expect(model.neighbor(offset: 1)?.paneID == "one")
        #expect(model.neighbor(offset: -1)?.paneID == "four")
        model.activePane = "two"
        #expect(model.neighbor(offset: 1)?.paneID == "three")
        // Through more than one pane with none.
        model.activePane = "query"
        model.activePane = "shell"
        #expect(model.neighbor(offset: 1)?.paneID == "two")
        #expect(model.neighbor(offset: -1)?.paneID == "two")
        // The agent is gone.
        model.store.apply(AgentEvent(paneID: "two", name: "SessionEnd"))
        #expect(model.neighbor(offset: 1)?.paneID == "one")
    }

    @Test func aSilentClaudeIsSaidToBeInItsTab() {
        let model = model(agents: ["one"])
        let start = Date(timeIntervalSince1970: 1000)
        for wait in [0.0, 30] { model.store.look(atPanesRunningClaude: ["one", "quiet"], at: start + wait) }
        #expect(model.store.silentPanes == ["quiet"])
        model.activePane = "one"
        model.tabPanes = ["one"]
        #expect(!model.isTabSilent && model.silentPaneElsewhere == "quiet")
        model.activePane = "quiet"
        model.tabPanes = ["quiet"]
        #expect(model.detailed == nil && model.isTabSilent && model.silentPaneElsewhere == nil)
    }

    @Test func aPinHoldsTheDetailUntilUnpinned() {
        let model = model(agents: ["one", "two"])
        model.activePane = "two"
        model.togglePin()
        #expect(model.isPinned)

        // Leaving and coming back keeps it.
        model.activePane = "one"
        #expect(model.detailed?.paneID == "two")
        model.activePane = "two"
        model.activePane = "one"
        #expect(model.isPinned)
        #expect(model.detailed?.paneID == "two")

        model.togglePin()
        #expect(!model.isPinned)
        #expect(model.detailed?.paneID == "one")
    }

    @Test func theBarKnowsWhereTheClearMarkIs() throws {
        let model = model(agents: ["p"])
        var agent = try #require(model.store.roster["p"])
        model.clearMark = ClearMark(percent: 0)
        #expect(model.meter(agent) == nil)
        // Empty until the usage is known.
        for mark in [ClearMark(percent: 60, tokens: 180_000), ClearMark(percent: 60)] {
            model.clearMark = mark
            #expect(model.meter(agent)?.gauge.fill == 0)
            #expect(model.meter(agent)?.threshold == mark.threshold)
        }
        agent.contextPercent = 16
        #expect(model.meter(agent)?.threshold == "60% full")
        #expect(model.dueClear(agent) == nil)
        agent.contextPercent = 60
        #expect(model.dueClear(agent)?.threshold == "60% full")

        model.clearMark = ClearMark(percent: 60, tokens: 180_000)
        agent.contextTokens = 179_600
        #expect(model.meter(agent)?.threshold == "180k tokens")
        #expect(model.dueClear(agent) == nil)
        agent.contextTokens = 180_000
        #expect(model.dueClear(agent)?.threshold == "180k tokens")

        #expect(model.meter(agent)?.compactions == 0)
        agent.compactions = 2
        #expect(model.meter(agent)?.compactions == 2)
        #expect(model.meter(agent)?.isCompactionDue == false)
        model.clearMark.compactions = 2
        #expect(model.meter(agent)?.isCompactionDue == true)

        model.showsUsageBar = false
        #expect(model.meter(agent) == nil)
    }

    /// Two workspaces in one window and one in another, each tab with an
    /// agent but "quiet"; rows 40 high, one after the other from the top.
    private func listed(grouped: Bool) -> (AgentsPanelModel, [PaneGroup]) {
        func group(_ title: String, window: Int, _ tabs: [[String]]) -> PaneGroup {
            PaneGroup(
                id: WorkspaceID(), window: window, title: title,
                tabs: tabs.map { PaneGroup.Tab(id: TabID(), panes: $0) })
        }
        let groups = [
            group("One", window: 0, [["a"], ["quiet"], ["b", "c"]]), group("Two", window: 0, [["d"], ["e"]]),
            group("Far", window: 1, [["z"]]),
        ]
        let model = model(agents: ["a", "b", "c", "d", "e", "z"])
        model.store.setGroups(groups)
        model.store.groupsByWorkspace = grouped
        for (row, pane) in ["a", "b", "c", "d", "e", "z"].enumerated() {
            model.rowFrames[pane] = CGRect(x: 0, y: CGFloat(row) * 40, width: 200, height: 40)
        }
        model.sectionFrames = [
            groups[0].id: CGRect(x: 0, y: 0, width: 200, height: 120),
            groups[1].id: CGRect(x: 0, y: 120, width: 200, height: 80),
            groups[2].id: CGRect(x: 0, y: 200, width: 200, height: 40),
        ]
        return (model, groups)
    }

    @Test func aRowDroppedInTheFlatListMovesItsTab() {
        let (model, groups) = listed(grouped: false)
        let one = groups[0], two = groups[1]
        // Below c, still above d: after the split tab, in its own workspace.
        #expect(model.landing(of: "a", at: 118)?.move == TabMove(tab: one.tabs[0].id, workspace: one.id, index: 2))
        // Past d: into the second workspace, before e.
        #expect(model.landing(of: "a", at: 150)?.move == TabMove(tab: one.tabs[0].id, workspace: two.id, index: 1))
        // A split tab's agent takes the tab, and the line is at the gap.
        #expect(
            model.landing(of: "c", at: 10)
                == .init(move: TabMove(tab: one.tabs[2].id, workspace: one.id, index: 0), line: -2))
        // Up from the second workspace to between c and d: d's own stays its.
        #expect(model.landing(of: "e", at: 125)?.move == TabMove(tab: two.tabs[1].id, workspace: two.id, index: 0))
        // Past the other window's agent: after the last of its own window.
        #expect(model.landing(of: "a", at: 235)?.move == TabMove(tab: one.tabs[0].id, workspace: two.id, index: 2))
    }

    @Test func aRowLetGoWhereItCameFromMovesNothing() {
        for grouped in [false, true] {
            let (model, _) = listed(grouped: grouped)
            #expect(model.landing(of: "a", at: 30) == nil)
            #expect(model.landing(of: "b", at: 100) == nil)
            #expect(model.landing(of: "d", at: 125) == nil)
            // Another window's agent has nowhere to go in this list.
            #expect(model.landing(of: "z", at: 10) == nil)
            #expect(model.landing(of: "gone", at: 10) == nil)
        }
    }

    @Test func aRowDroppedInAGroupGoesToThatWorkspace() {
        let (model, groups) = listed(grouped: true)
        let one = groups[0], two = groups[1]
        // At the bottom of its own group it stays in it.
        #expect(model.landing(of: "a", at: 118)?.move == TabMove(tab: one.tabs[0].id, workspace: one.id, index: 2))
        // Just inside the next group: its first tab.
        #expect(model.landing(of: "a", at: 122)?.move == TabMove(tab: one.tabs[0].id, workspace: two.id, index: 0))
        #expect(model.landing(of: "e", at: 110)?.move == TabMove(tab: two.tabs[1].id, workspace: one.id, index: 3))
        // Between the two agents of a split tab: before the tab, and the line is above both.
        #expect(
            model.landing(of: "e", at: 90)
                == .init(move: TabMove(tab: two.tabs[1].id, workspace: one.id, index: 2), line: 38))
        // Over another window's group: nowhere.
        #expect(model.landing(of: "a", at: 220) == nil)
    }

    @Test func aDropAsksForTheMoveAndEndsTheDrag() {
        let (model, groups) = listed(grouped: true)
        var moves: [TabMove] = []
        model.onMove = { moves.append($0) }
        model.drag("b", to: CGPoint(x: 5, y: 150))
        #expect(model.isMoving("b") && model.isMoving("c") && !model.isMoving("a"))
        #expect(model.landing?.line == 158)
        // d closes up behind the two rows, which leave room for it; e stays.
        #expect(model.offset(ofRow: "d") == -84)
        #expect(model.offset(ofRow: "e") == 0 && model.offset(ofRow: "a") == 0)
        model.drop("b", at: CGPoint(x: 5, y: 150))
        #expect(moves == [TabMove(tab: groups[0].tabs[2].id, workspace: groups[1].id, index: 1)])
        #expect(model.landing == nil && !model.isMoving("b"))
        model.drag("a", to: CGPoint(x: 5, y: 30), offset: 12)
        #expect(model.offset(ofRow: "a") == 12 && model.offset(ofRow: "b") == 0)
        model.drop("a", at: CGPoint(x: 5, y: 30))
        #expect(moves.count == 1)
    }

    @Test func aRowDroppedOnAFoldedGroupGoesToItsEnd() {
        let (model, groups) = listed(grouped: true)
        let one = groups[0], two = groups[1], far = groups[2]
        model.store.toggleFolded(two.id)
        model.store.toggleFolded(far.id)
        // As laid out then: titles alone, with no rows.
        for pane in ["d", "e", "z"] { model.rowFrames[pane] = nil }
        model.sectionFrames[two.id] = CGRect(x: 0, y: 120, width: 200, height: 20)
        model.sectionFrames[far.id] = CGRect(x: 0, y: 140, width: 200, height: 20)
        #expect(
            model.landing(of: "a", at: 130)
                == .init(move: TabMove(tab: one.tabs[0].id, workspace: two.id, index: 2), line: 142))
        // The title closes up with the rows over it.
        model.drag("a", to: CGPoint(x: 5, y: 130))
        #expect(model.offset(ofTitle: model.sections[1]) == -44)
        // Another window's group takes nothing, folded or not.
        #expect(model.landing(of: "a", at: 155) == nil)
        // Its own group is as before.
        #expect(model.landing(of: "a", at: 118)?.move == TabMove(tab: one.tabs[0].id, workspace: one.id, index: 2))
    }

    @Test func foldedGroupsAreRemembered() throws {
        let name = "agents-panel-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let groups = ["One", "Two"].map { PaneGroup(id: WorkspaceID(), title: $0, tabs: []) }
        let store = AgentStore(defaults: defaults)
        store.setGroups(groups)
        #expect(!store.isFolded(groups[0].id) && !store.isFolded(nil))
        store.toggleFolded(groups[0].id)
        store.toggleFolded(nil)

        let next = AgentStore(defaults: defaults)
        #expect(next.isFolded(groups[0].id) && next.isFolded(nil) && !next.isFolded(groups[1].id))
        // A workspace that is gone is forgotten at the next fold.
        next.setGroups([groups[1]])
        next.toggleFolded(nil)
        #expect(!next.isFolded(groups[0].id) && !next.isFolded(nil))
    }

    @Test func groupingIsRemembered() throws {
        let name = "agents-panel-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AgentsPanelModel(store: AgentStore(defaults: defaults))
        // On until it is turned off.
        #expect(model.groupsByWorkspace)
        model.toggleGrouping()
        #expect(!AgentStore(defaults: defaults).groupsByWorkspace)
        model.toggleGrouping()
        #expect(AgentStore(defaults: defaults).groupsByWorkspace)
    }
}
