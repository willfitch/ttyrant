/// How far a terminal's history has been read. Only the engine it came from
/// can go on from it.
public struct HistoryPlace: Sendable {
    public let value: any Sendable
    public init(_ value: any Sendable) { self.value = value }
}

/// The next part of a terminal's history: its main screen and scrollback,
/// with colors, as output that draws them again when fed back.
public struct HistorySlice: Sendable {
    /// Whether it begins at the top again: what was read before is gone from
    /// the terminal, or has changed.
    public var startsOver: Bool
    /// The lines that have left the screen, and don't change any more.
    public var settled: [UInt8]
    /// How many rows those take in the terminal.
    public var rows: Int
    /// The lines still on the screen. Nil when there is more to read before them.
    public var rest: [UInt8]?
    /// How many rows the terminal has, read or not.
    public var kept: Int
    /// Where to read on.
    public var place: HistoryPlace

    public init(startsOver: Bool, settled: [UInt8], rows: Int, rest: [UInt8]?, kept: Int, place: HistoryPlace) {
        self.startsOver = startsOver
        self.settled = settled
        self.rows = rows
        self.rest = rest
        self.kept = kept
        self.place = place
    }
}

/// Reads on from a place, or from the top for nil, about `count` rows at
/// most. `beforePrompt` ends it above the last prompt, whatever came after.
/// Nil when the terminal is gone.
public typealias HistoryReader = @Sendable (_ place: HistoryPlace?, _ beforePrompt: Bool, _ count: Int) -> HistorySlice?
