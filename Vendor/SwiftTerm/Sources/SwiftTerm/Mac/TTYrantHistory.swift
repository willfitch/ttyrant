#if os(macOS)
import Foundation

// TTYrant: this whole file. The main screen's text with its colors, read bit
// by bit under the terminal's lock, so that it can be saved while the
// terminal works and drawn again later.

/// How far the history has been read.
public struct TTYrantHistoryPlace: Equatable, Sendable {
    /// Changes when rows that were read may be others now: the scrollback was
    /// cleared, or the terminal resized.
    var epoch: UInt64
    /// The next row, counted with the ones that were dropped off the top.
    var row: Int
}

/// The next part of the history, as output that draws it again when fed back.
public struct TTYrantHistorySlice: Sendable {
    /// Whether it begins at the top again: what was read before is gone from
    /// the terminal, or has changed.
    public var startsOver: Bool
    /// The lines that have left the screen, and don't change any more.
    public var settled: [UInt8]
    /// How many rows those take in the terminal.
    public var rows: Int
    /// The lines still on the screen, up to the end. Nil when there is more
    /// to read before them.
    public var rest: [UInt8]?
    /// How many rows there are above the end, read or not.
    public var kept: Int
    public var place: TTYrantHistoryPlace
}

extension TerminalView {
    /// Reads the main screen and its scrollback, up to the line above the
    /// cursor, from a place on or from the top for nil: no more than about
    /// `count` rows of the scrollback. With `beforePrompt` it ends above the
    /// last prompt, whatever came after it. A prompt that waits for a command
    /// is always left out, all of its lines: the next shell draws its own.
    ///
    /// Each call takes the terminal's lock. For any thread; it does not hold
    /// the view, and returns nil when that is gone.
    public func ttyrantHistoryReader()
        -> @Sendable (_ place: TTYrantHistoryPlace?, _ beforePrompt: Bool, _ count: Int) -> TTYrantHistorySlice?
    {
        { [weak renderOwner] place, beforePrompt, count in
            renderOwner?.ttyrantWithTerminal { terminal in
                let buffer = terminal.normalBuffer
                let top = buffer.linesTop
                let end = buffer.ttyrantHistoryEnd(beforePrompt: beforePrompt)
                let settledEnd = buffer.ttyrantLineStart(atOrBefore: min(buffer.yBase, end))

                var row = 0
                var startsOver = true
                if let place, place.epoch == buffer.ttyrantEpoch, place.row >= top, place.row - top <= settledEnd {
                    row = place.row - top
                    startsOver = false
                }
                var writer = TTYrantHistoryWriter(buffer: buffer)
                var stop = settledEnd
                if settledEnd - row > count {
                    // To the end of a line, as the next part starts with a new one.
                    stop = row + count
                    while stop < settledEnd && buffer.lines[stop].isWrapped { stop += 1 }
                }
                writer.write(rows: row..<stop)
                let settled = writer.text
                var rest: [UInt8]?
                if stop == settledEnd {
                    writer.text = []
                    writer.write(rows: stop..<end)
                    rest = writer.text
                }
                return TTYrantHistorySlice(
                    startsOver: startsOver, settled: settled, rows: stop - row, rest: rest, kept: end,
                    place: TTYrantHistoryPlace(epoch: buffer.ttyrantEpoch, row: top + stop))
            }
        }
    }

    /// The last `maxLines` rows of the same at once, or nil when they are
    /// empty. Lines the terminal wrapped are joined, so they wrap again at
    /// the new width.
    public func ttyrantTranscript(maxLines: Int, beforePrompt: Bool = false) -> String? {
        withTerminal { terminal in
            let buffer = terminal.normalBuffer
            let end = buffer.ttyrantHistoryEnd(beforePrompt: beforePrompt)
            var writer = TTYrantHistoryWriter(buffer: buffer)
            writer.write(rows: buffer.ttyrantLineStart(atOrBefore: max(0, end - maxLines))..<end)
            let text = String(decoding: writer.text, as: UTF8.self)
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
    }
}

extension Buffer {
    /// The row the history ends above.
    fileprivate func ttyrantHistoryEnd(beforePrompt: Bool) -> Int {
        let cursor = min(yBase + y, lines.count)
        let waits = semanticInput == .prompt || semanticInput == .armed
        guard beforePrompt || waits, let prompt = semanticPromptStartRow else { return ttyrantLineStart(atOrBefore: cursor) }
        return ttyrantLineStart(atOrBefore: min(prompt, cursor))
    }

    /// The row where the line that `row` is a part of begins.
    fileprivate func ttyrantLineStart(atOrBefore row: Int) -> Int {
        var row = row
        while row > 0 && row < lines.count && lines[row].isWrapped { row -= 1 }
        return row
    }
}

/// Makes text with SGR sequences of a buffer's rows.
private struct TTYrantHistoryWriter {
    let buffer: Buffer
    var text: [UInt8] = []
    /// The SGR sequence of each look, made once.
    private var sequences: [PackedAttributeKey: [UInt8]] = [:]

    init(buffer: Buffer) { self.buffer = buffer }

    /// `rows` begin and end with whole lines.
    mutating func write(rows: Range<Int>) {
        let arena = buffer.cellArena
        let plain = PackedCell().attributeKey
        var look = plain
        for row in rows {
            let line = buffer.lines[row]
            let joinsNext = row + 1 < rows.upperBound && buffer.lines[row + 1].isWrapped
            // A line that runs on into the next keeps its every cell: a space
            // at its end is a space between words.
            var count = line.count
            if !joinsNext {
                while count > 0 {
                    let code = arena.logicalCode(for: line.packedCell(at: count - 1))
                    guard code == 0 || code == 32 else { break }
                    count -= 1
                }
            }
            var followsWide = false
            for column in 0..<count {
                let cell = line.packedCell(at: column)
                let code = arena.logicalCode(for: cell)
                // The second cell of a wide character draws nothing.
                defer { followsWide = cell.widthState == .wide }
                if followsWide && code == 0 { continue }
                show(cell, look: &look)
                if code == 0 {
                    text.append(32)
                } else if cell.contentTag == .codepoint, code < 0x80 {
                    text.append(UInt8(code))
                } else {
                    text.append(contentsOf: arena.text(for: cell).utf8)
                }
            }
            guard !joinsNext else { continue }
            // A background that runs on to the edge does so at any width.
            if line.count > count {
                let last = line.packedCell(at: line.count - 1)
                if last.attributeKey != plain, arena.attribute(for: last).bg != .defaultColor {
                    show(last, look: &look)
                    text.append(contentsOf: Array("\u{1b}[K".utf8))
                }
            }
            if look != plain {
                text.append(contentsOf: Array("\u{1b}[0m".utf8))
                look = plain
            }
            text.append(contentsOf: [13, 10])
        }
    }

    private mutating func show(_ cell: PackedCell, look: inout PackedAttributeKey) {
        guard cell.attributeKey != look else { return }
        look = cell.attributeKey
        let sequence = sequences[look] ?? Array(buffer.cellArena.attribute(for: cell).sgrSequence.utf8)
        sequences[look] = sequence
        text.append(contentsOf: sequence)
    }
}
#endif
