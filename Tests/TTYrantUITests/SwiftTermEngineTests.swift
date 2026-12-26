import AppKit
import Foundation
import Testing
@testable import SwiftTerm
@testable import SwiftTermEngine
import TerminalEngine

@MainActor
@Suite struct SwiftTermEngineTests {
    private final class Sink: TerminalEngineDelegate {
        var sent: [UInt8] = []
        var directories: [String] = []
        var titles: [String] = []
        var bells = 0
        var notifications: [String] = []
        var calledOffTheMainThread = false
        private func note() { if !Thread.isMainThread { calledOffTheMainThread = true } }
        func terminalEngine(_ engine: any TerminalEngine, send bytes: ArraySlice<UInt8>) { note(); sent += bytes }
        func terminalEngine(_ engine: any TerminalEngine, didResizeTo columns: Int, rows: Int) {}
        func terminalEngine(_ engine: any TerminalEngine, didChangeTitle title: String) { note(); titles.append(title) }
        func terminalEngine(_ engine: any TerminalEngine, didChangeDirectory directory: String?) {}
        func terminalEngine(_ engine: any TerminalEngine, didPostNotification title: String, body: String) {
            note()
            notifications.append("\(title)|\(body)")
        }
        func terminalEngine(_ engine: any TerminalEngine, didReceive event: ShellEvent) {}
        func terminalEngineDidRingBell(_ engine: any TerminalEngine) { note(); bells += 1 }
        func terminalEngine(_ engine: any TerminalEngine, didRequestOpenDirectory path: String) { directories.append(path) }
        var menus: [TerminalMenuContext] = []
        func terminalEngine(_ engine: any TerminalEngine, menuFor context: TerminalMenuContext) -> NSMenu? {
            menus.append(context)
            return NSMenu()
        }
    }

    /// A pane's output is parsed on its own queue, so a flood does not hold
    /// up the main thread. What the engine reports must still arrive on it.
    @Test func outputFedOffTheMainThreadIsReportedOnIt() async throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        // A title, a bell, and a question the terminal answers (where is the cursor).
        let output = Array("\u{1b}]0;from afar\u{07}\u{07}\u{1b}[6n".utf8)
        await withCheckedContinuation { fed in
            DispatchQueue(label: "engine-test.output").async {
                engine.feed(output[...])
                fed.resume()
            }
        }
        await waitUntil { !sink.titles.isEmpty && sink.bells != 0 && !sink.sent.isEmpty }
        #expect(sink.titles == ["from afar"])
        #expect(sink.bells == 1)
        #expect(String(decoding: sink.sent, as: UTF8.self) == "\u{1b}[1;1R")
        #expect(!sink.calledOffTheMainThread)
    }

    /// A terminal in a tab that is not selected would keep tens of MB of
    /// frame buffers. They go after a while, and Metal is back with the tab.
    @Test func aTerminalOutOfItsWindowLetsItsMetalViewGo() async throws {
        let engine = SwiftTermEngine()
        let view = try #require(engine.view as? SelectingTerminalView)
        view.metalReleaseDelay = .milliseconds(50)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let content = try #require(window.contentView)
        func metalLayers() -> Int { view.subviews.filter { $0.layer is CAMetalLayer }.count }
        content.addSubview(view)
        engine.viewDidAttach()
        // No Metal on this Mac, as on some CI machines: nothing to let go.
        guard view.isUsingMetalRenderer else { return }
        #expect(metalLayers() == 1)

        view.removeFromSuperview()
        await waitUntil { !view.isUsingMetalRenderer }
        #expect(metalLayers() == 0)
        engine.feed(Array("while hidden\r\n".utf8)[...])

        content.addSubview(view)
        engine.viewDidAttach()
        #expect(view.isUsingMetalRenderer)
        #expect(metalLayers() == 1)
        // The first frame is drawn already, not at the next tick.
        #expect(view.subviews.contains { ($0.layer as? CAMetalLayer)?.contents != nil })
        #expect(engine.transcript(maxLines: 10)?.contains("while hidden") == true)
    }

    /// Changing the splits of a tab takes its panes out of the window and puts
    /// them back at once, which must not cost them their renderer.
    @Test func aTerminalBackInItsWindowInTimeKeepsItsMetalView() async throws {
        let engine = SwiftTermEngine()
        let view = try #require(engine.view as? SelectingTerminalView)
        view.metalReleaseDelay = .milliseconds(200)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let content = try #require(window.contentView)
        content.addSubview(view)
        engine.viewDidAttach()
        guard view.isUsingMetalRenderer else { return }
        let layer = try #require(view.subviews.first { $0.layer is CAMetalLayer })

        view.removeFromSuperview()
        content.addSubview(view)
        engine.viewDidAttach()
        try await Task.sleep(for: .milliseconds(500))
        #expect(view.isUsingMetalRenderer)
        #expect(layer.superview === view)
    }

    /// A broadcast bar hands its keys to panes that do not have the
    /// keyboard: each encodes them, and the keyboard stays in the bar.
    @Test func aKeyFromElsewhereIsEncodedHereAndTheKeyboardStays() throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        container.addSubview(engine.view)
        container.addSubview(field)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        // Key, as the app's window is: the field's input context is then the current one.
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.makeFirstResponder(field)
        // A test's window does not become key by itself: make the field's
        // input context the current one, as it is in the app.
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.inputContext?.activate()
        defer { editor.inputContext?.deactivate() }
        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        engine.type(try key("a", 0))
        engine.type(try key("\u{F700}", 126, [.function, .numericPad]))
        engine.type(try key("\u{3}", 8, [.control]))
        engine.type(try key("\r", 36))
        engine.type(try key("\t", 48))
        engine.type(try key("\u{7f}", 51))
        // Left to the menu, which runs it once.
        engine.type(try key("k", 40, [.command]))
        #expect(String(decoding: sink.sent, as: UTF8.self) == "a\u{1b}[A\u{3}\r\t\u{7f}")
        #expect(field.stringValue.isEmpty)
        #expect(window.firstResponder !== engine.view)
    }

    /// What programs ask to show, as iTerm2 (OSC 9) and rxvt (OSC 777)
    /// write it. OSC 9 with a number is one of ConEmu's commands, such as
    /// 9;4 progress, which programs send all the time: not a notification.
    @Test func programsNotificationsReachTheApp() async throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        engine.feed(ArraySlice("\u{1b}]9;4;1;50\u{07}\u{1b}]9;hello\u{07}\u{1b}]777;notify;Build;done; 0 errors\u{1b}\\".utf8))
        await waitUntil { sink.notifications.count >= 2 }
        #expect(sink.notifications == ["|hello", "Build|done; 0 errors"])
    }

    /// With nothing selected, copy must leave the pasteboard alone: a program
    /// that draws its own selection has already put its text there.
    @Test func copyWithNoSelectionLeavesThePasteboardAlone() {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        let before = NSPasteboard.general.changeCount
        engine.copySelection()
        #expect(NSPasteboard.general.changeCount == before)
        #expect(sink.sent.isEmpty)
    }

    /// A closed tab is drawn again from its transcript: fed to a new
    /// terminal, it reads back the same, colors and all, and a line the
    /// terminal wrapped stays one line.
    @Test func aTranscriptDrawsTheScreenAgain() throws {
        let engine = SwiftTermEngine()
        let long = String(repeating: "word ", count: 30)
        engine.feed(ArraySlice("plain\r\n\u{1b}[1;31mred bold\u{1b}[0m and not\r\n\(long)\r\n界 wide\r\n$ ".utf8))
        let transcript = try #require(engine.transcript(maxLines: 100))
        // The live prompt, where the cursor is, is left to the new shell.
        #expect(!transcript.contains("$"))
        #expect(transcript.contains("\u{1b}[0;1;31mred bold"))
        #expect(transcript.contains(long.trimmingCharacters(in: .whitespaces)))

        let again = SwiftTermEngine()
        again.feed(ArraySlice(transcript.utf8))
        #expect(again.transcript(maxLines: 100) == transcript)
        #expect(SwiftTermEngine().transcript(maxLines: 100) == nil)
        // Only the last lines are kept.
        let last = try #require(engine.transcript(maxLines: 1))
        #expect(last == "\u{1b}[0m界 wide\u{1b}[0m\r\n")
    }

    /// Three commands, each with a prompt mark and more output than fits:
    /// the view steps back through the prompts, then forward to the bottom.
    @Test func theViewStepsBetweenPrompts() {
        let engine = SwiftTermEngine()
        var output = ""
        for command in 1...3 {
            output += "\u{1b}]133;A\u{07}$ run \(command)\r\n\u{1b}]133;C\u{07}"
            for line in 1...60 { output += "output \(command).\(line)\r\n" }
            output += "\u{1b}]133;D;0\u{07}"
        }
        output += "\u{1b}]133;A\u{07}$ "
        engine.feed(ArraySlice(output.utf8))
        let bottom = engine.topRow
        #expect(bottom > 0)

        // Each command took 61 rows: its prompt line and its output.
        #expect(engine.scrollToPrompt(forward: false))
        #expect(engine.topRow == 122)
        #expect(engine.scrollToPrompt(forward: false))
        #expect(engine.topRow == 61)
        #expect(engine.scrollToPrompt(forward: false))
        #expect(engine.topRow == 0)
        #expect(!engine.scrollToPrompt(forward: false))

        #expect(engine.scrollToPrompt(forward: true))
        #expect(engine.topRow == 61)
        #expect(engine.scrollToPrompt(forward: true))
        #expect(engine.scrollToPrompt(forward: true))
        #expect(engine.topRow == bottom)
        #expect(!engine.scrollToPrompt(forward: true))
    }

    /// A shell without the integration leaves no marks: nowhere to go.
    @Test func noMarksMeansNoPromptToStepTo() {
        let engine = SwiftTermEngine()
        engine.feed(ArraySlice(String(repeating: "line\r\n", count: 200).utf8))
        #expect(!engine.scrollToPrompt(forward: false))
        #expect(!engine.scrollToPrompt(forward: true))
    }

    @Test func aFinishedSelectionIsCopiedOnlyWhenTheSettingIsOn() {
        // The test writes the real clipboard; put back what was there.
        let pasteboard = NSPasteboard.general
        let kept = pasteboard.string(forType: .string)
        defer {
            if let kept {
                pasteboard.clearContents()
                pasteboard.setString(kept, forType: .string)
            }
        }
        let engine = SwiftTermEngine()
        engine.feed(ArraySlice("copy me".utf8))
        engine.selectAll()

        var before = pasteboard.changeCount
        engine.mouseSelectionEnded()
        #expect(pasteboard.changeCount == before)

        engine.setCopiesOnSelect(true)
        engine.mouseSelectionEnded()
        #expect(pasteboard.changeCount != before)
        #expect(pasteboard.string(forType: .string)?.contains("copy me") == true)

        // A click with nothing selected leaves the clipboard alone.
        let empty = SwiftTermEngine()
        empty.setCopiesOnSelect(true)
        before = pasteboard.changeCount
        empty.mouseSelectionEnded()
        #expect(pasteboard.changeCount == before)
    }

    @Test func copyWithNoSelectionGoesToAProgramThatReadsKittyKeys() {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        engine.feed(ArraySlice("\u{1b}[>1u".utf8))
        sink.sent = []
        let before = NSPasteboard.general.changeCount
        engine.copySelection()
        #expect(NSPasteboard.general.changeCount == before)
        #expect(String(decoding: sink.sent, as: UTF8.self) == "\u{1b}[99;9u")
    }

    /// A Command-clicked directory is ours to open (in a new tab), not Finder's.
    @Test func aClickedDirectoryIsHandedToTheApp() throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let view = try #require(engine.view as? TerminalView)
        engine.requestOpenLink(source: view, link: directory.absoluteString, params: [:])
        #expect(sink.directories == [directory.path])
    }

    /// The find bar shows, a match is selected, find next works with the bar's
    /// field holding the keyboard, and the bar hides again.
    @Test func findShowsTheBarSelectsAndHides() throws {
        let engine = SwiftTermEngine()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = engine.view
        engine.viewDidAttach()
        window.makeFirstResponder(engine.view)
        engine.feed(Array("hello world\r\nhello again\r\nagain and again\r\n".utf8)[...])
        let terminal = try #require(engine.view as? TerminalView)

        engine.performFind(.showFindInterface)
        let bar = try #require(engine.view.subviews.compactMap { $0 as? any TerminalFindBar }.first)
        #expect(!bar.isHidden)
        // The bar has the keyboard now, which is why find actions skip the responder chain.
        #expect((window.firstResponder as? NSView)?.isDescendant(of: engine.view) == true)
        #expect(window.firstResponder !== engine.view)
        bar.searchText = "again"
        terminal.findBar(bar, findNext: true)
        #expect(terminal.getSelection() == "again")

        engine.performFind(.nextMatch)
        #expect(terminal.getSelection() == "again")

        engine.performFind(.hideFindInterface)
        #expect(bar.isHidden)
        #expect(window.firstResponder === engine.view)
    }

    private func engine(width: CGFloat = 600, scrollback: Int? = 1_000) -> SwiftTermEngine {
        let engine = SwiftTermEngine()
        engine.setScrollback(scrollback)
        engine.view.setFrameSize(NSSize(width: width, height: 200))
        return engine
    }

    private func feed(_ engine: SwiftTermEngine, _ lines: some Sequence<String>) {
        engine.feed(Array(lines.map { $0 + "\r\n" }.joined().utf8)[...])
    }

    private enum Phase: Int64 { case none = 0, began = 1, changed = 2, ended = 4 }

    /// A trackpad event, or a wheel notch when it is not `precise`.
    private func scroll(
        _ engine: SwiftTermEngine, x: Int32 = 0, y: Int32 = 0, _ phase: Phase = .none, momentum: Bool = false,
        precise: Bool = true, flags: CGEventFlags = []
    ) throws {
        let event = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase.rawValue)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum ? 2 : 0)
        event.flags = flags
        let wheel = try #require(NSEvent(cgEvent: event))
        #expect(wheel.hasPreciseScrollingDeltas == precise)
        engine.view.scrollWheel(with: wheel)
    }

    /// Mouse reports reach the delegate in a later turn of the main queue.
    private func reportsArrive() async {
        await withCheckedContinuation { arrived in DispatchQueue.main.async { arrived.resume() } }
    }

    /// The wheel buttons reported since the last call: 64 up, 65 down, 66 left, 67 right.
    private func wheelButtons(_ sink: Sink) async -> [Int] {
        await reportsArrive()
        defer { sink.sent = [] }
        return String(decoding: sink.sent, as: UTF8.self).split(separator: "\u{1b}[<").compactMap {
            $0.split(separator: ";").first.flatMap { Int($0) }
        }
    }

    @Test func aSidewaysSwipeReachesAProgramThatTakesTheMouse() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        try scroll(engine, x: -30, .began)
        let right = await wheelButtons(sink)
        #expect(!right.isEmpty && right.allSatisfy { $0 == 67 })
        try scroll(engine, .ended)
        // The glide after the fingers lift keeps the axis, however it slants.
        try scroll(engine, x: -10, y: 60, momentum: true)
        let glide = await wheelButtons(sink)
        #expect(!glide.isEmpty && glide.allSatisfy { $0 == 67 })

        try scroll(engine, x: 30, .began)
        let left = await wheelButtons(sink)
        #expect(!left.isEmpty && left.allSatisfy { $0 == 66 })
    }

    @Test func aWheelNotchIsOneReportOnEitherAxis() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        try scroll(engine, x: 1, precise: false)
        try scroll(engine, x: -1, precise: false)
        try scroll(engine, y: 1, precise: false)
        try scroll(engine, y: -1, precise: false)
        #expect(await wheelButtons(sink) == [66, 67, 64, 65])
    }

    @Test func aSlantedScrollStaysOnItsAxis() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        // One stray point sideways first, and a sideways stretch later.
        try scroll(engine, x: 1, .began)
        try scroll(engine, x: 3, y: -40, .changed)
        try scroll(engine, x: 60, y: -20, .changed)
        try scroll(engine, .ended)
        let down = await wheelButtons(sink)
        #expect(!down.isEmpty && down.allSatisfy { $0 == 65 })
    }

    @Test func aSidewaysSwipeDoesNothingElsewhere() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        feed(engine, (0..<100).map { "line \($0)" })
        let terminal = try #require(engine.view as? TerminalView)
        let bottom = terminal.scrollPosition
        try scroll(engine, x: 60, .began)
        #expect(terminal.scrollPosition == bottom)
        try scroll(engine, x: 60, y: 40, .changed)
        #expect(terminal.scrollPosition < bottom)
        // A full-screen program without the mouse gets arrow keys, up and down only.
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1007h".utf8)[...])
        try scroll(engine, x: 60, .began)
        await reportsArrive()
        #expect(sink.sent.isEmpty)
        try scroll(engine, y: 40, .changed)
        await reportsArrive()
        #expect(!sink.sent.isEmpty)
        // Shift keeps the mouse from the program.
        engine.feed(Array("\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        sink.sent = []
        try scroll(engine, x: 60, .began, flags: .maskShift)
        await reportsArrive()
        #expect(sink.sent.isEmpty)
    }

    /// Lines are read whole, the newest first, however the reads are cut.
    @Test func linesAreReadWholeAndLeaveTheSelectionAlone() throws {
        let engine = engine()
        let long = String(repeating: "abcdefg ", count: 2_000) + "end"
        feed(engine, (0..<250).map { "line \($0)" } + [long, "界 wide"])
        let terminal = try #require(engine.view as? TerminalView)
        terminal.selectAll()
        let selected = terminal.getSelection()
        let texts = engine.lineReader()().map(\.text).filter { !$0.isEmpty }
        #expect(texts == ["界 wide", long] + (0..<250).reversed().map { "line \($0)" })
        #expect(terminal.getSelection() == selected)
    }

    @Test func aLineReadIsSelectedAndScrolledToAfterMoreOutput() throws {
        let engine = engine()
        feed(engine, (0..<900).map { "line \($0) 界 needle" })
        let terminal = try #require(engine.view as? TerminalView)
        let line = try #require(engine.lineReader()().first { $0.text.hasPrefix("line 500 ") })
        // Enough to push the first lines out: the row now holds another.
        feed(engine, (900..<1_300).map { "line \($0) 界 needle" })
        #expect(engine.reveal(11..<17, of: line))
        #expect(terminal.getSelection() == "needle")
        let row = try #require(engine.lineReader()().first { $0.text == line.text }).row
        #expect(row == line.row)
        #expect(terminal.visibleRowsText(0..<100).contains { $0.hasPrefix("line 500 ") })
        #expect(engine.reveal(5..<8, of: line))
        #expect(terminal.getSelection() == "500")
        // Pushed out altogether: said so, and the selection stays.
        let gone = TerminalLine(text: "line 3 界 needle", row: 3)
        #expect(!engine.reveal(0..<4, of: gone))
        #expect(terminal.getSelection() == "500")
    }

    /// What a search found is yellow with dark text through more output, and
    /// goes back to the selection's own colors at the next key or click.
    @Test func whatASearchFoundIsYellowUntilTheNextKeyOrClick() throws {
        let engine = engine()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = engine.view
        let terminal = try #require(engine.view as? TerminalView)
        let own = [terminal.selectedTextBackgroundColor, terminal.selectedTextForegroundColor]
        let found: [NSColor] = [.findHighlightColor, .black]
        func colors() -> [NSColor] { [terminal.selectedTextBackgroundColor, terminal.selectedTextForegroundColor] }
        #expect(own != found)
        feed(engine, (0..<900).map { "line \($0) needle" })
        let line = try #require(engine.lineReader()().first { $0.text == "line 500 needle" })

        #expect(engine.reveal(9..<15, of: line))
        #expect(colors() == found)
        // More than the scrollback has room for, so the rows move.
        feed(engine, (900..<1_300).map { "line \($0) needle" })
        #expect(colors() == found)
        #expect(terminal.getSelection() == "needle")
        _ = engine.scrollToPrompt(forward: false)
        #expect(colors() == found)

        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 100, y: 100), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{F700}", charactersIgnoringModifiers: "\u{F700}", isARepeat: false, keyCode: 126))
        let left = try mouse(.leftMouseDown), right = try mouse(.rightMouseDown), other = try mouse(.otherMouseDown)
        let ends: [(String, () -> Void)] = [
            ("key", { terminal.keyDown(with: key) }), ("click", { terminal.mouseDown(with: left) }),
            ("right click", { terminal.rightMouseDown(with: right) }), ("middle click", { terminal.otherMouseDown(with: other) }),
            ("select all", { engine.selectAll() }), ("find", { engine.performFind(.showFindInterface) }),
            ("paste", { engine.paste(text: "x") }),
        ]
        for (name, end) in ends {
            #expect(engine.reveal(9..<15, of: line), "\(name)")
            #expect(colors() == found, "\(name)")
            end()
            #expect(colors() == own, "\(name)")
        }

        // Gone from the buffer: nothing is marked.
        #expect(!engine.reveal(0..<4, of: TerminalLine(text: "line 3 needle", row: 3)))
        #expect(colors() == own)
    }

    /// A theme change shows on text already selected, waits behind the yellow
    /// of what a search found, and is what comes back after it.
    @Test func aThemeChangeKeepsTheYellowAndIsWhatComesBackAfterIt() throws {
        let engine = engine()
        let terminal = try #require(engine.view as? TerminalView)
        func colors() -> [NSColor] { [terminal.selectedTextBackgroundColor, terminal.selectedTextForegroundColor] }
        func use(_ selection: NSColor, _ text: NSColor) {
            engine.setColors(
                foreground: .white, background: .black, cursor: nil, selection: selection, selectedText: text, palette: [])
        }
        let found: [NSColor] = [.findHighlightColor, .black]
        feed(engine, (0..<100).map { "line \($0) needle" })
        let line = try #require(engine.lineReader()().first { $0.text == "line 50 needle" })

        // Before a match.
        engine.selectAll()
        use(.blue, .white)
        #expect(colors() == [.blue, .white])
        #expect(terminal.getSelection()?.contains("needle") == true)
        #expect(engine.reveal(8..<14, of: line))
        #expect(colors() == found)

        // During one.
        use(.purple, .white)
        #expect(colors() == found)
        engine.selectAll()
        #expect(colors() == [.purple, .white])

        // After one, and the next match brings back the newest.
        use(.orange, .black)
        #expect(colors() == [.orange, .black])
        #expect(engine.reveal(8..<14, of: line))
        #expect(colors() == found)
        engine.selectAll()
        #expect(colors() == [.orange, .black])
    }

    /// The first colors a terminal gets may come while a match is marked.
    @Test func theFirstColorsSetDuringAMatchWaitForItsEnd() throws {
        let engine = engine()
        let terminal = try #require(engine.view as? TerminalView)
        feed(engine, ["needle"])
        let line = try #require(engine.lineReader()().first { $0.text == "needle" })
        #expect(engine.reveal(0..<6, of: line))
        engine.setColors(
            foreground: .white, background: .black, cursor: nil, selection: .blue, selectedText: .white, palette: [])
        #expect(terminal.selectedTextBackgroundColor == .findHighlightColor)
        engine.selectAll()
        #expect(terminal.selectedTextBackgroundColor == .blue)
        #expect(terminal.selectedTextForegroundColor == .white)
    }

    /// A pane that comes into view takes another width: its lines wrap anew
    /// and are on other rows.
    @Test func aLineReadIsFoundAgainAfterAResize() throws {
        let engine = engine(width: 900)
        let filler = String(repeating: "filler ", count: 14)
        feed(engine, (0..<100).map { "\(filler)\($0) needle" })
        let line = try #require(engine.lineReader()().first { $0.text.hasSuffix(" 40 needle") })
        engine.view.setFrameSize(NSSize(width: 300, height: 200))
        let moved = try #require(engine.lineReader()().first { $0.text == line.text })
        #expect(moved.row != line.row)
        let start = line.text.count - 9
        #expect(engine.reveal(start..<line.text.count, of: line))
        #expect((engine.view as? TerminalView)?.getSelection() == "40 needle")
    }

    @Test func theScrollbackShrinksInPlace() throws {
        let engine = engine()
        feed(engine, (0..<800).map { "line \($0)" })
        let before = engine.lineReader()()
        let line = try #require(before.first { $0.text == "line 750" })
        // A full-screen program is on: what it covers must come back right.
        engine.feed(ArraySlice("$ vim\u{1b}[?1049h\u{1b}[Hfull screen".utf8))
        #expect(engine.lineReader()().filter { !$0.text.isEmpty }.map(\.text) == ["full screen"])
        engine.setScrollback(100)
        engine.feed(ArraySlice("\u{1b}[?1049l done".utf8))
        let after = engine.lineReader()()
        #expect(after.first { !$0.text.isEmpty }?.text == "$ vim done")
        #expect(after.count < 200 && !after.contains { $0.text == "line 600" })
        #expect(after.first { $0.text == "line 750" } == line)
        engine.setScrollback(5_000)
        feed(engine, (0..<1_000).map { "more \($0)" })
        #expect(engine.lineReader()().contains { $0.text == "line 750" })
    }

    /// Command-K, and what `clear` sends. The second engine has dropped lines
    /// before, so its list no longer starts at its first place.
    @Test(arguments: [1_000, 300], [true, false])
    func clearingFreesTheLines(scrollback: Int, isCommandK: Bool) throws {
        let engine = engine(scrollback: scrollback)
        feed(engine, (0..<700).map { "line \($0)" })
        let view = try #require(engine.view as? TerminalView)
        final class Seen { weak var line: BufferLine?; init(_ line: BufferLine) { self.line = line } }
        let seen = view.withTerminal { terminal in
            (0..<terminal.normalBuffer.yBase).map { Seen(terminal.normalBuffer.lines[$0]) }
        }
        #expect(seen.count >= 300 && seen.allSatisfy { $0.line != nil })

        if isCommandK { engine.clear() } else { engine.feed(ArraySlice("\u{1b}[3J\u{1b}[H\u{1b}[2J".utf8)) }
        // A frame being drawn may hold those that were on screen, never all.
        #expect(seen.count { $0.line != nil } <= view.withTerminal { $0.rows })
        #expect(engine.lineReader()().allSatisfy { $0.text.isEmpty })

        feed(engine, (0..<700).map { "new \($0)" })
        let after = engine.lineReader()().map(\.text).filter { !$0.isEmpty }
        #expect(after.first == "new 699" && after.contains("new 450") && !after.contains { $0.hasPrefix("line") })
        engine.view.setFrameSize(NSSize(width: 300, height: 400))
        #expect(engine.lineReader()().contains { $0.text == "new 699" })
    }

    private func slots(_ engine: SwiftTermEngine) throws -> Int {
        try #require(engine.view as? TerminalView).withTerminal { $0.normalBuffer.lines.maxLength }
    }

    /// The same output and resizes, in one without a limit and in one whose
    /// limit is never reached: the list grows in the middle of each kind of
    /// change, and must come out the same.
    @Test func anUnlimitedScrollbackDropsNothing() throws {
        let unlimited = engine(scrollback: nil), roomy = engine(scrollback: 60_000)
        func same(_ step: Comment, _ change: (SwiftTermEngine) -> Void) {
            change(unlimited)
            change(roomy)
            let lines = unlimited.lineReader()()
            #expect(lines == roomy.lineReader()(), step)
            #expect(lines.contains { $0.text == "line 0" }, step)
        }
        let long = String(repeating: "word ", count: 30)
        same("output") { feed($0, (0..<4_000).map { $0 % 3 == 0 ? "line \($0)" : "line \($0) \(long)" }) }
        same("narrower") { $0.view.setFrameSize(NSSize(width: 200, height: 200)) }
        same("wider") { $0.view.setFrameSize(NSSize(width: 900, height: 200)) }
        same("taller") { $0.view.setFrameSize(NSSize(width: 900, height: 900)) }
        // Lines that leave a region at the top of the screen are put in above the rest.
        same("a region") { engine in
            engine.feed(ArraySlice("\u{1b}[1;5r\u{1b}[5;1H".utf8))
            feed(engine, (0..<9_000).map { "region \($0)" })
            engine.feed(ArraySlice("\u{1b}[r\u{1b}[99;1H\r\n".utf8))
        }
        same("a full-screen program") { engine in
            engine.feed(ArraySlice("\u{1b}[?1049h\u{1b}[Hfull screen".utf8))
            engine.view.setFrameSize(NSSize(width: 300, height: 300))
            engine.feed(ArraySlice("\u{1b}[?1049l".utf8))
        }
        #expect(try slots(unlimited) > 13_000)
    }

    @Test func theScrollbackCanBeMadeUnlimitedAndLimitedAgain() throws {
        let engine = engine(scrollback: 300)
        feed(engine, (0..<700).map { "line \($0)" })
        engine.setScrollback(nil)
        feed(engine, (700..<3_000).map { "line \($0)" })
        var texts = Set(engine.lineReader()().map(\.text))
        #expect(!texts.contains("line 300") && (500..<3_000).allSatisfy { texts.contains("line \($0)") })

        engine.setScrollback(100)
        texts = Set(engine.lineReader()().map(\.text))
        #expect(texts.contains("line 2999") && !texts.contains("line 2800"))
        feed(engine, (3_000..<4_000).map { "line \($0)" })
        #expect(engine.lineReader()().count < 200)
    }

    /// The count that the question about dropping lines gives is what goes.
    @Test func theScrollbackCountIsWhatALimitDrops() throws {
        let engine = engine(scrollback: nil)
        feed(engine, (0..<2_000).map { "line \($0)" })
        // The lines behind a full-screen program count too.
        engine.feed(ArraySlice("\u{1b}[?1049h".utf8))
        let before = engine.scrollbackCount
        #expect(before > 1_900)
        engine.setScrollback(500)
        #expect(engine.scrollbackCount == 500)
        engine.clear()
        engine.feed(ArraySlice("\u{1b}[?1049l\u{1b}[3J".utf8))
        #expect(engine.scrollbackCount == 0)
    }

    /// Clearing gives the slots back too, and a reset does not bring a limit.
    @Test(arguments: ["\u{1b}[3J\u{1b}[H\u{1b}[2J", "\u{1b}c"])
    func anUnlimitedScrollbackStaysSoAfterItIsCleared(by sequence: String) throws {
        let engine = engine(scrollback: nil)
        for round in ["first", "second"] {
            feed(engine, (0..<5_000).map { "\(round) \($0)" })
            #expect(engine.lineReader()().contains { $0.text == "\(round) 0" })
            #expect(try slots(engine) > 5_000)
            engine.feed(ArraySlice(sequence.utf8))
            #expect(try slots(engine) < 1_200)
            #expect(engine.lineReader()().allSatisfy { $0.text.isEmpty })
        }
    }

    /// A line is ruled out by its cells before its text is made. That
    /// must find as many as a search of every line's text.
    @Test func findRulesOutNoLineThatHasTheTerm() throws {
        let engine = engine(width: 200, scrollback: nil)
        let view = try #require(engine.view as? TerminalView)
        feed(engine, [
            "plain needle", "NEEDLE in capitals", "\u{1b}[44m\u{1b}[Kneedle on blue\u{1b}[0m", "gap\u{1b}[10Cneedle",
            String(repeating: "x", count: view.withTerminal { $0.cols } - 3) + "needle over the edge", "", "need le",
            "é needle after an accent", "日本 needle after wide ones", "🙂needle", "e\u{301}needle", "\u{212A}elvin", "kelvin",
        ])
        for term in ["needle", "Needle", "gap  ", "e o", "kelvin", "é", "日本 n", "absent", " ", "needle over the edge"] {
            for caseSensitive in [false, true] {
                let (found, expected) = view.withTerminal { terminal in
                    let cache = SearchLineCache(terminal: terminal), lines = terminal.normalBuffer.lines
                    var expected = 0
                    for row in 0..<lines.count where !lines[row].isWrapped {
                        let text = cache.translateBufferLineToStringWithWrap(lineIndex: row, trimRight: true).lineAsString
                        var rest = text.startIndex
                        while let match = text.range(
                            of: term, options: caseSensitive ? [] : .caseInsensitive, range: rest..<text.endIndex)
                        {
                            expected += 1
                            rest = match.upperBound
                        }
                    }
                    let found = SearchEngine(terminal: terminal, lineCache: cache).findAll(
                        term: term, searchOptions: SearchOptions(caseSensitive: caseSensitive), limit: 10_000)
                    return (found.count, expected)
                }
                #expect(found == expected, "\(term), \(caseSensitive)")
                #expect((found == 0) == (term == "absent" || term == "Needle" && caseSensitive), "\(term), \(caseSensitive)")
            }
        }
    }

    /// Reading while output floods in on another thread.
    @Test func outputGoesOnWhileLinesAreRead() async throws {
        let engine = engine()
        let output = Array((0..<100).map { "line \($0) of the flood\r\n" }.joined().utf8)
        async let fed: Void = Task.detached { for _ in 0..<60 { engine.feed(output[...]) } }.value
        let read = engine.lineReader()
        let counts = await Task.detached { (0..<10).map { _ in read().count } }.value
        await fed
        #expect(counts.count == 10)
        #expect(engine.lineReader()().first { !$0.text.isEmpty }?.text == "line 99 of the flood")
    }

    /// A click `column` characters into a row of the screen.
    private func click(
        _ engine: SwiftTermEngine, _ type: NSEvent.EventType = .rightMouseDown, column: Int, row: Int = 0,
        flags: NSEvent.ModifierFlags = []
    ) throws {
        let terminal = try #require(engine.view as? SelectingTerminalView)
        let cell = terminal.caretFrame.size
        let point = NSPoint(
            x: cell.width * (CGFloat(column) + 0.4),
            y: terminal.bounds.height - cell.height * (CGFloat(row) + 0.4))
        let event = try #require(NSEvent.mouseEvent(
            with: type, location: terminal.convert(point, to: nil), modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        if type == .rightMouseDown { terminal.rightMouseDown(with: event) } else { terminal.mouseDown(with: event) }
    }

    private func menuEngine(_ output: String, width: CGFloat = 600) throws -> (SwiftTermEngine, Sink, SelectingTerminalView) {
        let engine = engine(width: width)
        let terminal = try #require(engine.view as? SelectingTerminalView)
        terminal.presentMenu = { _, _ in }
        let sink = Sink()
        engine.delegate = sink
        engine.feed(ArraySlice(output.utf8))
        return (engine, sink, terminal)
    }

    @Test func aRightClickSelectsTheAddressUnderIt() throws {
        let (engine, sink, terminal) = try menuEngine("see https://example.com/a. or me@example.com\r\n")
        try click(engine, column: 1)
        #expect(sink.menus.last == TerminalMenuContext())
        #expect(!terminal.selectionActive)
        try click(engine, column: 10)
        let web = DetectedAddress.web(try #require(URL(string: "https://example.com/a")))
        #expect(sink.menus.last == TerminalMenuContext(address: web, selection: "https://example.com/a", canCopy: true))
        // Control-click is a right-click too.
        try click(engine, .leftMouseDown, column: 32, flags: .control)
        #expect(sink.menus.last == TerminalMenuContext(address: .email("me@example.com"), selection: "me@example.com", canCopy: true))
        #expect(sink.menus.count == 3)
    }

    @Test func aRightClickKeepsASelectionThatHoldsTheAddress() throws {
        let (engine, sink, terminal) = try menuEngine("see https://example.com/a now\r\n")
        engine.selectAll()
        let all = terminal.getSelection()
        try click(engine, column: 10)
        #expect(sink.menus.last?.address != nil)
        #expect(terminal.getSelection() == all)
    }

    /// `zsh` selected in `/bin/zsh` stays, and the menu is for it alone.
    @Test func aRightClickKeepsASelectedPartOfAnAddress() throws {
        let (engine, sink, terminal) = try menuEngine("1:23 /bin/zsh -l\r\n")
        engine.setLinkResolver { link, _ in link == "/bin/zsh" ? link : nil }
        let line = try #require(engine.lineReader()().first { $0.text.hasPrefix("1:23") })
        #expect(engine.reveal(10..<13, of: line))
        try click(engine, column: 11)
        #expect(sink.menus.last == TerminalMenuContext(selection: "zsh", canCopy: true))
        #expect(terminal.getSelection() == "zsh")
        // Beside the selection, the click is on the path.
        try click(engine, column: 6)
        #expect(sink.menus.last?.address == .file("/bin/zsh", isDirectory: false))
        #expect(terminal.getSelection() == "/bin/zsh")
    }

    @Test func aWrappedAddressAndAHyperlinkAreSelectedWhole() throws {
        let link = "https://example.com/" + String(repeating: "abcdefghi/", count: 12)
        let (engine, sink, terminal) = try menuEngine("\(link)\r\n", width: 400)
        try click(engine, column: 3, row: 1)
        #expect(terminal.getSelection() == link)
        #expect(sink.menus.last?.address == .web(try #require(URL(string: link))))

        let (other, otherSink, otherTerminal) = try menuEngine(
            "a \u{1b}]8;;https://example.com/x\u{1b}\\\u{754c} the docs\u{1b}]8;;\u{1b}\\ b\r\n")
        try click(other, column: 6)
        #expect(otherTerminal.getSelection() == "\u{754c} the docs")
        #expect(otherSink.menus.last?.address == .web(try #require(URL(string: "https://example.com/x"))))
    }

    @Test func aFileUnderThePointerIsSelectedWithItsLine() throws {
        let (engine, sink, terminal) = try menuEngine("hosts:12: error\r\nnothing here")
        engine.setLinkResolver { link, _ in link == "hosts:12" ? "/etc/hosts" : nil }
        try click(engine, column: 2)
        #expect(sink.menus.last?.address == .file("/etc/hosts", isDirectory: false))
        #expect(terminal.getSelection() == "hosts:12")
        try click(engine, column: 2, row: 1)
        #expect(sink.menus.last?.address == nil)
    }

    @Test func aCommandsOutputIsFoundFromAnywhereInIt() throws {
        func command(_ name: String, _ output: String) -> String {
            "\u{1b}]133;A\u{07}$ \(name)\r\n\u{1b}]133;C\u{07}\(output)\u{1b}]133;D;0\u{07}"
        }
        let long = String(repeating: "x", count: 100)
        let (engine, sink, _) = try menuEngine(
            command("one", "a\r\n\r\nb\r\n") + command("two", "\(long)\r\n") + command("true", "") + "\u{1b}]133;A\u{07}$ ",
            width: 500)
        func output(row: Int) throws -> String? {
            try click(engine, column: 0, row: row)
            return sink.menus.last?.output.flatMap(engine.text(of:))
        }
        #expect(try output(row: 0) == "a\n\nb")
        #expect(try output(row: 3) == "a\n\nb")
        #expect(try output(row: 5) == long)
        // `true` printed nothing; the prompt after it stands for the last that did.
        let rows = engine.lineReader()().filter { !$0.text.isEmpty }.map(\.row)
        #expect(try output(row: rows[1]) == nil)
        #expect(try output(row: rows[0]) == long)
        // The lines stay the command's when more output pushes them up.
        let kept = try #require(sink.menus.last?.output)
        feed(engine, (0..<200).map { "more \($0)" })
        #expect(engine.text(of: kept) == long)
        engine.clear()
        #expect(engine.text(of: kept) == nil)
    }

    /// The menu comes up over a program that tracks the mouse; with Option
    /// held, the program gets the click.
    @Test func optionGivesARightClickToTheProgram() async throws {
        let (engine, sink, _) = try menuEngine("\u{1b}[?1000h\u{1b}[?1006hhello")
        try click(engine, column: 1)
        await reportsArrive()
        #expect(sink.menus.count == 1)
        #expect(sink.sent.isEmpty)
        try click(engine, column: 1, flags: .option)
        await reportsArrive()
        #expect(sink.menus.count == 1)
        #expect(String(decoding: sink.sent, as: UTF8.self).hasPrefix("\u{1b}[<"))
    }

    /// A click on the terminal takes the keyboard back from another view. The
    /// click lands on the drawing layer, which cannot hold the keyboard.
    @Test func aClickTakesTheKeyboardBack() throws {
        let engine = SwiftTermEngine()
        let other = NSTextField(frame: NSRect(x: 600, y: 0, width: 200, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        engine.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        container.addSubview(engine.view)
        container.addSubview(other)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        engine.viewDidAttach()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.makeFirstResponder(other)
        #expect((window.firstResponder as? NSView)?.isDescendant(of: engine.view) != true)

        // A test's window is not the key one, so the window would take a click for
        // itself; the click goes to the view it lands on, as it would in the app.
        let point = NSPoint(x: 300, y: 200)
        let hit = try #require(container.hitTest(point))
        #expect(!hit.acceptsFirstResponder)
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        hit.mouseDown(with: down)
        #expect(window.firstResponder === engine.view)
    }
}
