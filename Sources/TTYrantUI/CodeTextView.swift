import AppKit
import TTYrantKit

/// An editor of code, in any language: its setup, its look, its own undo
/// history, and what the keys do, such as Return, Shift-Tab, and moving and
/// deleting by the line and the word. `CodeEditorKeysTests` holds every
/// language to the same.
final class CodeTextView: NSTextView {
    private(set) lazy var coloring = CodeColoring(self)
    /// What was selected before the move to the start of a line being made.
    private var movingToLineStart: NSRange?

    // MARK: Setting up

    private(set) var lineNumbers: LineNumbers?

    /// Makes it a plain editor of code that scrolls in `scroll`. One only to
    /// read has no line numbers.
    func fill(_ scroll: NSScrollView, isToRead: Bool = false) {
        isRichText = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        smartInsertDeleteEnabled = false
        textContainerInset = NSSize(width: 6, height: 4)
        scrollSideways(in: scroll)
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        lineNumbers = isToRead ? nil : LineNumbers(for: self, in: scroll)
    }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(filling(size))
        if frame.size != old { problems.layoutChanged() }
    }

    // MARK: The look

    struct Look: Equatable {
        var font: NSFont
        var text: NSColor
        var colors: EditorColors
    }

    /// The font and the colors of the text. Without it the text stays plain.
    var look: Look? {
        didSet {
            guard let look, look != oldValue else { return }
            closeCompletions()
            coloring.setBase([.font: look.font, .foregroundColor: look.text])
            coloring.colors = look.colors
            highlight()
            placeholderMayHaveChanged()
            problems.layoutChanged()
        }
    }

    /// The theme's font and colors, for it and what it scrolls in.
    func apply(_ appearance: Appearance) {
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        look = Look(font: appearance.font, text: text, colors: EditorColors(appearance))
        backgroundColor = appearance.backgroundColor
        insertionPointColor = NSColor(hex: appearance.cursorHex ?? appearance.textHex) ?? text
        enclosingScrollView?.backgroundColor = appearance.backgroundColor
        if let lineNumbers { standOut(from: appearance.backgroundColor, text: text, numbers: lineNumbers) }
    }

    // MARK: The language

    /// How the text is read, and what completes it. Without one the text is
    /// plain. Setting one reads the text again.
    var language: EditorLanguage? {
        didSet {
            closeCompletions()
            coloring.document.syntax = language?.syntax
            highlight()
            updateHint()
        }
    }

    /// Shown while there is no text. It is a view of its own: a text view that
    /// draws for itself gets AppKit's older text system, where undoing and
    /// moving by line differ.
    var placeholder: String? {
        didSet {
            guard placeholder != oldValue else { return }
            placeholderLabel.stringValue = placeholder ?? ""
            if placeholderLabel.superview == nil { addSubview(placeholderLabel) }
            setAccessibilityPlaceholderValue(placeholder)
            placeholderMayHaveChanged()
        }
    }
    private let placeholderLabel = PlaceholderLabel(labelWithString: "")

    /// Shows it, or hides it, once there is no text, or some.
    private func placeholderMayHaveChanged() {
        placeholderLabel.isHidden = placeholder == nil || !string.isEmpty
        guard !placeholderLabel.isHidden else { return }
        placeholderLabel.font = look?.font ?? font
        placeholderLabel.textColor = (look?.text ?? .textColor).withAlphaComponent(0.4)
        placeholderLabel.sizeToFit()
        // A label's text starts 2 points in.
        placeholderLabel.setFrameOrigin(NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0) - 2, y: textContainerInset.height))
    }

    // MARK: The text

    /// The text is another, by typing or by undoing.
    var onEdit: (() -> Void)?
    override var string: String { didSet { highlight() } }
    /// The version of the text that was last told of.
    private var told = 0
    /// Between a change being allowed and made, when the cursor moves with it.
    private(set) var isEditing = false

    override func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
        isEditing = super.shouldChangeText(in: range, replacementString: replacementString)
        if isEditing, let replacementString { moveFilledIn(range, by: replacementString.utf16.count - range.length) }
        return isEditing
    }

    override func didChangeText() {
        super.didChangeText()
        isEditing = false
        told = coloring.document.version
        highlight()
        onEdit?()
        if !keepsListClosed { updateCompletions(after: .edit) }
        // After typing it follows the list, which it keeps clear of.
        if !isInserting { updateHint() }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String
        if text == ")", replacementRange.location == NSNotFound, stepOverFilledIn() { return }
        typed = text?.count == 1 ? text?.first : nil
        isInserting = true
        super.insertText(string, replacementRange: replacementRange)
        isInserting = false
        typed = nil
        // The change may have scrolled.
        keepByItsWord(completions)
        updateHint()
    }

    /// Colors what changed, and takes off what marked the text as it was.
    private func highlight() {
        problems.textChanged()
        clearFlash()
        coloring.update()
        lineNumbers?.textChanged()
        placeholderMayHaveChanged()
    }

    /// Makes the text another, as one edit to undo, of no more than differs.
    func rewrite(as new: String) {
        let (old, new) = (Array(string.unicodeScalars), Array(new.unicodeScalars))
        guard old != new else { return }
        let most = min(old.count, new.count)
        var (start, end) = (0, 0)
        while start < most, old[start] == new[start] { start += 1 }
        while end < most - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        func text(_ scalars: ArraySlice<UnicodeScalar>) -> String {
            var text = String.UnicodeScalarView()
            text.append(contentsOf: scalars)
            return String(text)
        }
        let range = NSRange(location: text(old[..<start]).utf16.count, length: text(old[start..<(old.count - end)]).utf16.count)
        let replacement = text(new[start..<(new.count - end)])
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
    }

    // MARK: Undo

    // An editor's own history: undoing here is not to undo what was typed in
    // another editor of the window, or in a field beside it.
    private lazy var ownUndoManager: UndoManager = {
        let manager = UndoManager()
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undidOrRedid), name: name, object: manager)
        }
        return manager
    }()
    override var undoManager: UndoManager? { ownUndoManager }
    /// The Edit menu's. The window has these too, but undoes only what is in
    /// its own manager.
    @objc func undo(_ sender: Any?) { undoManager?.undo() }
    @objc func redo(_ sender: Any?) { undoManager?.redo() }

    /// Undo and redo can change the text without saying so.
    @objc private func undidOrRedid(_ notification: Notification) {
        if coloring.document.version != told { didChangeText() }
    }

    /// The line that `location` is in, without its line break.
    func lineOfText(at location: Int) -> NSRange {
        var start = 0
        var end = 0
        (string as NSString).getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: location, length: 0))
        return NSRange(location: start, length: end - start)
    }

    // MARK: The list of completions

    private(set) lazy var completions: CompletionPopup = {
        let popup = CompletionPopup()
        popup.onAccept = { [weak self] in self?.acceptCompletion() }
        return popup
    }()
    /// While text goes in, which scrolls to the cursor after the change is made.
    private var isInserting = false
    /// The one character being typed.
    private var typed: Character?
    /// During a change that is not to open the list, such as writing a completion.
    private var keepsListClosed = false
    /// Where the word starts whose completions were sent away: they stay
    /// away until another is typed.
    private var dismissed: Int?
    /// The list was asked for, which it stays for as long as it is open.
    private var isAsked = false
    /// How a list is come to: by a change to the text, or by a key that asks.
    private enum Asking { case edit, key, tab }
    /// Counts what was asked, for an answer that comes late.
    private var requests = 0
    /// The key that asked, while the first answer to it is still to come.
    private var awaited: Asking?
    /// Whether the last request listed or wrote something.
    private var wasOffered = false

    func closeCompletions() {
        isAsked = false
        completions.close()
    }

    private func dismissCompletions() {
        dismissed = completions.completion?.range.location
        closeCompletions()
    }

    /// Option-Escape or F5: the list, even with nothing typed.
    override func complete(_ sender: Any?) {
        ask(.key)
        updateHint()
    }

    private func ask(_ asking: Asking) {
        dismissed = nil
        isAsked = true
        updateCompletions(after: asking)
    }

    /// Asks the language what fits at the cursor now, and shows that.
    private func updateCompletions(after asking: Asking) {
        let cursor = selectedRange()
        requests += 1
        awaited = nil
        wasOffered = false
        guard isEditable, let completer = language?.completer, window?.firstResponder === self, !hasMarkedText(), cursor.length == 0
        else {
            closeCompletions()
            return nothingToComplete(asking)
        }
        let request = CodeRequest(
            text: string, cursor: cursor.location, version: coloring.document.version, typed: asking == .edit ? typed : nil,
            asks: asking != .edit, isAsked: isAsked, isListOpen: completions.isOpen)
        let number = requests
        let answer = completer.complete(request) { [weak self] answer in
            // It may have taken a while.
            guard let self, number == requests, request.version == coloring.document.version,
                selectedRange() == NSRange(location: request.cursor, length: 0), window?.firstResponder === self
            else { return }
            takeLater(answer, to: request)
        }
        if case .pending = answer { awaited = asking }
        take(answer, to: request, asking: asking)
    }

    /// The first answer to come after a wait stands for the key that asked.
    /// Any other is news of the same: the list as it is stays once a row in
    /// it was chosen or it was sent away, and nothing is written by itself.
    private func takeLater(_ answer: CodeAnswer, to request: CodeRequest) {
        if let asking = awaited {
            awaited = nil
            return take(answer, to: request, asking: asking)
        }
        guard completions.isOpen ? completions.selected == completions.completion?.items.first : !wasOffered else { return }
        var request = request
        (request.asks, request.isAsked) = (false, false)
        take(answer, to: request, asking: .edit)
        if isHintOpen { updateHint() }
    }

    private func take(_ answer: CodeAnswer, to request: CodeRequest, asking: Asking) {
        switch answer {
        case .pending: break
        case .unchanged: nothingToComplete(asking)
        case .notHere:
            // Another word: its list may open.
            dismissed = nil
            closeCompletions()
            nothingToComplete(asking)
        case .nothing:
            closeCompletions()
            if asking != .edit { NSSound.beep() }
        case .found(let found):
            guard let first = found.items.first else { return take(.nothing, to: request, asking: asking) }
            guard let look, let window, request.isAsked || found.range.location != dismissed else { return closeCompletions() }
            dismissed = nil
            wasOffered = true
            if asking != .edit, language?.fillsInOnlyOne == true, found.items.count == 1 {
                closeCompletions()
                if !found.isWritten(first) { write(first, in: found.range) }
                return
            }
            completions.show(
                found, at: firstRect(forCharacterRange: NSRange(location: found.range.location, length: 0), actualRange: nil),
                of: window, font: look.font, background: backgroundColor, colors: look.colors)
        }
    }

    /// A key asked where there is nothing to complete: it does what it does
    /// anywhere else.
    private func nothingToComplete(_ asking: Asking) {
        switch asking {
        case .edit: break
        case .key: NSSound.beep()
        case .tab: super.doCommand(by: #selector(insertTab(_:)))
        }
    }

    private func acceptCompletion() {
        guard let completion = completions.completion, let item = completions.selected else { return }
        closeCompletions()
        if !completion.isWritten(item) { write(item, in: completion.range) }
    }

    /// Writes a completion in place of what was typed of it.
    private func write(_ item: CodeCompletions.Item, in range: NSRange) {
        closeCompletions()
        guard NSMaxRange(range) <= (string as NSString).length else { return }
        // Undone by itself, leaving what was typed.
        breakUndoCoalescing()
        keepsListClosed = !item.continues
        insertText(item.text, replacementRange: range)
        keepsListClosed = false
        if item.caretFromEnd > 0 {
            // The cursor goes inside the parentheses that were written.
            let close = selectedRange().location - item.caretFromEnd
            filledIn.append((close - 1, close, false))
            setSelectedRange(NSRange(location: close, length: 0))
        }
        breakUndoCoalescing()
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        // Command-Period is not for what is showing.
        case #selector(cancelOperation(_:))
        where !completions.isOpen && parameterHint.isOpen && NSApp?.currentEvent?.modifierFlags.contains(.command) != true:
            dismissedHint = parameterHint.hint?.open
            parameterHint.close()
        case #selector(moveUp(_:)) where completions.isOpen: completions.move(by: -1)
        case #selector(moveDown(_:)) where completions.isOpen: completions.move(by: 1)
        case #selector(cancelOperation(_:)) where completions.isOpen: dismissCompletions()
        case #selector(insertTab(_:)) where completions.isOpen: acceptCompletion()
        case #selector(insertTab(_:)) where language?.tabAsks == true: ask(.tab)
        case #selector(insertNewline(_:)) where completions.isOpen:
            // With the word written out already, Return is a new line, as
            // it always is where the language says so.
            if language?.returnAccepts == true, let item = completions.selected, completions.completion?.isWritten(item) == false {
                acceptCompletion()
            } else {
                closeCompletions()
                super.doCommand(by: selector)
            }
        default: super.doCommand(by: selector)
        }
    }

    override func becomeFirstResponder() -> Bool {
        language?.completer?.prepare()
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        closeCompletions()
        closeHint()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        closeCompletions()
        closeHint()
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSView.boundsDidChangeNotification] {
            center.removeObserver(self, name: name, object: nil)
        }
        guard let newWindow else { return }
        center.addObserver(self, selector: #selector(windowLeft), name: NSWindow.didResignKeyNotification, object: newWindow)
        center.addObserver(self, selector: #selector(viewMovedAway), name: NSWindow.didResizeNotification, object: newWindow)
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(viewMovedAway), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    /// The list would no longer be by its word. Typing scrolls too, and then
    /// shows it again where the word is.
    @objc private func viewMovedAway() {
        guard !isEditing, !isInserting else { return }
        closeCompletions()
        // It follows its line instead.
        if isHintOpen { updateHint() }
    }

    @objc private func windowLeft() {
        closeCompletions()
        closeHint()
    }

    // MARK: The hint of what a call takes

    let parameterHint = ParameterHintPopup()
    /// Where the call opens whose hint was sent away: it stays away until the
    /// cursor has left the call.
    private var dismissedHint: Int?

    /// Shows what the call at the cursor takes, or nothing outside of one.
    func updateHint() {
        let cursor = selectedRange()
        guard let hinter = language?.hinter, let look, let window, window.firstResponder === self, !hasMarkedText(),
            cursor.length == 0, let hint = hinter.hint(at: cursor.location, in: string)
        else {
            dismissedHint = nil
            return parameterHint.close()
        }
        guard hint.open != dismissedHint else { return parameterHint.close() }
        dismissedHint = nil
        let editor = window.convertToScreen(convert(visibleRect, to: nil))
        func isInView(_ rect: NSRect) -> Bool {
            rect.midY > editor.minY && rect.midY < editor.maxY && rect.minX >= editor.minX - 1 && rect.minX <= editor.maxX + 1
        }
        let caret = caretRect(cursor.location)
        let place: ParameterHintPopup.Place
        let line = lineOfText(at: cursor.location)
        if hint.open >= line.location {
            // By the parenthesis, or the cursor when that has scrolled away.
            guard let anchor = [caretRect(hint.open), caret].first(where: isInView) else { return parameterHint.close() }
            place = .above(anchor)
        } else {
            guard isInView(caret) else { return parameterHint.close() }
            place = .beside(.init(start: line.location, cursor: caret, end: endOfText(around: line), editor: editor))
        }
        parameterHint.show(
            hint, at: place, avoiding: completions.frame, of: window, font: look.font, background: backgroundColor,
            colors: look.colors)
    }

    /// Where the cursor would be, on the screen.
    private func caretRect(_ location: Int) -> NSRect {
        firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)
    }

    /// How far right the text goes in a line and the ones directly above and
    /// below, on the screen. A line that wraps fills the editor in all of its
    /// rows but the last, and only the line above has its last one here.
    private func endOfText(around line: NSRange) -> CGFloat {
        func end(_ line: NSRange) -> CGFloat {
            let end = caretRect(NSMaxRange(line))
            return abs(end.midY - caretRect(line.location).midY) < end.height / 2 ? end.maxX : .infinity
        }
        var farthest = end(line)
        if line.location > 0 {
            farthest = max(farthest, caretRect(NSMaxRange(lineOfText(at: line.location - 1))).maxX)
        }
        var next = 0
        (string as NSString).getLineStart(nil, end: &next, contentsEnd: nil, for: line)
        if next > NSMaxRange(line) { farthest = max(farthest, end(lineOfText(at: next))) }
        return farthest
    }

    func closeHint() { parameterHint.close() }
    private var isHintOpen: Bool { parameterHint.isOpen }

    // MARK: Parentheses that a completion wrote

    /// Typing the closing one steps over it, once, as the user was not the
    /// one to write it, and deleting the opening one takes it along.
    private var filledIn: [(open: Int, close: Int, isPassed: Bool)] = []

    /// Keeps them where they are in the text through a change to it, and
    /// forgets those the change takes away.
    private func moveFilledIn(_ range: NSRange, by change: Int) {
        filledIn = filledIn.compactMap { pair in
            func moved(_ at: Int) -> Int? {
                NSMaxRange(range) <= at ? at + change : range.location > at ? at : nil
            }
            guard let open = moved(pair.open), let close = moved(pair.close) else { return nil }
            return (open, close, pair.isPassed)
        }
    }

    /// Moves past a closing parenthesis that was filled in, when that is the
    /// one being typed.
    private func stepOverFilledIn() -> Bool {
        let cursor = selectedRange()
        let text = string as NSString
        guard let closes = language?.closesWhatIsAround, cursor.length == 0, !hasMarkedText(), cursor.location < text.length,
            text.character(at: cursor.location) == 41,
            let index = filledIn.firstIndex(where: { $0.close == cursor.location && !$0.isPassed })
        else { return false }
        let start = filledIn[index].open + 1
        let inside = text.substring(with: NSRange(location: start, length: cursor.location - start))
        guard closes(inside) else { return false }
        filledIn[index].isPassed = true
        setSelectedRange(NSRange(location: cursor.location + 1, length: 0))
        return true
    }

    // MARK: Running

    /// Command-Return, for an editor whose text can be run from it.
    var onRun: (() -> Void)?
    /// Escape and Command-Period, with nothing showing to send away.
    var onCancel: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if let onRun, window?.firstResponder === self, modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            closeCompletions()
            closeHint()
            onRun()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    // MARK: Marking

    /// What is wrong in the text, from whoever reports it.
    private(set) lazy var problems = CodeProblems(self)
    /// It goes up with every change to the text. A problem says which one it was found in.
    var version: Int { coloring.document.version }

    /// What `source` finds wrong with the text now, in place of what it
    /// found before: nothing takes its marks off. Those of other sources
    /// stay. All of them go when the text changes, and one for a text that
    /// has changed already is not marked at all. The cursor and the
    /// selection stay where they are.
    func setProblems(_ found: [CodeProblem], from source: String) {
        problems.set(found, from: source)
    }

    /// Takes the flash off again; kept for tests to wait on.
    private(set) var flashing: Task<Void, Never>?

    /// Lights up what runs for half a second, or until the text changes.
    func flash(_ range: NSRange) {
        clearFlash()
        guard let layoutManager, NSMaxRange(range) <= string.utf16.count, range.length > 0 else { return }
        layoutManager.addTemporaryAttribute(
            .backgroundColor, value: NSColor.part(.accent).withAlphaComponent(0.35), forCharacterRange: range)
        flashing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.clearFlash() }
        }
    }

    private func clearFlash() {
        guard flashing != nil else { return }
        flashing?.cancel()
        flashing = nil
        layoutManager?.removeTemporaryAttribute(
            .backgroundColor, forCharacterRange: NSRange(location: 0, length: string.utf16.count))
    }

    // MARK: Indentation

    /// Return starts the new line with the spaces and tabs of this one, up to
    /// the cursor when that is among them.
    override func insertNewline(_ sender: Any?) {
        dismissed = nil
        let cursor = selectedRange().location
        let text = string as NSString
        guard cursor <= text.length, !hasMarkedText() else { return super.insertNewline(sender) }
        var end = text.lineRange(for: NSRange(location: cursor, length: 0)).location
        let start = end
        while end < cursor, [32, 9].contains(text.character(at: end)) { end += 1 }
        guard end > start else { return super.insertNewline(sender) }
        // One change, undone by itself.
        breakUndoCoalescing()
        insertText("\n" + text.substring(with: NSRange(location: start, length: end - start)), replacementRange: selectedRange())
        breakUndoCoalescing()
    }

    /// The spaces that count as one indent, where no tab says so.
    private static let indentWidth = 4

    /// Shift-Tab takes one indent off the cursor's line, or off each line
    /// with something selected.
    override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        let text = string as NSString
        let selected = selectedRange()
        var ranges: [NSRange] = []
        var line = text.lineRange(for: NSRange(location: selected.location, length: 0))
        while true {
            let length = Self.firstIndent(of: line, in: text)
            if length > 0 { ranges.append(NSRange(location: line.location, length: length)) }
            let next = NSMaxRange(line)
            guard next < NSMaxRange(selected), next > line.location else { break }
            line = text.lineRange(for: NSRange(location: next, length: 0))
        }
        guard !ranges.isEmpty else { return }
        closeCompletions()
        // It is not to open the list.
        keepsListClosed = true
        defer { keepsListClosed = false }
        // One change, undone by itself.
        breakUndoCoalescing()
        guard remove(ranges) else { return }
        func moved(_ at: Int) -> Int {
            at - ranges.reduce(0) { $0 + max(0, min(at, NSMaxRange($1)) - $1.location) }
        }
        let start = moved(selected.location)
        setSelectedRange(NSRange(location: start, length: moved(NSMaxRange(selected)) - start))
        didChangeText()
        breakUndoCoalescing()
    }

    /// How long the first indent of a line is: a tab with the few spaces
    /// before it, or as many spaces as one takes, or those there are.
    private static func firstIndent(of line: NSRange, in text: NSString) -> Int {
        var length = 0
        while length < min(line.length, indentWidth) {
            switch text.character(at: line.location + length) {
            case 9: return length + 1
            case 32: length += 1
            default: return length
            }
        }
        return length
    }

    // MARK: Moving to the start of a line

    // Command-Left is one of these, and the Edit menu's item the other.
    override func moveToLeftEndOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLine(sender) }
    }

    override func moveToBeginningOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLine(sender) }
    }

    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLineAndModifySelection(sender) }
    }

    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLineAndModifySelection(sender) }
    }

    /// Stops at the first character after the indentation, or at the start of
    /// the line when it is there already. `move` goes to the start of the row,
    /// which is where it stays in the later rows of a line that wraps.
    private func moveToLineStart(_ move: () -> Void) {
        movingToLineStart = selectedRange()
        defer { movingToLineStart = nil }
        move()
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(stoppingAtText(ranges), affinity: affinity, stillSelecting: stillSelectingFlag)
        // The cursor went elsewhere.
        guard !isEditing else { return }
        closeCompletions()
        if !stillSelectingFlag { updateHint() }
    }

    /// Where a move to the start of a line goes instead. It is changed on its
    /// way, as a selection set after it would forget which end was moving.
    private func stoppingAtText(_ ranges: [NSValue]) -> [NSValue] {
        guard let old = movingToLineStart, ranges.count == 1, var new = ranges.first?.rangeValue, !hasMarkedText()
        else { return ranges }
        // From an empty last line, AppKit goes to the start of the one above.
        let line = lineOfText(at: old.location).location
        if new.location < line { new = NSRange(location: line, length: max(0, NSMaxRange(new) - line)) }
        guard let text = textStart(ofLineAt: new.location), old.location != text else { return [NSValue(range: new)] }
        if new.length == 0 { return [NSValue(range: NSRange(location: text, length: 0))] }
        // A selection made from inside the indentation has no text to stop at.
        guard NSMaxRange(new) > text else { return [NSValue(range: new)] }
        return [NSValue(range: NSRange(location: text, length: NSMaxRange(new) - text))]
    }

    /// Where the text begins in the line that starts at `start`. Nil when no
    /// line does, or it has no indentation, or nothing else.
    private func textStart(ofLineAt start: Int) -> Int? {
        let line = lineOfText(at: start)
        guard line.location == start else { return nil }
        let text = string as NSString
        var at = start
        while at < NSMaxRange(line), [32, 9].contains(text.character(at: at)) { at += 1 }
        return at > start && at < NSMaxRange(line) ? at : nil
    }

    // MARK: Deleting

    /// Takes out `ranges`, in order, as one change that is still to be told of
    /// with `didChangeText`. False when the text may not change.
    func remove(_ ranges: [NSRange]) -> Bool {
        // The parentheses move here for every range, and not while asking whether the text may change.
        let pairs = filledIn
        guard shouldChangeText(inRanges: ranges.map { NSValue(range: $0) }, replacementStrings: ranges.map { _ in "" })
        else { return false }
        textStorage?.beginEditing()
        for range in ranges.reversed() { textStorage?.replaceCharacters(in: range, with: "") }
        textStorage?.endEditing()
        filledIn = pairs
        for range in ranges.reversed() { moveFilledIn(range, by: -range.length) }
        return true
    }

    override func deleteBackward(_ sender: Any?) {
        let selected = selectedRange()
        let range = selected.length > 0 ? selected : NSRange(location: selected.location - 1, length: 1)
        if !deleteWithClosing(range) { super.deleteBackward(sender) }
    }

    override func deleteForward(_ sender: Any?) {
        let selected = selectedRange()
        let range = selected.length > 0 ? selected : NSRange(location: selected.location, length: 1)
        if !deleteWithClosing(range) { super.deleteForward(sender) }
    }

    /// Deletes an opening parenthesis with its closing one, when that was
    /// filled in or nothing is between them. False when `range` is no such
    /// parenthesis, with nothing done.
    private func deleteWithClosing(_ range: NSRange) -> Bool {
        let text = string as NSString
        guard language?.closesWhatIsAround != nil, range.length == 1, range.location >= 0, NSMaxRange(range) <= text.length,
            !hasMarkedText(), text.character(at: range.location) == 40
        else { return false }
        let open = range.location
        let isEmpty = open + 1 < text.length && text.character(at: open + 1) == 41
        guard let close = filledIn.first(where: { $0.open == open })?.close ?? (isEmpty ? open + 1 : nil) else { return false }
        // One change, so that one undo brings both back.
        let whole = NSRange(location: open, length: close - open + 1)
        let inside = text.substring(with: NSRange(location: open + 1, length: close - open - 1))
        let nested = filledIn.filter { $0.open > open && $0.close < close }
        breakUndoCoalescing()
        guard shouldChangeText(in: whole, replacementString: inside) else { return true }
        textStorage?.replaceCharacters(in: whole, with: inside)
        filledIn += nested.map { ($0.open - 1, $0.close - 1, $0.isPassed) }
        setSelectedRange(NSRange(location: open, length: 0))
        didChangeText()
        breakUndoCoalescing()
        return true
    }


    override func deleteToBeginningOfLine(_ sender: Any?) {
        if !deleteWholeLine() { super.deleteToBeginningOfLine(sender) }
    }

    /// Option-Delete stops at a dot or any other mark, so that a table goes
    /// and its schema stays. A mark goes by itself.
    override func deleteWordBackward(_ sender: Any?) {
        let selected = selectedRange()
        guard selected.length == 0, selected.location > 0, !hasMarkedText() else { return super.deleteWordBackward(sender) }
        let start = Self.wordStart(before: selected.location, in: string as NSString)
        let range = NSRange(location: start, length: selected.location - start)
        guard !deleteWithClosing(range), shouldChangeText(in: range, replacementString: "") else { return }
        textStorage?.replaceCharacters(in: range, with: "")
        didChangeText()
    }

    /// Where what Option-Delete takes begins: the spaces before the cursor,
    /// and then a name or one mark. The start of a line is a stop too.
    private static func wordStart(before cursor: Int, in text: NSString) -> Int {
        var at = cursor
        func previous() -> NSRange { text.rangeOfComposedCharacterSequence(at: at - 1) }
        func isOne(_ range: NSRange, _ set: CharacterSet) -> Bool {
            text.substring(with: range).unicodeScalars.contains(where: set.contains)
        }
        while at > 0, isOne(previous(), .whitespaces) { at = previous().location }
        guard at > 0 else { return 0 }
        if isOne(previous(), .newlines) { return at < cursor ? at : previous().location }
        let name = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard isOne(previous(), name) else { return previous().location }
        while at > 0, isOne(previous(), name) { at = previous().location }
        return at
    }

}

/// Lets clicks through to the editor it is on.
private final class PlaceholderLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}
