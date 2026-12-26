/// A panel that takes part in its window's history. It tells the history of
/// each place it goes to, and is asked to go to one again.
@MainActor
protocol HistoryPanel: AnyObject {
    /// Whether the panel is at a place now. Going there would do nothing.
    func isAt(_ place: AnyHashable) -> Bool
    /// Goes to a place it was at before, and opens, runs and connects
    /// nothing. False when the place is gone.
    func go(to place: AnyHashable) -> Bool
}
