import AppKit

/// The terminal emulator as the rest of the app sees it: a view that draws
/// what a program writes and reports what the user types. The app never
/// imports a concrete emulator; it talks to this protocol.
@MainActor
public protocol TerminalEngine: AnyObject, Sendable {
    var view: NSView { get }
    var delegate: (any TerminalEngineDelegate)? { get set }

    /// Bytes the program wrote to the terminal. Callable from any thread, so
    /// a flood of output is parsed without holding up the main one.
    nonisolated func feed(_ bytes: ArraySlice<UInt8>)
    /// Call each time `view` has been put into a window.
    func viewDidAttach()
    /// Erase the screen and the scrollback.
    func clear()
    func copySelection()
    func paste()
    /// Hands text to the program as a paste, marked as one when the
    /// program has asked for pastes to be marked.
    func paste(text: String)
    /// A key pressed somewhere else, such as a broadcast bar, for the
    /// program as if pressed here: encoded the way this terminal's modes
    /// say (application cursor keys, the kitty protocol), while the
    /// keyboard stays where it is. Keys with Command are not taken.
    func type(_ event: NSEvent)
    func selectAll()
    /// Find in the scrollback: show or hide the find bar, step through matches, or
    /// search for the selection. Called directly, not through the responder chain,
    /// because the find bar's own text field would take the action for itself.
    func performFind(_ action: NSTextFinder.Action)
    /// Scrolls the prompt before (or after) the top of the view to the top,
    /// by the marks shell integration leaves. False when there is none that way.
    func scrollToPrompt(forward: Bool) -> Bool
    func setFont(_ font: NSFont)
    /// `palette` is the 16 ANSI colors. A nil cursor means the engine's own default.
    /// `selection` goes behind selected text, which is drawn in `selectedText`.
    func setColors(
        foreground: NSColor, background: NSColor, cursor: NSColor?, selection: NSColor, selectedText: NSColor,
        palette: [NSColor])
    /// The cursor a program gets unless it asks for its own.
    func setCursor(_ cursor: TerminalCursor)
    /// Whether text a program marks as bold is drawn in a heavier font.
    func setDrawsBoldText(_ drawsBold: Bool)
    /// Whether a selection made with the mouse is copied as soon as it is made.
    func setCopiesOnSelect(_ copies: Bool)
    /// The main screen's last `maxLines` lines, with their colors, as output
    /// that draws them again when fed back. It ends above the cursor, or
    /// above a prompt that waits for a command; with `beforePrompt` above the
    /// last prompt, whatever came after it. Nil when there is nothing.
    func transcript(maxLines: Int, beforePrompt: Bool) -> String?
    /// Reads the same bit by bit, to save it while the terminal works. For
    /// any thread: it holds output up only for a moment at a time, and it
    /// does not keep the engine.
    func historyReader() -> HistoryReader
    /// How many lines are kept above the screen, nil for all of them. Fewer
    /// than there are drops the oldest.
    func setScrollback(_ lines: Int?)
    /// How many lines there are above the screen now.
    var scrollbackCount: Int { get }
    /// Reads the text of the screen and the scrollback, the newest line
    /// first, without touching the selection. For any thread: it holds
    /// output and typing up only for a moment at a time, and it does not
    /// keep the engine. It stops early when its task is canceled.
    func lineReader() -> @Sendable () -> [TerminalLine]
    /// Selects characters of a line that was read, scrolls to them and marks
    /// them until the next key or click. False when the line is gone.
    func reveal(_ range: Range<Int>, of line: TerminalLine) -> Bool
    /// Finds the file a Command-clicked path means, given the path and the
    /// shell's folder: an absolute path, or nil for the engine's own rules.
    func setLinkResolver(_ resolver: (@MainActor (String, String?) -> String?)?)
    /// Opens a web address or a file from the output, as a Command-click does and with its checks.
    func openLink(_ url: URL)
    /// What a command printed, or nil when it is gone from the scrollback.
    func text(of output: CommandOutput) -> String?
}

/// The output of one command, by the marks shell integration leaves.
public struct CommandOutput: Equatable, Sendable {
    /// Its prompt's row, counted as `TerminalLine.row` is.
    public var promptRow: Int

    public init(promptRow: Int) { self.promptRow = promptRow }
}

/// What a right-click in a terminal was on.
public struct TerminalMenuContext: Equatable, Sendable {
    /// The address under the pointer, which is now selected.
    public var address: DetectedAddress?
    public var selection: String?
    /// Whether there is something to copy: a selection, or a program that
    /// makes its own and is handed the key.
    public var canCopy: Bool
    /// What the command under the pointer printed; at a prompt with nothing
    /// run yet, what the last command did.
    public var output: CommandOutput?

    public init(
        address: DetectedAddress? = nil, selection: String? = nil, canCopy: Bool = false, output: CommandOutput? = nil
    ) {
        self.address = address
        self.selection = selection
        self.canCopy = canCopy
        self.output = output
    }
}

/// A line of a terminal's text, whole even where the terminal wrapped it.
public struct TerminalLine: Equatable, Sendable {
    public var text: String
    /// Where it begins, counted from the first line the terminal ever had,
    /// so output that comes later does not change it.
    public var row: Int

    public init(text: String, row: Int) {
        self.text = text
        self.row = row
    }
}

public struct TerminalCursor: Equatable, Sendable {
    public enum Shape: Sendable {
        case block
        /// The outline of a block.
        case box
        case bar
        case underline
    }

    public var shape: Shape
    public var blinks: Bool

    public init(shape: Shape = .block, blinks: Bool = true) {
        self.shape = shape
        self.blinks = blinks
    }
}

@MainActor
public protocol TerminalEngineDelegate: AnyObject {
    /// Bytes to send to the program: keystrokes, pastes and terminal replies.
    func terminalEngine(_ engine: any TerminalEngine, send bytes: ArraySlice<UInt8>)
    func terminalEngine(_ engine: any TerminalEngine, didResizeTo columns: Int, rows: Int)
    func terminalEngine(_ engine: any TerminalEngine, didChangeTitle title: String)
    /// The directory the shell reported with OSC 7, or nil when it was cleared.
    func terminalEngine(_ engine: any TerminalEngine, didChangeDirectory directory: String?)
    /// A notification the program posted with OSC 9 or OSC 777.
    func terminalEngine(_ engine: any TerminalEngine, didPostNotification title: String, body: String)
    /// The shell reported a prompt or a command with OSC 133.
    func terminalEngine(_ engine: any TerminalEngine, didReceive event: ShellEvent)
    func terminalEngineDidRingBell(_ engine: any TerminalEngine)
    /// The user Command-clicked a directory in the output.
    func terminalEngine(_ engine: any TerminalEngine, didRequestOpenDirectory path: String)
    /// The user right-clicked: the menu to show, or nil for none.
    func terminalEngine(_ engine: any TerminalEngine, menuFor context: TerminalMenuContext) -> NSMenu?
}

extension TerminalEngine {
    public func transcript(maxLines: Int) -> String? { transcript(maxLines: maxLines, beforePrompt: false) }
}
