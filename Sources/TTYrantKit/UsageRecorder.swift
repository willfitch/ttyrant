import Foundation

/// Keeps the `UsageIndex`: reads what the transcripts have gained, takes in
/// what the hooks say, and saves both in one file. The counts and how far
/// each transcript was read are saved together, so nothing is counted twice
/// or missed however the app ends.
public final class UsageRecorder: @unchecked Sendable {
    private let file: URL
    private let transcripts: URL

    /// Guards what follows. Held for moments only, never while reading.
    private let lock = NSLock()
    private var index = UsageIndex()
    private var isLoaded = false
    /// Whether this build may save over the file.
    private var isWritable = true
    private var isChanged = false

    /// Held while loading, reading transcripts' marks or writing the file.
    private let saveLock = NSLock()
    private let refreshLock = NSLock()

    public static let standardFile = ShellIntegration.standard.root.appendingPathComponent("usage.json")
    public static let standardTranscripts = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/projects")

    /// How often a long read of the transcripts saves what it has so far.
    private static let saveInterval: TimeInterval = 30
    /// How long after its last reply a deleted transcript's mark is kept, in
    /// case the file comes back.
    private static let markAge: TimeInterval = 60 * 24 * 3600

    public init(file: URL = standardFile, transcripts: URL = standardTranscripts) {
        self.file = file
        self.transcripts = transcripts
    }

    /// The index as it stands. Reads the file the first time.
    public func current() -> UsageIndex {
        load()
        return lock.withLock { index }
    }

    public func add(_ time: SessionTime, session: String, directory: String?, at date: Date) {
        lock.withLock {
            index.add(time, session: session, directory: directory, day: UsageIndex.day(date))
            isChanged = true
        }
    }

    public func add(_ span: SessionClock.Span) {
        lock.withLock {
            index.add(span)
            isChanged = true
        }
    }

    // MARK: The file

    private func load() {
        saveLock.withLock { loadLocked() }
    }

    private func loadLocked() {
        guard !lock.withLock({ isLoaded }) else { return }
        var loaded = UsageIndex()
        var writable = true
        if FileManager.default.fileExists(atPath: file.path) {
            if (try? Data(contentsOf: file)) == nil {
                writable = false
            } else if let read = try? UsageIndex.format.upgradeInPlace(at: file), read.status.allowsWriting {
                if let saved = read.body.flatMap({ try? JSONDecoder().decode(UsageIndex.self, from: $0) }) {
                    loaded = saved
                } else {
                    // Damaged. Start over, but keep what there is of the past.
                    let aside = file.appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970))")
                    writable = (try? FileManager.default.moveItem(at: file, to: aside)) != nil
                    NSLog("Could not read the usage in \(file.path); starting over")
                }
            } else {
                writable = false
            }
        }
        lock.withLock {
            loaded.add(timesIn: index)
            index = loaded
            isWritable = writable
            isLoaded = true
        }
    }

    /// Writes the index if it has changed. A file a newer build wrote is
    /// left alone.
    public func save() {
        saveLock.withLock {
            loadLocked()
            let changed: UsageIndex? = lock.withLock {
                guard isWritable, isChanged else { return nil }
                isChanged = false
                return index
            }
            guard let changed else { return }
            do {
                guard UsageIndex.format.allowsWriting(over: try? Data(contentsOf: file)) else {
                    lock.withLock { isWritable = false }
                    return
                }
                try PrivateFiles.createFolder(at: file.deletingLastPathComponent())
                try PrivateFiles.write(UsageIndex.format.stamped(JSONEncoder().encode(changed)), to: file)
            } catch {
                lock.withLock { isChanged = true }
                NSLog("Could not save the usage by day: \(error)")
            }
        }
    }

    // MARK: The transcripts

    private struct Transcript {
        var path: String
        var session: String
        /// The session's own transcript, when this is a subagent's.
        var parent: String?
        var size: UInt64
        var created: Date
    }

    /// Reads what every transcript has gained since the last time, and
    /// saves. Takes a while the first time: call it in the background. Stops
    /// early, with what it has, when its task is canceled.
    public func refresh() {
        refreshLock.withLock {
            load()
            guard lock.withLock({ isWritable }), let found = findTranscripts() else { return }
            var ids: (path: String, ids: Set<String>)?
            var saved = Date()
            for transcript in found {
                if Task.isCancelled { break }
                read(transcript, ids: &ids)
                if Date().timeIntervalSince(saved) > Self.saveInterval {
                    save()
                    saved = Date()
                }
            }
            dropMarks(found: Set(found.map(\.path)))
            save()
        }
    }

    /// Every transcript, the oldest first, so a fork comes after what it was
    /// forked from; nil when Claude's folder cannot be read.
    private func findTranscripts() -> [Transcript]? {
        let manager = FileManager.default
        guard let projects = try? manager.contentsOfDirectory(at: transcripts, includingPropertiesForKeys: nil) else {
            return nil
        }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .creationDateKey, .isRegularFileKey]
        var found: [Transcript] = []
        for project in projects {
            guard let files = manager.enumerator(at: project, includingPropertiesForKeys: Array(keys)) else { continue }
            let depth = project.standardizedFileURL.pathComponents.count
            for case let url as URL in files where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
                // `<session>.jsonl`, or `<session>/subagents/…/agent-<id>.jsonl`.
                let parts = url.standardizedFileURL.pathComponents.dropFirst(depth)
                guard let top = parts.first else { continue }
                var transcript = Transcript(
                    path: url.path, session: url.deletingPathExtension().lastPathComponent,
                    size: UInt64(values.fileSize ?? 0), created: values.creationDate ?? .distantPast)
                if parts.count > 1 {
                    guard parts.dropFirst().first == "subagents", url.lastPathComponent.hasPrefix("agent-") else { continue }
                    transcript.session = top
                    transcript.parent = project.appendingPathComponent("\(top).jsonl").path
                }
                found.append(transcript)
            }
        }
        return found.sorted { ($0.created, $0.path) < ($1.created, $1.path) }
    }

    private func read(_ transcript: Transcript, ids: inout (path: String, ids: Set<String>)?) {
        let (known, hasProject) = lock.withLock { (index.files[transcript.path], index.projects[transcript.session] != nil) }
        var mark = known ?? UsageIndex.Mark()
        guard transcript.size != mark.offset else { return }
        if transcript.size < mark.offset {
            // Written over. What was counted stays, and is not counted again.
            mark.countedThrough = mark.last
            mark.offset = 0
        }
        if known == nil, transcript.parent == nil || !hasProject {
            let directory = transcript.parent.flatMap(TranscriptStart.directory) ?? TranscriptStart.directory(transcript: transcript.path)
            if let directory { lock.withLock { index.projects[transcript.session] = directory } }
        }
        var copied = Set<String>()
        for path in mark.copies ?? [] { copied.formUnion(Self.replyIDs(in: path, last: &ids)) }

        var lines = TranscriptLines(path: transcript.path, from: mark.offset)
        var isMore = true
        while isMore, !Task.isCancelled {
            autoreleasepool {
                guard let next = lines.next() else {
                    isMore = false
                    return
                }
                let records = next.compactMap(ReplyRecord.init)
                if mark.first == nil, let first = records.lazy.compactMap(\.reply).first?.id {
                    mark.first = first
                    let origins = transcript.parent.map { [$0] }
                        ?? lock.withLock { index.files.filter { $0.value.first == first && $0.key != transcript.path }.map(\.key) }
                    for path in origins.sorted() {
                        let replies = Self.replyIDs(in: path, last: &ids)
                        guard replies.contains(first) else { continue }
                        mark.copies = (mark.copies ?? []) + [path]
                        copied.formUnion(replies)
                    }
                }
                mark.offset = lines.end
                lock.withLock {
                    for record in records {
                        index.count(
                            record, session: transcript.session, isSubagent: transcript.parent != nil, mark: &mark,
                            copied: copied)
                    }
                    index.files[transcript.path] = mark
                    isChanged = true
                }
            }
        }
    }

    /// The ids of a transcript's replies. The last ones read are kept: a
    /// session's subagents come one after another.
    private static func replyIDs(in path: String, last: inout (path: String, ids: Set<String>)?) -> Set<String> {
        if let last, last.path == path { return last.ids }
        var reader = TokenReader(path: path)
        autoreleasepool { reader.read() }
        let ids = Set(reader.tokens?.replies.map(\.id) ?? [])
        last = (path, ids)
        return ids
    }

    /// Forgets how far the transcripts long gone were read.
    private func dropMarks(found: Set<String>) {
        let cutoff = UsageIndex.day(Date().addingTimeInterval(-Self.markAge))
        lock.withLock {
            let gone = index.files.filter { !found.contains($0.key) && ($0.value.last ?? "") < cutoff }.map(\.key)
            guard !gone.isEmpty else { return }
            for path in gone { index.files[path] = nil }
            isChanged = true
        }
    }
}
