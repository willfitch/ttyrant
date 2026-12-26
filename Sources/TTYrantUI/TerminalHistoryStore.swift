import Foundation
import os
import TerminalEngine
import TTYrantKit

/// The history of each open terminal pane, in a file of its own, to draw it
/// again when the pane comes back at the next launch. Off unless the user
/// turns it on: scrollback often has secrets in it. For the same reason
/// nothing of it is ever logged.
///
/// A file is a line of JSON with its version, then the text with its colors.
/// What has left the screen does not change any more, so a save adds the new
/// part of that, and writes only what is on the screen again.
final class TerminalHistoryStore: @unchecked Sendable {
    /// A pane to save.
    struct Source: Sendable {
        var pane: String
        /// Ends the history above the last prompt: for a pane that runs
        /// Claude, which shows its own part again when it is resumed.
        var beforePrompt: Bool
        var read: HistoryReader
    }

    /// What a pane's file has.
    private final class Saved: @unchecked Sendable {
        var place: HistoryPlace?
        /// Where the part ends that does not change any more.
        var settledLength: UInt64 = 0
        var settledRows = 0
        var rest: [UInt8] = []
        /// Whether a file may be written: not over one of a newer build.
        var canWrite: Bool?
    }

    /// `~/.local/share/ttyrant/history`.
    static let standardFolder = ShellIntegration.standard.root.appendingPathComponent("history")
    /// How many rows are read under one hold of the terminal's lock.
    private static let rowsPerRead = 500

    private let folder: URL
    /// Everything below, and the files, are only used on this queue.
    private let queue = DispatchQueue(label: "ttyrant.history", qos: .utility)
    private var saved: [String: Saved] = [:]
    /// Set once the app quits: the panes that close from then on come back.
    private var isQuitting = false
    private let isSaving = OSAllocatedUnfairLock(initialState: false)

    init(folder: URL = TerminalHistoryStore.standardFolder) { self.folder = folder }

    // MARK: Saving

    /// Saves what is new in the panes. While the last save is still at it,
    /// this one is left out.
    func save(_ sources: [Source]) {
        guard !sources.isEmpty, isSaving.withLock({ busy in defer { busy = true }; return !busy }) else { return }
        queue.async { [self] in
            for source in sources { save(source, saved(source.pane)) }
            isSaving.withLock { $0 = false }
        }
    }

    /// The last save, as the app quits. macOS closes the windows after that,
    /// and their panes with them: what was saved for those stays.
    func saveForQuit(_ sources: [Source]) {
        saveNow(sources)
        queue.sync { isQuitting = true }
    }

    /// Saves like `save`, and is done when it returns.
    func saveNow(_ sources: [Source]) {
        guard !sources.isEmpty else { return }
        queue.sync {
            let panes = sources.map { ($0, saved($0.pane)) }
            DispatchQueue.concurrentPerform(iterations: panes.count) { save(panes[$0].0, panes[$0].1) }
        }
    }

    private func saved(_ pane: String) -> Saved {
        if let known = saved[pane] { return known }
        let new = Saved()
        saved[pane] = new
        return new
    }

    private func save(_ source: Source, _ saved: Saved) {
        do {
            try write(source, saved)
        } catch {
            // The next save writes the file anew.
            saved.place = nil
            NSLog("Could not save the history of a terminal: \(error)")
        }
    }

    private func write(_ source: Source, _ saved: Saved) throws {
        let url = file(source.pane)
        if saved.canWrite == nil { saved.canWrite = Self.header(of: url)?.allowsWriting ?? true }
        guard saved.canWrite == true else { return }

        let new = url.appendingPathExtension("new")
        var file: FileHandle?
        var isNew = false
        defer {
            try? file?.close()
            // Left behind only when something went wrong.
            if isNew { try? FileManager.default.removeItem(at: new) }
        }
        var place = saved.place
        if place != nil, !FileManager.default.fileExists(atPath: url.path) { place = nil }
        var length = saved.settledLength, rows = saved.settledRows
        // Output may come faster than it is read, or push out what is to be read
        // next. After more reads than it should take, the rest is taken in one go.
        var reads = 0, readsToExpect = 0, restarts = 0
        while true {
            let takesAll = restarts > 3 || reads > readsToExpect
            guard let slice = source.read(place, source.beforePrompt, takesAll ? .max : Self.rowsPerRead) else { return }
            if reads == 0 { readsToExpect = slice.kept / Self.rowsPerRead + 20 }
            reads += 1
            if slice.startsOver { restarts += 1 }
            if slice.startsOver {
                if !isNew {
                    try? file?.close()
                    try PrivateFiles.createFolder(at: folder)
                    file = try PrivateFiles.create(at: new)
                    isNew = true
                }
                try file?.truncate(atOffset: 0)
                try file?.write(contentsOf: Self.header)
                length = UInt64(Self.header.count)
                rows = 0
            } else if slice.settled.isEmpty, let rest = slice.rest, !isNew, rest == saved.rest {
                // Nothing new.
                saved.place = slice.place
                return
            } else if file == nil {
                file = try FileHandle(forWritingTo: url)
            }
            try file?.seek(toOffset: length)
            try file?.write(contentsOf: slice.settled)
            length += UInt64(slice.settled.count)
            rows += slice.rows
            place = slice.place
            guard let rest = slice.rest else { continue }

            try file?.write(contentsOf: rest)
            try file?.truncate(atOffset: length + UInt64(rest.count))
            if isNew {
                guard rename(new.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                isNew = false
            }
            // The terminal has dropped its oldest lines, and the file still
            // has them. Now and then it is written anew without.
            saved.place = rows > slice.kept + slice.kept / 4 + 1_000 ? nil : place
            saved.settledLength = length
            saved.settledRows = rows
            saved.rest = rest
            return
        }
    }

    // MARK: Deleting

    /// Deletes the history of a pane that was closed.
    func remove(_ pane: String) {
        queue.async { [self] in
            guard !isQuitting else { return }
            saved[pane] = nil
            try? FileManager.default.removeItem(at: file(pane))
        }
    }

    /// Whether anything is saved, which is only so while the user wants it.
    var isInUse: Bool { FileManager.default.fileExists(atPath: folder.path) }

    /// Deletes what belongs to none of these panes.
    func keep(only panes: Set<String>) {
        queue.async { [self] in
            for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension != Self.fileExtension || !panes.contains(file.deletingPathExtension().lastPathComponent) {
                // A newer build's file is for that build to delete.
                if case .newer = Self.header(of: file) { continue }
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Deletes all of it, as the user turned it off.
    func removeAll() {
        queue.async { [self] in
            saved = [:]
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Waits for what was asked for before, for the tests.
    func finish() { queue.sync {} }

    // MARK: Drawing it again

    /// Whether there is a file for one of these panes.
    func hasHistory(ofAny panes: [String]) -> Bool {
        panes.contains { FileManager.default.fileExists(atPath: file($0).path) }
    }

    /// Hands over a pane's history bit by bit, to feed to its terminal, until
    /// `feed` returns false. Nil when there is none. The result is for a
    /// background thread.
    func replay(_ pane: String) -> (@Sendable (_ feed: (ArraySlice<UInt8>) -> Bool) -> Void)? {
        let url = file(pane)
        guard Self.header(of: url)?.isCurrent == true else { return nil }
        return { feed in
            guard let file = try? FileHandle(forReadingFrom: url) else { return }
            defer { try? file.close() }
            guard (try? file.seek(toOffset: Self.length(ofHeaderIn: file))) != nil else { return }
            // Blank lines at the end wait for what comes after them, and are left
            // out when nothing does: many prompts start with one of their own.
            var held: [UInt8] = []
            var last: UInt8 = 10
            while let data = try? file.read(upToCount: 64 * 1024), !data.isEmpty {
                let bytes = held + data
                let end = (bytes.lastIndex { $0 != 10 && $0 != 13 } ?? -1) + 1
                held = Array(bytes[end...])
                guard end > 0 else { continue }
                last = bytes[end - 1]
                guard feed(bytes[..<end]) else { return }
            }
            guard last != 10 else { return }
            // Cancels a sequence that a crash cut off.
            _ = feed(Array((held.isEmpty ? "\u{18}" : "").utf8 + Array("\u{1b}[0m\r\n".utf8))[...])
        }
    }

    // MARK: Files

    private static let fileExtension = "history"
    private func file(_ pane: String) -> URL {
        folder.appendingPathComponent(pane).appendingPathExtension(Self.fileExtension)
    }

    private static let header = Data("{\"version\":\(FileFormat.history.currentVersion)}\n".utf8)

    private static func length(ofHeaderIn file: FileHandle) -> UInt64 {
        try? file.seek(toOffset: 0)
        let start = (try? file.read(upToCount: 200)) ?? Data()
        return UInt64(start.firstIndex(of: 10).map { $0 + 1 } ?? start.count)
    }

    /// The state of the version in a file, or nil when there is no file.
    private static func header(of url: URL) -> FileFormat.Status? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        let length = length(ofHeaderIn: file)
        try? file.seek(toOffset: 0)
        return FileFormat.history.read(try? file.read(upToCount: Int(length))).status
    }
}

/// Whether the user wants the history saved, as the config file last said it.
/// While the file has a mistake in it, that is not known, and nothing changes.
@MainActor
final class HistorySetting {
    private(set) var isOn = false
    private let store: TerminalHistoryStore
    private let delay: Duration
    /// Turned off, and what was saved is not deleted yet.
    private var hasToDelete = false
    private var deletion: Task<Void, Never>?

    /// An editor may take the file away for a moment as it saves, which reads
    /// as off, too. So what was saved is deleted after `delay`.
    init(store: TerminalHistoryStore, delay: Duration = .seconds(2)) {
        self.store = store
        self.delay = delay
    }

    /// The setting at launch. With a mistake in the file, what is on disk tells.
    func start(with appearance: Appearance) {
        isOn = appearance.fileIsBroken ? store.isInUse : appearance.savesScrollback
    }

    /// Follows a change of the settings. True when saving was turned on by it.
    func changed(to appearance: Appearance) -> Bool {
        deletion?.cancel()
        deletion = nil
        guard !appearance.fileIsBroken else { return false }
        let wasOn = isOn
        isOn = appearance.savesScrollback
        hasToDelete = !isOn && (wasOn || hasToDelete)
        if hasToDelete {
            deletion = Task { [weak self, delay] in
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { self?.delete() }
            }
        }
        return isOn && !wasOn
    }

    private func delete() {
        deletion = nil
        hasToDelete = false
        store.removeAll()
    }

    /// The last save, and the deletion when that is still to come.
    func quit(saving sources: [TerminalHistoryStore.Source]) {
        if deletion != nil {
            deletion?.cancel()
            delete()
        }
        store.saveForQuit(isOn ? sources : [])
    }
}

extension FileFormat.Status {
    fileprivate var isCurrent: Bool { self == .current }
}
