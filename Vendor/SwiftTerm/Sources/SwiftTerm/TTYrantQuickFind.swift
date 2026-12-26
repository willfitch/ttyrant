#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// TTYrant: this whole file. A find makes a string of each line it looks at,
// which takes seconds in a million lines. This rules most of them out by
// their cells alone.

/// Tells which lines cannot have a term in them. Only for plain ASCII, in the
/// term and in the line: any other line might, by some rule of Unicode.
struct TTYrantQuickFind {
    private var term = ""
    /// The term in lower case, or nil when lines can't be ruled out for it.
    private var needle: [UInt8]?
    private var text: [UInt8] = []

    /// Whether the line that starts at `row`, with the rows it wraps onto,
    /// may contain `term`, in upper or lower case.
    mutating func mayFind (_ term: String, inLineAt row: Int, of lines: CircularBufferLineList) -> Bool {
        if term != self.term {
            self.term = term
            let bytes = Array(term.utf8)
            needle = !bytes.isEmpty && bytes.allSatisfy { (0x20..<0x7f).contains($0) } ? bytes.map(Self.lowercased) : nil
        }
        guard let needle else { return true }
        text.removeAll(keepingCapacity: true)
        var next = row
        repeat {
            guard lines.withLine(next, { $0.ttyrantAppendASCII(to: &text) }) else { return true }
            next += 1
        } while next < lines.count && lines.withLine(next) { $0.isWrapped }
        return text.withUnsafeBufferPointer { text in
            guard let start = text.baseAddress else { return false }
            return memmem(start, text.count, needle, needle.count) != nil
        }
    }

    @inline(__always)
    static func lowercased (_ byte: UInt8) -> UInt8 {
        byte &- 0x41 < 26 ? byte | 0x20 : byte
    }
}
