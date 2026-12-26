import Foundation
import Observation
import TTYrantKit

/// What the app knows of a panel apart from its view, which each window makes.
@MainActor
struct PanelInfo {
    let id: String
    let title: String
    /// For the panel's button in the strip.
    let icon: Icon
    /// Where the panel starts, until it is moved.
    let home: DockPlace
    /// Whether the panel exists at all just now: one that shows what a plugin
    /// has is there only while the plugin is on. Read from observable state,
    /// so that a change is noticed.
    var isAvailable: @MainActor () -> Bool = { true }
}

/// The panels there are, and which of them the user turned off in the Tools
/// menu. The choice holds for every window and is kept across launches.
@MainActor
final class PanelStore {
    /// In strip and menu order.
    let panels: [PanelInfo]
    /// Called when a panel is turned on or off, or comes or goes with its plugin.
    var onChange: (() -> Void)?

    private let defaults: UserDefaults?
    private static let offKey = "panelsOff"
    /// Ids this build does not know stay in it, for the build that does.
    private var off: Set<String>

    /// `defaults` remembers the choice; without it nothing is kept.
    init(panels: [PanelInfo] = PanelStore.builtIn, defaults: UserDefaults? = nil) {
        self.panels = panels
        self.defaults = defaults
        off = Set(defaults?.stringArray(forKey: Self.offKey) ?? [])
        watchAvailability()
    }

    static let builtIn = [
        PanelInfo(id: TerminalWindowController.workspacesPanel, title: "Workspaces", icon: .stack, home: DockPlace(.left)),
        PanelInfo(id: TerminalWindowController.gitPanel, title: "Git", icon: .merge, home: DockPlace(.left)),
        PanelInfo(id: TerminalWindowController.agentsPanel, title: "Agents", icon: .sparkle, home: DockPlace(.left)),
        PanelInfo(
            id: TerminalWindowController.connectionsPanel, title: "Connections", icon: .database, home: DockPlace(.left)),
        PanelInfo(id: TerminalWindowController.macrosPanel, title: "Macros", icon: .play, home: DockPlace(.left)),
        PanelInfo(
            id: TerminalWindowController.agentDetailPanel, title: "Agent Detail", icon: .bot, home: DockPlace(.right)),
        PanelInfo(id: TerminalWindowController.diffPanel, title: "Diff", icon: .plusMinus, home: DockPlace(.right)),
        PanelInfo(id: TerminalWindowController.ticketsPanel, title: "Tickets", icon: .ticketLine, home: DockPlace(.right)),
    ]

    /// Those of the app, with the Tickets panel only while a plugin has tickets.
    static func builtIn(with plugins: PluginStore) -> [PanelInfo] {
        builtIn.map { panel in
            guard panel.id == TerminalWindowController.ticketsPanel else { return panel }
            var panel = panel
            panel.isAvailable = { [weak plugins] in plugins?.hasTickets ?? false }
            return panel
        }
    }

    /// The panels the Tools menu lists.
    var available: [PanelInfo] { panels.filter { $0.isAvailable() } }

    /// The panels no window shows: turned off, or gone with their plugin.
    var absent: Set<String> {
        off.union(panels.filter { !$0.isAvailable() }.map(\.id))
    }

    func isOn(_ id: String) -> Bool { !off.contains(id) }

    func set(_ id: String, on: Bool) {
        guard isOn(id) != on else { return }
        if on { off.remove(id) } else { off.insert(id) }
        defaults?.set(off.sorted(), forKey: Self.offKey)
        onChange?()
    }

    private func watchAvailability() {
        withObservationTracking {
            for panel in panels { _ = panel.isAvailable() }
        } onChange: { [weak self] in
            // Called before the change is made.
            Task { @MainActor in
                self?.watchAvailability()
                self?.onChange?()
            }
        }
    }
}
