/// Where a window's side panels have been, for going back and forward through
/// all of them. It keeps moves and not places: with several panels on show, a
/// place gone back to may be on screen already, while a move undone always
/// changes something. What a place is, only its panel knows.
public struct PanelHistory<Place: Equatable> {
    public struct Move: Equatable {
        public let panel: String
        public let from: Place
        public let to: Place
    }

    /// How many moves are kept; the oldest go first.
    public static var limit: Int { 200 }

    public private(set) var moves: [Move] = []
    /// How many of the moves are behind; the rest are ahead.
    public private(set) var position = 0
    /// Where each panel is, as far as the history knows.
    private var places: [String: Place] = [:]

    public init() {}

    public var canGoBack: Bool { position > 0 }
    public var canGoForward: Bool { position < moves.count }

    /// Notes that a panel went somewhere. The first place of a panel is only
    /// where it starts. Going where it is already changes nothing; going
    /// anywhere else drops what was ahead.
    public mutating func visit(_ place: Place, in panel: String) {
        let from = places.updateValue(place, forKey: panel)
        guard let from, from != place else { return }
        moves.removeSubrange(position...)
        moves.append(Move(panel: panel, from: from, to: place))
        if moves.count > Self.limit { moves.removeFirst(moves.count - Self.limit) }
        position = moves.count
    }

    /// Undoes the last move that can be undone, passing over the others.
    /// `go` takes a panel to a place, and says whether that did anything.
    /// False when there was none, and then nothing has changed.
    @discardableResult
    public mutating func goBack(_ go: (_ panel: String, _ place: Place) -> Bool) -> Bool {
        for index in moves.indices[..<position].reversed() where go(moves[index].panel, moves[index].from) {
            places[moves[index].panel] = moves[index].from
            position = index
            return true
        }
        return false
    }

    /// Makes the next move that can be made again, as `goBack` undoes one.
    @discardableResult
    public mutating func goForward(_ go: (_ panel: String, _ place: Place) -> Bool) -> Bool {
        for index in moves.indices[position...] where go(moves[index].panel, moves[index].to) {
            places[moves[index].panel] = moves[index].to
            position = index + 1
            return true
        }
        return false
    }
}
