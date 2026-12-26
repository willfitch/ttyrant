#if os(macOS)
import Foundation

// TTYrant: this whole file. Reads the text of the buffer without touching
// the selection or the find state, and later selects a match found in it.

/// Rows of the buffer. A row's number counts the lines trimmed off the top,
/// so it stays the same line's while output pushes older ones out.
public struct TTYrantRows: Sendable {
    public struct Row: Sendable {
        public var text: String
        /// Whether it goes on with the line of the row before it.
        public var isWrapped: Bool
    }
    /// The number of the first of `rows`.
    public var first: Int
    public var rows: [Row]
}

extension TerminalView {
    /// Reads up to `count` rows that end before a row, or at the bottom for
    /// nil: nil when there are none. Each call takes the terminal's lock for
    /// those rows alone. For any thread; it does not hold the view, which
    /// must not be let go off the main thread.
    public func ttyrantRowReader() -> @Sendable (_ end: Int?, _ count: Int) -> TTYrantRows? {
        { [weak renderOwner] end, count in
            let rows = renderOwner?.ttyrantWithTerminal { terminal -> TTYrantRows? in
                let buffer = terminal.displayBuffer
                let top = buffer.linesTop
                let last = min(end.map { $0 - top } ?? buffer.lines.count, buffer.lines.count)
                let first = max(0, last - count)
                guard first < last else { return nil }
                let cache = SearchLineCache(terminal: terminal)
                return TTYrantRows(
                    first: top + first,
                    rows: (first..<last).map { row in
                        let text = cache.translateBufferLineToStringWithWrap(lineIndex: row, trimRight: true, lastRow: row)
                        return TTYrantRows.Row(text: text.lineAsString, isWrapped: buffer.lines[row].isWrapped)
                    })
            }
            return rows ?? nil
        }
    }

    /// Selects `length` characters at `offset` in a line, and scrolls to
    /// them. `line` is the text of the whole line, its wrapped rows joined,
    /// that was read at `row`. When another is there now (the terminal was
    /// resized or cleared), the nearest one with that text is taken; false
    /// when there is none.
    public func ttyrantReveal(line: String, row: Int, offset: Int, length: Int) -> Bool {
        let target: Int?? = withTerminal { terminal -> Int?? in
            guard let search, let selection else { return nil }
            let buffer = terminal.displayBuffer
            let cache = SearchLineCache(terminal: terminal)
            let count = buffer.lines.count
            func offsets(_ row: Int) -> [Int]? {
                // The start of the top row's line may have been trimmed off.
                guard row >= 0, row < count, row == 0 || !buffer.lines[row].isWrapped else { return nil }
                let entry = cache.translateBufferLineToStringWithWrap(lineIndex: row, trimRight: true)
                return entry.lineAsString == line ? entry.lineOffsets : nil
            }
            let expected = min(max(row - buffer.linesTop, 0), max(count - 1, 0))
            for distance in 0..<max(count, 1) {
                for row in distance == 0 ? [expected] : [expected - distance, expected + distance] {
                    guard let offsets = offsets(row) else { continue }
                    let found = SearchEngine(terminal: terminal, lineCache: cache).ttyrantResult(
                        term: String(line.dropFirst(offset).prefix(length)), at: offset, row: row, offsets: offsets)
                    let range = search.selectionRange(for: found)
                    selection.setSelection(start: range.start, end: range.end)
                    let isVisible = (buffer.yDisp..<buffer.yDisp + buffer.rows).contains(found.row)
                    return .some(isVisible ? nil : found.row - buffer.rows / 2)
                }
            }
            return nil
        }
        guard let target else { return false }
        invalidateTerminalContents()
        if let target { scrollTo(row: target) }
        return true
    }

    /// How many lines the main screen has above it.
    public var ttyrantScrollbackCount: Int {
        withTerminal { max(0, $0.normalBuffer.lines.count - $0.normalBuffer.rows) }
    }

    /// Changes how many lines are kept above the screen, in place: all of
    /// them for nil. Fewer than there are drops the oldest.
    public func ttyrantSetScrollback(_ lines: Int?) {
        let lines = lines ?? TerminalOptions.unlimitedScrollback
        withTerminal { terminal in
            guard terminal.options.scrollback != lines else { return }
            let trimmed = terminal.normalBuffer.lines.count
            terminal.changeScrollback(lines)
            search?.invalidate()
            // The selection is by row, and the rows have moved.
            if terminal.normalBuffer.lines.count < trimmed { selection?.selectNone() }
        }
        invalidateTerminalContents()
        updateScroller()
    }
}
#endif
