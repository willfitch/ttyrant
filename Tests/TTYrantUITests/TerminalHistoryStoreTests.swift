import AppKit
import Foundation
import Testing
import SwiftTermEngine
import TerminalEngine
import TTYrantKit
@testable import TTYrantUI

@MainActor
struct TerminalHistoryStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")

    private func engine(width: CGFloat = 600, scrollback: Int? = nil) -> SwiftTermEngine {
        let engine = SwiftTermEngine()
        engine.setScrollback(scrollback)
        engine.view.setFrameSize(NSSize(width: width, height: 200))
        return engine
    }
    private func feed(_ engine: any TerminalEngine, _ text: String) { engine.feed(Array(text.utf8)[...]) }
    private func lines(_ range: Range<Int>, _ word: String = "line") -> String { range.map { "\(word) \($0)\r\n" }.joined() }
    private func save(_ engine: any TerminalEngine, to store: TerminalHistoryStore, beforePrompt: Bool = false) {
        store.saveNow([.init(pane: "a", beforePrompt: beforePrompt, read: engine.historyReader())])
    }
    private func file() -> URL { folder.appendingPathComponent("a.history") }
    private func text() -> String? { try? String(contentsOf: file(), encoding: .utf8) }
    /// A new terminal with the saved history drawn in it, as after a relaunch.
    private func reopened(_ store: TerminalHistoryStore, scrollback: Int? = nil) throws -> SwiftTermEngine {
        let new = engine(scrollback: scrollback)
        let replay = try #require(store.replay("a"))
        replay { new.feed($0); return true }
        return new
    }
    private func shown(_ engine: any TerminalEngine) -> String? { engine.transcript(maxLines: .max) }

    @Test func savesAddWhatIsNewAndComeBackTheSame() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine()
        let long = String(repeating: "word ", count: 60)
        for round in 0..<4 {
            feed(engine, lines(round * 1_000..<(round + 1) * 1_000))
            feed(engine, "\u{1b}[1;31mred\u{1b}[0m and \u{1b}[38;2;1;2;3mtrue color\u{1b}[0m 日本 e\u{301} 🙂\r\n\(long)\r\n\u{1b}[44m\u{1b}[K on blue\u{1b}[0m\r\n")
            let inode = try? FileManager.default.attributesOfItem(atPath: file().path)[.systemFileNumber] as? Int
            save(engine, to: store)
            // Added to, not written anew.
            if let inode {
                #expect(try FileManager.default.attributesOfItem(atPath: file().path)[.systemFileNumber] as? Int == inode)
            }
            #expect(text() == "{\"version\":1}\n" + (try #require(shown(engine))))
        }
        #expect(shown(try reopened(store)) == shown(engine))
        #expect(shown(engine)?.contains("line 0\r\n") == true)

        let before = try FileManager.default.attributesOfItem(atPath: file().path)[.modificationDate] as? Date
        save(engine, to: store)
        #expect(try FileManager.default.attributesOfItem(atPath: file().path)[.modificationDate] as? Date == before)
    }

    @Test func onlyTheUserCanReadThem() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = engine()
        feed(engine, lines(0..<10))
        save(engine, to: TerminalHistoryStore(folder: folder))
        for (url, mode) in [(folder, 0o700), (file(), 0o600)] {
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == mode)
        }
    }

    @Test(arguments: [true, false]) func clearedLinesAreGoneFromTheFile(isCommandK: Bool) throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine()
        feed(engine, lines(0..<500, "secret"))
        save(engine, to: store)
        #expect(text()?.contains("secret 3") == true)
        if isCommandK { engine.clear() } else { feed(engine, "\u{1b}[3J\u{1b}[H\u{1b}[2J") }
        save(engine, to: store)
        #expect(text()?.contains("secret") == false)
        feed(engine, lines(0..<500, "new"))
        save(engine, to: store)
        #expect(text()?.contains("new 0") == true && text()?.contains("secret") == false)
    }

    @Test func aResizeAndDroppedLinesAreFollowed() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine(scrollback: 1_000)
        feed(engine, lines(0..<900) + String(repeating: "long ", count: 40) + "\r\n")
        save(engine, to: store)
        engine.view.setFrameSize(NSSize(width: 250, height: 400))
        feed(engine, lines(900..<950))
        save(engine, to: store)
        #expect(text() == "{\"version\":1}\n" + (try #require(shown(engine))))
        // Many times what is kept: the file does not grow on and on.
        for round in 1..<30 {
            feed(engine, lines(round * 1_000..<round * 1_000 + 700))
            save(engine, to: store)
        }
        #expect(try #require(text()).components(separatedBy: "\n").count < 3_500)
        #expect(shown(try reopened(store, scrollback: 1_000))?.hasSuffix("line 29699\r\n") == true)
        // More at once than is kept: nothing of before is left.
        feed(engine, lines(50_000..<60_000))
        save(engine, to: store)
        #expect(text()?.contains("line 29699") == false && text()?.contains("line 59999") == true)
    }

    /// Prompts of two lines with a blank one before, as many themes have.
    @Test func promptsDoNotPileUp() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let prompt = "\r\n\u{1b}]133;A\u{07}~/projects\r\n> \u{1b}]133;B\u{07}"
        var engine = engine()
        feed(engine, prompt + "ls\r\n\u{1b}]133;C\u{07}" + lines(0..<3) + "\u{1b}]133;D;0\u{07}" + prompt)
        save(engine, to: store)
        let first = try #require(text())
        #expect(first.contains("> ls\r\nline 0"))
        for _ in 0..<4 {
            engine = try reopened(store)
            feed(engine, prompt)
            save(engine, to: store)
        }
        let trimmed = { (text: String) in text.trimmingCharacters(in: .newlines) }
        #expect(trimmed(try #require(text())) == trimmed(first))
    }

    /// Claude outside of the alternate screen, where what it shows stays.
    @Test func whatClaudeShowsIsLeftOut() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine()
        feed(engine, lines(0..<300) + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}claude --resume 1\r\n\u{1b}]133;C\u{07}" + lines(0..<300, "talk"))
        save(engine, to: store)
        #expect(text()?.contains("talk 299") == true)
        save(engine, to: store, beforePrompt: true)
        #expect(text()?.contains("line 299\r\n") == true)
        #expect(text()?.contains("claude") == false && text()?.contains("talk") == false)
    }

    @Test func aFileCutOffByACrashIsStillDrawn() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        try PrivateFiles.createFolder(at: folder)
        try PrivateFiles.write(Data("{\"version\":1}\nfirst\r\n\u{1b}[31mred\u{1b}[38;2;1".utf8), to: file())
        let engine = try reopened(store)
        feed(engine, "after\r\n")
        #expect(shown(engine)?.contains("first\r\n") == true)
        #expect(shown(engine)?.hasSuffix("\r\nafter\r\n") == true)
    }

    @Test func aFileOfANewerBuildIsLeftAlone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        try PrivateFiles.createFolder(at: folder)
        let newer = "{\"version\":99}\nsomething"
        try PrivateFiles.write(Data(newer.utf8), to: file())
        #expect(store.replay("a") == nil)
        let engine = engine()
        feed(engine, lines(0..<10))
        save(engine, to: store)
        store.keep(only: [])
        store.finish()
        #expect(text() == newer)
    }

    @Test func filesGoWithTheirPanes() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine()
        feed(engine, lines(0..<10))
        store.saveNow(["a", "b", "c"].map { .init(pane: $0, beforePrompt: false, read: engine.historyReader()) })
        func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
        #expect(try files() == ["a.history", "b.history", "c.history"])
        #expect(store.hasHistory(ofAny: ["x", "c"]) && !store.hasHistory(ofAny: ["x"]) && !store.hasHistory(ofAny: []))
        store.remove("b")
        store.keep(only: ["a", "b"])
        store.finish()
        #expect(try files() == ["a.history"])
        store.removeAll()
        store.finish()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(store.replay("a") == nil)
    }

    /// macOS closes the windows once the app has said it is ready to quit.
    @Test func windowsThatCloseAtTheQuitLeaveTheirHistory() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine()
        feed(engine, lines(0..<10))
        let before = TerminalPane.didClose
        defer { TerminalPane.didClose = before }
        TerminalPane.didClose = { _ in store.remove("a") }
        let pane = TerminalPane(id: PaneID(), directory: nil, appearance: Appearance())
        store.saveForQuit([.init(pane: "a", beforePrompt: false, read: engine.historyReader())])
        pane.terminate()
        store.finish()
        #expect(shown(try reopened(store)) == shown(engine))
    }

    /// Output that comes faster than it is read must not hold the save up.
    @Test func aFloodDoesNotHoldTheSaveUp() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine(scrollback: 1_000)
        let flood = Array(lines(0..<2_000).utf8)
        let fed = Task.detached { while !Task.isCancelled { engine.feed(flood[...]) } }
        try await Task.sleep(for: .milliseconds(50))
        let took = ContinuousClock().measure { for _ in 0..<3 { save(engine, to: store) } }
        fed.cancel()
        await fed.value
        #expect(took < .seconds(10))
        #expect(text()?.contains("line ") == true)
    }

    // MARK: The setting

    private static let on: Appearance = { var on = Appearance(); on.savesScrollback = true; return on }()
    private static let broken = Appearance(json: Data("{".utf8))

    private func setting(_ store: TerminalHistoryStore, saved engine: SwiftTermEngine) -> HistorySetting {
        feed(engine, lines(0..<10))
        save(engine, to: store)
        let setting = HistorySetting(store: store, delay: .milliseconds(50))
        setting.start(with: Self.on)
        return setting
    }

    @Test func turningItOffDeletesButAFileSavedAnewDoesNot() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let setting = setting(store, saved: engine())
        // Gone for a moment, as an editor saves it.
        #expect(!setting.changed(to: Appearance()) && !setting.isOn)
        #expect(setting.changed(to: Self.on) && setting.isOn)
        try await Task.sleep(for: .milliseconds(200))
        store.finish()
        #expect(store.isInUse)
        _ = setting.changed(to: Appearance())
        try await wait("the deletion") { !store.isInUse }
    }

    /// Off by hand, with a mistake saved on the way there: before the change
    /// to off is seen, or while the deletion waits.
    @Test(arguments: [true, false]) func aMistakeOnTheWayToOffStillDeletes(isFirst: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let setting = setting(store, saved: engine())
        if !isFirst { _ = setting.changed(to: Appearance()) }
        _ = setting.changed(to: Self.broken)
        #expect(setting.isOn == isFirst)
        try await Task.sleep(for: .milliseconds(200))
        store.finish()
        #expect(store.isInUse)
        _ = setting.changed(to: Appearance())
        try await wait("the deletion") { !store.isInUse }
    }

    @Test func aMistakeInTheFileKeepsSavingUpToTheQuit() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let engine = engine()
        let setting = setting(store, saved: engine)
        _ = setting.changed(to: Self.broken)
        feed(engine, "the last\r\n")
        setting.quit(saving: [.init(pane: "a", beforePrompt: false, read: engine.historyReader())])
        store.remove("a")
        store.finish()
        #expect(text()?.contains("the last") == true)
        // The next launch, with the mistake still there.
        let next = HistorySetting(store: store)
        next.start(with: Self.broken)
        #expect(next.isOn)
    }

    @Test func aQuitRightAfterTurningItOffDeletes() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let setting = setting(store, saved: engine())
        _ = setting.changed(to: Appearance())
        setting.quit(saving: [])
        #expect(!store.isInUse)
        let next = HistorySetting(store: store)
        next.start(with: Self.broken)
        #expect(!next.isOn)
    }

    // MARK: Panes

    /// The tabs behind the selected one have their size before their history
    /// is drawn, and keep it when they are shown.
    @Test func hiddenTabsDrawTheirHistoryAtTheirOwnWidth() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TerminalHistoryStore(folder: folder)
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), history: store)
        let source = TerminalWindowController(app: app)
        source.window?.setFrame(NSRect(x: 100, y: 100, width: 1_300, height: 800), display: false)
        source.newTab(directory: nil)
        source.split(.horizontal)
        source.newTab(directory: nil)
        let saved = try #require(source.snapshot())
        source.window?.close()
        let written = engine()
        feed(written, String(repeating: "x", count: 300) + "\r\n")
        store.saveNow(saved.layout.panes.map {
            .init(pane: $0.rawValue.uuidString, beforePrompt: false, read: written.historyReader())
        })
        app.historySetting.start(with: Self.on)

        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        copy.window?.setFrame(NSRect(x: 100, y: 100, width: 1_300, height: 800), display: false)
        #expect(copy.restore(saved))
        let panes = copy.layout.panes.compactMap { copy.pane($0) as? TerminalPane }
        #expect(panes.count == 3 && panes.allSatisfy(\.isReplaying))
        let before = panes.map { $0.size?.columns }
        #expect(!before.contains(nil))
        try await wait("the history") { !panes.contains(where: \.isReplaying) }
        for _ in 0..<2 {
            copy.selectTab(offset: -1)
            copy.window?.contentView?.layoutSubtreeIfNeeded()
        }
        #expect(panes.map { $0.size?.columns } == before, "\(before)")
        // Half of a split is narrower than a whole tab.
        #expect(try #require(before[0]) < (try #require(before[2])) - 20)
    }

    /// The main thread is busy past the time a spinner waits, as in a launch.
    @Test func noSpinnerStaysOnceTheHistoryIsDrawn() async throws {
        let pane = TerminalPane(id: PaneID(), directory: nil, appearance: Appearance(), history: { feed in
            _ = feed(Array("short\r\n".utf8)[...])
        })
        defer { pane.terminate() }
        for _ in 0..<3 { await Task.yield() }
        Self.block(for: 0.5)
        try await wait("the history") { !pane.isReplaying }
        try await Task.sleep(for: .milliseconds(400))
        #expect((pane.view as? PaddedView)?.spinner == nil)
    }
    private static func block(for seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    private func wait(_ what: Comment, _ done: () -> Bool) async throws {
        for _ in 0..<1_000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done(), what)
    }

    /// The shell starts once the history is there, and nothing takes what is
    /// typed until then. A spinner shows, as it takes long.
    @Test func aPaneDrawsItsHistoryBeforeItsShellStarts() async throws {
        let gate = DispatchSemaphore(value: 0)
        let pane = TerminalPane(id: PaneID(), directory: "/tmp", appearance: Appearance(), history: { feed in
            _ = feed(Array("from before\r\n".utf8)[...])
            gate.wait()
            _ = feed(Array("and the end\r\n".utf8)[...])
        })
        defer { pane.terminate() }
        let padded = try #require(pane.view as? PaddedView)
        #expect(pane.isReplaying && padded.spinner == nil)
        #expect(pane.currentDirectory == "/tmp")
        pane.send(text: "echo typed-too-early\r")
        try await wait("a spinner") { padded.spinner != nil }
        gate.signal()
        try await wait("the shell") { !pane.isReplaying && pane.engine.scrollbackCount >= 0 && pane.currentDirectory != nil }
        #expect(padded.spinner == nil)
        pane.send(text: "echo typed-$((40 + 2))\r")
        try await wait("its output") { pane.engine.transcript(maxLines: 100)?.contains("typed-42") == true }
        let shown = try #require(pane.engine.transcript(maxLines: 100))
        #expect(shown.hasPrefix("from before\r\nand the end\r\n") && !shown.contains("too-early") && !shown.contains("reopened"))
    }

    @Test func aPaneClosedWhileItsHistoryIsDrawnStartsNoShell() async throws {
        let gate = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        let pane = TerminalPane(id: PaneID(), directory: nil, appearance: Appearance(), history: { feed in
            gate.wait()
            #expect(!feed(Array("too late\r\n".utf8)[...]))
            ended.signal()
        })
        pane.terminate()
        gate.signal()
        try await wait("the end of it") { !pane.isReplaying }
        #expect(pane.busyWith == nil && pane.currentDirectory == nil)
        #expect(pane.engine.transcript(maxLines: 10) == nil)
    }
}
