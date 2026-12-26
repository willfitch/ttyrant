import Foundation
import TTYrantKit

/// A config file that is read at start, read again whenever something else
/// changes it, and written when the app changes it. Only the user can read it.
@MainActor
final class WatchedFile {
    let url: URL
    let format: FileFormat
    private let onChange: (Data?) -> Void

    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var reloadPending = false
    private var pendingWrite: Data?
    private var lastWritten: Data?
    /// False while the file is one this build must not save over, such as
    /// one a newer build wrote: changes then last until the app quits.
    private var canWrite = true

    /// `onChange` gets the file's contents at the current version and
    /// without the version field, or nil when there is no file.
    init(url: URL, format: FileFormat, onChange: @escaping (Data?) -> Void) {
        self.url = url
        self.format = format
        self.onChange = onChange
    }

    func start() {
        let directory = url.deletingLastPathComponent()
        try? PrivateFiles.createFolder(at: directory)
        // Saved by an earlier build or by an editor, it may be open to every account.
        try? PrivateFiles.restrict(url)
        // Editors that save by replacing the file change the directory, not the file.
        directorySource = watch(directory.path, events: [.write])
        reload()
    }

    /// Stops watching, and leaves out what was not saved yet.
    func stop() {
        pendingWrite = nil
        directorySource?.cancel()
        fileSource?.cancel()
        directorySource = nil
        fileSource = nil
    }

    /// Creates the file when there is none, so there is something to open.
    func ensureExists(initial: Data) {
        flush()
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? PrivateFiles.write(format.stamped(initial), to: url)
    }

    /// Saves soon. A run of edits, such as dragging in a color picker, is one save.
    func write(_ data: Data) {
        let scheduled = pendingWrite != nil
        pendingWrite = data
        guard !scheduled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    func flush() {
        guard let data = pendingWrite else { return }
        pendingWrite = nil
        guard canWrite else { return }
        save(format.stamped(data))
    }

    private func save(_ stamped: Data) {
        lastWritten = stamped
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            // Deleted since the start, and the watch on it went with it.
            try? PrivateFiles.createFolder(at: directory)
            directorySource?.cancel()
            directorySource = watch(directory.path, events: [.write])
        }
        try? PrivateFiles.write(stamped, to: url)
    }

    private func reload() {
        reloadPending = false
        // The file may be a new one after a save, so watch it again each time.
        fileSource?.cancel()
        fileSource = watch(url.path, events: [.write, .extend, .delete, .rename])

        let data = try? Data(contentsOf: url)
        // Our own save coming back, or an older state than what is about to be saved.
        guard pendingWrite == nil, data == nil || data != lastWritten else { return }
        lastWritten = nil

        let read = format.read(data)
        canWrite = read.status.allowsWriting
        switch read.status {
        case .current, .notAnObject:
            break
        case .upgraded(let from):
            // Saved at the current version once, with the original kept beside it.
            if let data, let body = read.body {
                do {
                    try format.keepOriginal(data, of: url, version: from)
                    save(format.stamped(body))
                } catch {
                    canWrite = false
                    NSLog("Could not keep a copy of the \(format.name) file at version \(from), so it is not upgraded: \(error)")
                }
            }
        case .newer(let version):
            NSLog("The \(format.name) file is at version \(version), newer than this build's \(format.currentVersion): changes made here are not saved to it")
        case .unknownVersion:
            NSLog("The \(format.name) file's version is not a whole number from 1 up: changes made here are not saved to it")
        case .failed(let from, let reason):
            NSLog("The \(format.name) file could not be upgraded from version \(from): \(reason). Changes made here are not saved to it")
        }
        onChange(read.body)
    }

    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    private func watch(_ path: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleReload() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }
}
