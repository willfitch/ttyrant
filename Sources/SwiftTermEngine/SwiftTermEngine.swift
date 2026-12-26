import AppKit
import QuartzCore
import SwiftTerm
import TerminalEngine

/// `TerminalEngine` on top of SwiftTerm. This file is the only place in the
/// app that knows SwiftTerm exists.
@MainActor
public final class SwiftTermEngine: NSObject, TerminalEngine {
    public weak var delegate: (any TerminalEngineDelegate)?
    private let terminalView: SelectingTerminalView
    private let defaultCursorColor: NSColor
    private var cursor: TerminalCursor
    private var shellEvents: TerminalOscObservation?
    /// The shell's directory, as its last OSC 7 said, for telling a relative path from a web address.
    private var shellDirectory: String?

    public var view: NSView { terminalView }

    public init(cursor: TerminalCursor = TerminalCursor()) {
        self.cursor = cursor
        var options = TerminalOptions.default
        options.cursorStyle = Self.style(cursor)
        terminalView = SelectingTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), font: nil, options: options)
        terminalView.caretDrawsHollowBlock = cursor.shape == .box
        // Bold is drawn in the regular font until `setDrawsBoldText` says otherwise.
        terminalView.usesBoldFont = false
        defaultCursorColor = terminalView.caretColor
        super.init()
        terminalView.terminalDelegate = self
        // Bold changes the weight, when it is drawn at all, never the color.
        terminalView.useBrightColors = false
        // Links (URLs and paths) underline and open only with Command held,
        // which is SwiftTerm's default; said here because we rely on it. A
        // relative path is one in the shell's directory, not the app's.
        terminalView.linkHighlightMode = .hoverWithModifier
        terminalView.resolvesLinksAgainstShellDirectory = true
        terminalView.menuProvider = { [weak self] event in self?.menu(for: event) }
        // Find (cmd+F) uses SwiftTerm's own find bar; every match on screen is marked, not only the current one.
        terminalView.highlightsAllSearchMatches = true
        // SwiftTerm keeps OSC 133 marks for itself; this is a copy for the app.
        // It arrives on SwiftTerm's own queue, in the order it was parsed.
        shellEvents = terminalView.observeOscEvents(codes: [133]) { [weak self] osc in
            guard let event = ShellEvent(osc133: osc.payload) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.delegate?.terminalEngine(self, didReceive: event)
                }
            }
        }
    }

    public nonisolated func feed(_ bytes: ArraySlice<UInt8>) {
        terminalView.feed(byteArray: bytes)
    }

    public func viewDidAttach() {
        guard terminalView.window != nil else { return }
        let hadMetal = terminalView.isUsingMetalRenderer
        // Falls back to CoreGraphics drawing by itself when Metal is not available.
        try? terminalView.setUseMetal(true)
        keepStaleFramesUnscaled()
        // A new Metal view is empty until its first frame. Drawn now, a tab
        // that comes back does not show blank for an instant.
        if !hadMetal { terminalView.drawMetalFrameNow() }
    }

    /// Until the renderer draws at a new size, Core Animation shows the last
    /// frame stretched to fit, which makes the text balloon for an instant
    /// when a pane is resized. Pin that frame to the top left corner instead.
    private func keepStaleFramesUnscaled() {
        for subview in terminalView.subviews {
            guard let layer = subview.layer as? CAMetalLayer else { continue }
            // Gravity names are in the layer's own space, which may be flipped.
            layer.contentsGravity = layer.contentsAreFlipped() ? .bottomLeft : .topLeft
        }
    }

    public func clear() {
        // Home, erase the screen, erase the scrollback.
        terminalView.feed(text: "\u{1b}[H\u{1b}[2J\u{1b}[3J")
    }

    public func copySelection() {
        if terminalView.selectionActive {
            terminalView.copy(self)
        } else if terminalView.kittyKeyboardActive {
            // A program that tracks the mouse draws its own selection (Claude
            // does) and we have none. Copying ours would empty the pasteboard,
            // over what the program put there on mouse up; hand it the key
            // instead, as super+c in the kitty encoding, so it can copy.
            delegate?.terminalEngine(self, send: ArraySlice("\u{1b}[99;9u".utf8))
        }
    }
    public func paste() {
        terminalView.marksSelectionAsFound = false
        terminalView.paste(self)
    }

    public func paste(text: String) {
        guard !text.isEmpty else { return }
        terminalView.marksSelectionAsFound = false
        terminalView.pasteText(text)
    }
    public func type(_ event: NSEvent) {
        // With Command, SwiftTerm offers the key to the menu first: the
        // same menu item would run once for each pane.
        guard event.type == .keyDown, !event.modifierFlags.contains(.command) else { return }
        terminalView.typeFromElsewhere(event)
    }

    public func selectAll() {
        terminalView.marksSelectionAsFound = false
        terminalView.selectAll()
    }

    public func performFind(_ action: NSTextFinder.Action) {
        // SwiftTerm takes find actions as menu items carrying the action as their tag.
        terminalView.marksSelectionAsFound = false
        let item = NSMenuItem()
        item.tag = action.rawValue
        terminalView.performTextFinderAction(item)
    }

    public func scrollToPrompt(forward: Bool) -> Bool { terminalView.ttyrantScrollToPrompt(forward: forward) }

    /// The buffer row at the top of the view, for the tests.
    var topRow: Int { terminalView.ttyrantTopRow }

    public func transcript(maxLines: Int, beforePrompt: Bool) -> String? {
        terminalView.ttyrantTranscript(maxLines: maxLines, beforePrompt: beforePrompt)
    }

    public func historyReader() -> HistoryReader {
        let read = terminalView.ttyrantHistoryReader()
        return { place, beforePrompt, count in
            read(place?.value as? TTYrantHistoryPlace, beforePrompt, count).map {
                HistorySlice(
                    startsOver: $0.startsOver, settled: $0.settled, rows: $0.rows, rest: $0.rest, kept: $0.kept,
                    place: HistoryPlace($0.place))
            }
        }
    }

    public func setScrollback(_ lines: Int?) { terminalView.ttyrantSetScrollback(lines) }
    public var scrollbackCount: Int { terminalView.ttyrantScrollbackCount }

    /// How many rows are read under one hold of the terminal's lock: about
    /// 0.3 ms in a release build.
    private nonisolated static let rowsPerRead = 100

    public func lineReader() -> @Sendable () -> [TerminalLine] {
        let read = terminalView.ttyrantRowReader()
        return {
            var lines: [TerminalLine] = []
            // The rows of a line whose start has not been read yet, the last first.
            var tail: [String] = []
            var end: Int?
            while !Task.isCancelled, let part = read(end, Self.rowsPerRead) {
                for (index, row) in part.rows.enumerated().reversed() {
                    tail.append(row.text)
                    // The top row may go on a line whose start was trimmed off.
                    guard !row.isWrapped else { continue }
                    lines.append(TerminalLine(text: tail.reversed().joined(), row: part.first + index))
                    tail = []
                }
                end = part.first
            }
            if let end, !tail.isEmpty { lines.append(TerminalLine(text: tail.reversed().joined(), row: end)) }
            return lines
        }
    }

    public func reveal(_ range: Range<Int>, of line: TerminalLine) -> Bool {
        guard terminalView.ttyrantReveal(line: line.text, row: line.row, offset: range.lowerBound, length: range.count)
        else { return false }
        terminalView.marksSelectionAsFound = true
        return true
    }

    public func setFont(_ font: NSFont) {
        guard font != terminalView.font else { return }
        terminalView.font = font
    }

    public func setColors(
        foreground: NSColor, background: NSColor, cursor: NSColor?, selection: NSColor, selectedText: NSColor,
        palette: [NSColor]
    ) {
        terminalView.nativeForegroundColor = foreground
        terminalView.nativeBackgroundColor = background
        terminalView.caretColor = cursor ?? defaultCursorColor
        terminalView.ownSelectionColors = (background: selection, text: selectedText)
        let colors = palette.compactMap { $0.usingColorSpace(.sRGB) }.map { color in
            SwiftTerm.Color(
                red8: UInt16(color.redComponent * 255 + 0.5), green8: UInt16(color.greenComponent * 255 + 0.5),
                blue8: UInt16(color.blueComponent * 255 + 0.5))
        }
        if colors.count == 16 { terminalView.installColors(colors) }
    }

    public func setCursor(_ cursor: TerminalCursor) {
        // Only on a change, so a cursor a program picked is left alone.
        guard cursor != self.cursor else { return }
        self.cursor = cursor
        terminalView.setCursorStyle(Self.style(cursor))
        // Also what a program gets back when it resets the cursor.
        terminalView.setDefaultCursorStyle(Self.style(cursor))
        terminalView.caretDrawsHollowBlock = cursor.shape == .box
    }

    private static func style(_ cursor: TerminalCursor) -> CursorStyle {
        switch cursor.shape {
        // A box is a block to SwiftTerm, drawn as an outline.
        case .block, .box: cursor.blinks ? .blinkBlock : .steadyBlock
        case .bar: cursor.blinks ? .blinkBar : .steadyBar
        case .underline: cursor.blinks ? .blinkUnderline : .steadyUnderline
        }
    }

    public func setCopiesOnSelect(_ copies: Bool) {
        terminalView.copiesOnSelect = copies
    }

    /// What the view does when the mouse lets go, for the tests.
    func mouseSelectionEnded() { terminalView.copySelectionIfAsked() }

    public func setDrawsBoldText(_ drawsBold: Bool) {
        terminalView.usesBoldFont = drawsBold
    }

    public func setLinkResolver(_ resolver: (@MainActor (String, String?) -> String?)?) {
        terminalView.linkResolver = resolver
        terminalView.invalidateLocalLinkResolution()
    }

    public func openLink(_ url: URL) {
        let request = TerminalLinkRequest(link: url.absoluteString, params: [:], isExplicit: true)
        terminalView.requestOpenLinkWithCheckedURL(request, delegate: self)
    }

    public func text(of output: CommandOutput) -> String? { terminalView.ttyrantOutput(ofPrompt: output.promptRow) }

    /// The menu for a right-click. An address or the path of a file under
    /// the pointer is selected first, whole, unless the click is on a selection.
    func menu(for event: NSEvent) -> NSMenu? {
        guard let delegate else { return nil }
        var context = TerminalMenuContext()
        if let line = terminalView.ttyrantLine(at: event) {
            let found: (range: Range<Int>, address: DetectedAddress)?
            if let link = line.hyperlink {
                found = DetectedLink.address(ofHyperlink: link.target).map { (link.range, $0) }
            } else {
                found = DetectedLink.address(in: line.characters, at: line.index, isLocalFile: isInShellDirectory)
                    ?? DetectedLink.path(in: line.characters, at: line.index).flatMap { found in
                        terminalView.linkResolver?(found.path, shellDirectory)
                            .flatMap(DetectedAddress.init(existingPath:)).map { (found.range, $0) }
                    }
            }
            // With only a part of it selected, as `zsh` in `/bin/zsh`, the
            // menu is for that part.
            if let found, terminalView.ttyrantSelect(found.range, of: line) { context.address = found.address }
        }
        if terminalView.selectionActive { context.selection = terminalView.getSelection() }
        context.output = terminalView.ttyrantPromptWithOutput(at: event).map(CommandOutput.init)
        context.canCopy = terminalView.selectionActive || terminalView.kittyKeyboardActive
        return delegate.terminalEngine(self, menuFor: context)
    }

    /// Whether a relative path names something in the shell's directory.
    private func isInShellDirectory(_ path: String) -> Bool {
        guard let shellDirectory else { return false }
        return FileManager.default.fileExists(atPath: (shellDirectory as NSString).appendingPathComponent(path))
    }
}

extension SwiftTermEngine: TerminalViewDelegate {
    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        delegate?.terminalEngine(self, send: data)
    }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        delegate?.terminalEngine(self, didResizeTo: newCols, rows: newRows)
    }

    public func setTerminalTitle(source: TerminalView, title: String) {
        delegate?.terminalEngine(self, didChangeTitle: title)
    }

    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        shellDirectory = directory.map { URL(string: $0)?.isFileURL == true ? URL(string: $0)!.path : $0 }
        delegate?.terminalEngine(self, didChangeDirectory: directory)
    }

    /// A Command-click on a link, before SwiftTerm checks it. A web address
    /// written without a scheme, which SwiftTerm takes for a relative path,
    /// and a URL with a sentence's period after it, open as web pages; the
    /// rest go the default way, to `requestOpenLink(source:link:params:)`.
    public func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        if !request.isExplicit, let url = DetectedLink.webURL(request.link, isLocalFile: isInShellDirectory) {
            request.openDefault(url.absoluteString)
            return
        }
        source.requestOpenLinkWithCheckedURL(request, delegate: self)
    }

    public func notification(source: TerminalView, title: String, body: String) {
        delegate?.terminalEngine(self, didPostNotification: title, body: body)
    }

    public func bell(source: TerminalView) {
        delegate?.terminalEngineDidRingBell(self)
    }

    public func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// A Command-click on a link. SwiftTerm has checked it by now: `link` is
    /// an absolute URL, and a file is one that exists and is safe to open.
    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link) else { return }
        var isDirectory: ObjCBool = false
        if url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue, !NSWorkspace.shared.isFilePackage(atPath: url.path)
        {
            delegate?.terminalEngine(self, didRequestOpenDirectory: url.path)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    public func scrolled(source: TerminalView, position: Double) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    public func progressReport(source: TerminalView, report: Terminal.ProgressReport) {}
}

/// SwiftTerm's view, which can copy a selection the moment the mouse makes it.
final class SelectingTerminalView: TerminalView {
    var copiesOnSelect = false
    /// Finds the file a path in the output means, before SwiftTerm's own
    /// lookup in the shell's folder.
    var linkResolver: (@MainActor (String, String?) -> String?)?

    /// Whether the selection is what a search found: drawn as Find marks its
    /// matches, in place of the selection's own colors, until the next key or
    /// click. Being the selection, it follows scrolling and output by itself.
    var marksSelectionAsFound = false {
        didSet {
            guard marksSelectionAsFound != oldValue else { return }
            colorSelection()
        }
    }

    /// The selection's colors when it is not marked as found. Set while it
    /// is, they wait until the mark ends.
    lazy var ownSelectionColors = (background: selectedTextBackgroundColor, text: selectedTextForegroundColor) {
        didSet { colorSelection() }
    }

    private func colorSelection() {
        // Read before the first change: until they are set, these are the view's own.
        let own = ownSelectionColors
        selectedTextBackgroundColor = marksSelectionAsFound ? .findHighlightColor : own.background
        selectedTextForegroundColor = marksSelectionAsFound ? .black : own.text
    }

    /// How long the view is out of a window before its Metal renderer goes.
    /// Going back and forth between two tabs then builds nothing anew, and a
    /// pane that only moves within its window keeps its renderer.
    var metalReleaseDelay: Duration = .seconds(5)
    private var metalRelease: Task<Void, Never>?

    /// Out of its window, as in a tab that is not selected, the terminal draws
    /// nothing, but its Metal layer would keep up to three frame buffers of the
    /// view's size. `viewDidAttach` turns Metal on again.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        metalRelease?.cancel()
        metalRelease = nil
        guard window == nil, isUsingMetalRenderer else { return }
        metalRelease = Task { [weak self, metalReleaseDelay] in
            try? await Task.sleep(for: metalReleaseDelay)
            guard !Task.isCancelled, let self, self.window == nil else { return }
            // Fails only while a frame is still being drawn; the buffers then
            // stay until the next time the view is hidden.
            try? self.setUseMetal(false)
        }
    }

    /// Set while a key pressed elsewhere is typed here.
    private var typingFromElsewhere = false

    /// A key pressed while another view, such as a broadcast bar, has the
    /// keyboard: encoded here, by SwiftTerm's own key handling.
    func typeFromElsewhere(_ event: NSEvent) {
        typingFromElsewhere = true
        defer { typingFromElsewhere = false }
        keyDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        marksSelectionAsFound = false
        super.keyDown(with: event)
    }

    /// SwiftTerm hands text keys to AppKit, which turns them into
    /// `insertText` or a command through the input context of whatever has
    /// the keyboard: for a key from elsewhere, that is the other view's,
    /// and the text landed there, once for each pane. Such a key is turned
    /// into text or a command here instead, with no input method.
    override func interpretKeyEvents(_ eventArray: [NSEvent]) {
        guard typingFromElsewhere else { return super.interpretKeyEvents(eventArray) }
        for event in eventArray {
            if let command = Self.command(for: event) {
                doCommand(by: command)
            } else if let text = event.characters, !text.isEmpty {
                insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
    }

    /// The command AppKit's standard key bindings give a key, for the keys
    /// SwiftTerm leaves to them.
    static func command(for event: NSEvent) -> Selector? {
        switch Int(event.keyCode) {
        case 36, 76: #selector(NSResponder.insertNewline(_:))
        case 48: event.modifierFlags.contains(.shift)
            ? #selector(NSResponder.insertBacktab(_:)) : #selector(NSResponder.insertTab(_:))
        case 51: #selector(NSResponder.deleteBackward(_:))
        case 117: #selector(NSResponder.deleteForward(_:))
        case 53: #selector(NSResponder.cancelOperation(_:))
        case 123: #selector(NSResponder.moveLeft(_:))
        case 124: #selector(NSResponder.moveRight(_:))
        case 125: #selector(NSResponder.moveDown(_:))
        case 126: #selector(NSResponder.moveUp(_:))
        case 115: #selector(NSResponder.moveToBeginningOfLine(_:))
        case 119: #selector(NSResponder.moveToEndOfLine(_:))
        case 116: #selector(NSResponder.scrollPageUp(_:))
        case 121: #selector(NSResponder.scrollPageDown(_:))
        default: nil
        }
    }

    override func resolveLocalLink(_ link: String, shellDirectory: URL?) -> TerminalLocalLinkResolution {
        guard let path = linkResolver?(link, shellDirectory?.path) else { return .useDefault }
        return .file(URL(fileURLWithPath: path))
    }

    /// A click takes the keyboard. The click lands on SwiftTerm's drawing layer,
    /// which cannot hold the keyboard, so the window does not move it here by
    /// itself, and SwiftTerm does not ask for it: without this, a terminal that
    /// lost the keyboard to a panel or a text field never got it back.
    override func mouseDown(with event: NSEvent) {
        marksSelectionAsFound = false
        takeKeyboard()
        // Control-click is the Mac's other right-click.
        if event.modifierFlags.contains(.control), showsMenu(for: event) { return }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        marksSelectionAsFound = false
        takeKeyboard()
        if !showsMenu(for: event) { super.rightMouseDown(with: event) }
    }

    /// The menu for a right-click, and how it is put up; a test replaces the latter.
    var menuProvider: ((NSEvent) -> NSMenu?)?
    lazy var presentMenu: (NSMenu, NSEvent) -> Void = { [unowned self] menu, event in
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// Shows the menu, also over a program that tracks the mouse (Claude
    /// does). With Option held such a program gets the click instead.
    private func showsMenu(for event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.option), ttyrantReportsClicks { return false }
        guard let menu = menuProvider?(event) else { return false }
        presentMenu(menu, event)
        return true
    }

    override func otherMouseDown(with event: NSEvent) {
        marksSelectionAsFound = false
        super.otherMouseDown(with: event)
    }

    /// Leaves the keyboard alone when it is already here, or in a view of the
    /// terminal's own, such as its find bar.
    private func takeKeyboard() {
        guard let window else { return }
        if let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) { return }
        window.makeFirstResponder(self)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        copySelectionIfAsked()
    }

    /// Copies what is selected, when the setting is on. Nothing selected
    /// leaves the clipboard alone: a plain click must not empty it, and a
    /// program that tracks the mouse (Claude does) has no selection of ours.
    func copySelectionIfAsked() {
        guard copiesOnSelect, selectionActive else { return }
        copy(self)
    }
}
