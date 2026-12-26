/// A tab the user closed, as a save at quit would have it: its splits, and
/// each pane's directory and Claude session. Reopening it puts it back where
/// it was, with Claude resumed.
public struct ClosedTab: Equatable, Sendable {
    public var tab: Tab
    public var panes: [SavedState.Pane]
    /// The workspace it was in, and its place there.
    public var workspace: WorkspaceID
    public var index: Int
    /// What each terminal pane showed, with its colors, to draw again. Kept
    /// in memory only, also when the history of open terminals is saved.
    public var transcripts: [PaneID: String]

    public init(
        tab: Tab, panes: [SavedState.Pane], workspace: WorkspaceID, index: Int, transcripts: [PaneID: String] = [:]
    ) {
        self.tab = tab
        self.panes = panes
        self.workspace = workspace
        self.index = index
        self.transcripts = transcripts
    }

    public func pane(_ id: PaneID) -> SavedState.Pane? { panes.first { $0.id == id } }
}

/// The tabs closed while the app runs, the latest last. Not saved: like a
/// browser's, the list is for this run only.
public struct ClosedTabs: Equatable, Sendable {
    public private(set) var tabs: [ClosedTab] = []
    /// How many are kept.
    public static let limit = 20

    public init() {}

    public mutating func remember(_ tab: ClosedTab) {
        tabs.append(tab)
        if tabs.count > Self.limit { tabs.removeFirst(tabs.count - Self.limit) }
    }

    public mutating func takeLatest() -> ClosedTab? { tabs.popLast() }
}
