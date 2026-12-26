import Foundation
import TTYrantKit

/// The folder of the user's themes and changes to the built-in ones, read at
/// start and again whenever a file in it changes.
@MainActor
final class ThemeFolder {
    let url: URL
    private let onChange: (ThemeLibrary) -> Void
    private let format = FileFormat.theme
    private var library = ThemeLibrary()
    /// Themes changed here and not saved yet.
    private var pending: [String: Theme] = [:]
    private var folderSource: DispatchSourceFileSystemObject?
    private var fileSources: [DispatchSourceFileSystemObject] = []
    private var reloadPending = false

    init(url: URL, onChange: @escaping (ThemeLibrary) -> Void) {
        self.url = url
        self.onChange = onChange
    }

    func start() {
        try? PrivateFiles.createFolder(at: url)
        // Editors that save by replacing a file change the folder, not the file.
        folderSource = watch(url.path, events: [.write])
        reload()
    }

    func fileURL(of id: String) -> URL { url.appendingPathComponent("\(id).json") }

    /// Saves soon. A run of changes, such as dragging in a color picker, is one save.
    func save(_ theme: Theme) {
        let scheduled = !pending.isEmpty
        pending[theme.id] = theme
        library.set(theme)
        guard !scheduled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    func flush() {
        let themes = pending
        pending = [:]
        for theme in themes.values { saveNow(theme) }
    }

    /// Saves at once. False when the file is not what it should be now.
    @discardableResult
    func saveNow(_ theme: Theme) -> Bool {
        let file = fileURL(of: theme.id)
        guard format.allowsWriting(over: try? Data(contentsOf: file)) else { return false }
        do {
            if let data = theme.encoded() {
                try PrivateFiles.createFolder(at: url)
                try PrivateFiles.write(format.stamped(data), to: file)
            } else if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            NSLog("Could not save the theme \(theme.id): \(error)")
            return false
        }
        library.set(theme)
        return true
    }

    func remove(_ id: String) {
        pending[id] = nil
        library.remove(id)
        try? FileManager.default.removeItem(at: fileURL(of: id))
    }

    private func reload() {
        reloadPending = false
        // What is in memory is newer than the files; saving it brings another reload.
        guard pending.isEmpty else { return }
        fileSources.forEach { $0.cancel() }
        let files = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
        // Each may be a new file after a save, so they are watched again each time.
        fileSources = files.compactMap { watch($0.path, events: [.write, .extend, .delete, .rename]) }

        var bodies: [String: Data] = [:]
        var locked: [String: String] = [:]
        for file in files {
            let id = file.deletingPathExtension().lastPathComponent
            // Gone since it was listed.
            guard let data = try? Data(contentsOf: file) else { continue }
            let read = format.read(data)
            bodies[id] = read.body ?? Data()
            switch read.status {
            case .current, .upgraded, .notAnObject: break
            case .newer: locked[id] = "\(id).json was saved by a newer TTYrant, so it cannot be changed here."
            case .unknownVersion: locked[id] = "\(id).json: version must be a whole number."
            case .failed: locked[id] = "\(id).json could not be brought up to date."
            }
        }
        var updated = ThemeLibrary(files: bodies, previous: library)
        for (id, problem) in locked { updated.lock(id, because: problem) }
        library = updated
        onChange(updated)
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
