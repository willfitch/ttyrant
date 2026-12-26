import Foundation

/// One file's change as git prints it, read into lines that can be drawn.
public struct GitDiff: Equatable, Sendable {
    public struct Line: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            /// A hunk's `@@` line.
            case hunk
            case context
            case added
            case deleted
            /// Something said about the change, not part of it: a binary
            /// file, a missing newline, a diff cut short.
            case note
        }

        public let id: Int
        public var kind: Kind
        public var text: String
        /// The line's number in the old file and in the new one.
        public var old: Int?
        public var new: Int?

        public init(id: Int, kind: Kind, text: String, old: Int? = nil, new: Int? = nil) {
            self.id = id
            self.kind = kind
            self.text = text
            self.old = old
            self.new = new
        }
    }

    public var lines: [Line] = []
    public var added = 0
    public var deleted = 0

    /// The most lines kept. A longer diff is cut, and says so.
    public static let limit = 4000

    public init() {}

    /// Reads `git diff` output for one file. The lines before the first hunk
    /// name the file and its modes; of those only what says more than the
    /// file's name is kept.
    public init(_ output: Data) { self.init(output, limit: Self.limit) }

    public init(_ output: Data, limit: Int) {
        var old = 0
        var new = 0
        var inHunk = false
        func append(_ kind: Line.Kind, _ text: String, old: Int? = nil, new: Int? = nil) {
            lines.append(Line(id: lines.count, kind: kind, text: text, old: old, new: new))
        }
        let text = String(decoding: output, as: UTF8.self)
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if lines.count >= limit {
                append(.note, "The rest is not shown: the diff is longer than \(limit) lines.")
                break
            }
            let line = raw.hasSuffix("\r") ? raw.dropLast() : raw
            if line.hasPrefix("@@") {
                inHunk = true
                (old, new) = Self.starts(ofHunk: line)
                append(.hunk, String(line))
            } else if !inHunk {
                let noted = ["Binary files", "new file mode", "deleted file mode", "old mode", "new mode", "rename "]
                if noted.contains(where: line.hasPrefix) { append(.note, String(line)) }
            } else if line.hasPrefix("+") {
                append(.added, String(line.dropFirst()), new: new)
                new += 1
                added += 1
            } else if line.hasPrefix("-") {
                append(.deleted, String(line.dropFirst()), old: old)
                old += 1
                deleted += 1
            } else if line.hasPrefix(" ") {
                append(.context, String(line.dropFirst()), old: old, new: new)
                old += 1
                new += 1
            } else if line.hasPrefix("\\") {
                append(.note, String(line.dropFirst(2)))
            } else if line.hasPrefix("diff --git") {
                // Another file's change follows, as when a rename is asked by both names.
                inHunk = false
            }
        }
    }

    /// What changed between two texts, line by line, as git would show it. A
    /// hunk's line says where it starts in the new text, in plain words.
    public init(from old: String, to new: String, contextLines: Int = 3) {
        func split(_ text: String) -> [String] {
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.last == "" { lines.removeLast() }
            return lines
        }
        let (old, new) = (split(old), split(new))
        var isRemoved = Array(repeating: false, count: old.count)
        var isInserted = Array(repeating: false, count: new.count)
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): isRemoved[offset] = true
            case .insert(let offset, _, _): isInserted[offset] = true
            }
        }
        var all: [Line] = []
        var (a, b) = (0, 0)
        while a < old.count || b < new.count {
            if a < old.count, isRemoved[a] {
                all.append(Line(id: 0, kind: .deleted, text: old[a], old: a + 1, new: nil))
                a += 1
            } else if b < new.count, isInserted[b] {
                all.append(Line(id: 0, kind: .added, text: new[b], old: nil, new: b + 1))
                b += 1
            } else {
                all.append(Line(id: 0, kind: .context, text: new[b], old: a + 1, new: b + 1))
                a += 1
                b += 1
            }
        }
        var isShown = Array(repeating: false, count: all.count)
        for (place, line) in all.enumerated() where line.kind != .context {
            for near in max(0, place - contextLines)...min(all.count - 1, place + contextLines) { isShown[near] = true }
        }
        func append(_ line: Line) {
            lines.append(Line(id: lines.count, kind: line.kind, text: line.text, old: line.old, new: line.new))
        }
        for (place, line) in all.enumerated() where isShown[place] {
            if place == 0 || !isShown[place - 1] {
                let start = all[place...].lazy.compactMap(\.new).first ?? max(new.count, 1)
                append(Line(id: 0, kind: .hunk, text: "Line \(start)", old: nil, new: nil))
            }
            append(line)
            if line.kind == .added { added += 1 }
            if line.kind == .deleted { deleted += 1 }
        }
    }

    /// Where a hunk starts in the old file and the new: `@@ -12,7 +14,9 @@`.
    static func starts(ofHunk line: Substring) -> (old: Int, new: Int) {
        var old = 0
        var new = 0
        for word in line.split(separator: " ").prefix(3) {
            let number = Int(word.dropFirst().split(separator: ",").first ?? "") ?? 0
            if word.hasPrefix("-") { old = number } else if word.hasPrefix("+") { new = number }
        }
        return (old, new)
    }

    /// How a diff is asked for, beyond which file.
    public struct Options: Equatable, Sendable {
        /// The unchanged lines shown around each change.
        public var contextLines = 3
        /// Whether changes only to whitespace are left out.
        public var ignoresWhitespace = false

        public init(contextLines: Int = 3, ignoresWhitespace: Bool = false) {
            self.contextLines = contextLines
            self.ignoresWhitespace = ignoresWhitespace
        }
    }

    /// The git command that prints a file's change: the one in the index
    /// when `staged`, otherwise the one in the working tree. An untracked
    /// file is shown whole, as an addition.
    public static func arguments(for file: GitFile, staged: Bool, options: Options = Options()) -> [String] {
        var common = ["diff", "--no-color", "--no-ext-diff", "-U\(max(0, options.contextLines))"]
        if options.ignoresWhitespace { common.append("-w") }
        if staged {
            return common + ["--cached", "-M", "--"] + [file.originalPath, file.path].compactMap { $0 }
        }
        if file.isUntracked { return common + ["--no-index", "--", "/dev/null", file.path] }
        return common + ["--", file.path]
    }

    /// Loads a file's change. Nil when git could not be asked.
    public static func load(_ file: GitFile, staged: Bool, options: Options = Options(), in root: String) -> GitDiff? {
        // Comparing with no index, git exits 1 when the files differ.
        Git.run(arguments(for: file, staged: staged, options: options), in: root, accepting: [0, 1]).map(GitDiff.init)
    }
}

extension Git {
    /// Runs a git command that changes the repository. Returns what git
    /// said when it refused, and nil when it did as asked.
    public static func change(_ arguments: [String], in directory: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        do {
            try process.run()
        } catch {
            return "Could not run git: \(error.localizedDescription)"
        }
        let said = errors.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        guard process.terminationStatus != 0 else { return nil }
        let text = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "git \(arguments.first ?? "") failed." : text
    }

    /// Commits what is in the index. Returns what git or one of its hooks
    /// said when it refused, and nil when the commit is made. Blocking, for
    /// as long as the hooks take.
    ///
    /// Hooks and signing run as they would from a shell, with one
    /// difference: an app started from the Dock has only the system's
    /// `PATH`, so the usual places for installed tools are added to it.
    ///
    /// With `amend`, the last commit is replaced by one with this message and
    /// what is staged added to it; nothing need be staged, to only reword it.
    public static func commit(message: String, amend: Bool = false, in root: String) -> String? {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return "Give the commit a message." }
        if amend {
            guard run(["rev-parse", "--verify", "-q", "HEAD"], in: root) != nil else {
                return "There is no commit to amend yet."
            }
        } else {
            guard run(["diff", "--cached", "--quiet"], in: root, accepting: [1]) != nil else {
                return "Nothing is staged."
            }
        }
        // No editor is ever opened: the message is here.
        let result = change(
            ["commit", "--quiet"] + (amend ? ["--amend"] : []) + ["-m", message], in: root, limit: 300,
            environment: ["PATH": toolPath, "GIT_EDITOR": "true"])
        guard result.status != 0 else { return nil }
        let said = result.errors.trimmingCharacters(in: .whitespacesAndNewlines)
        return said.isEmpty ? "git commit failed." : said
    }

    /// The full message of the last commit, for amending it. Nil before the first commit.
    public static func lastCommitMessage(in root: String) -> String? {
        run(["log", "-1", "--format=%B"], in: root).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Throws away files' changes in the working tree. A tracked file goes back
    /// to what is in the index, so what is staged stays; an untracked one is
    /// moved to the Trash, never deleted. Conflicted files are left alone.
    /// Returns what went wrong, and nil when done.
    /// `trash` moves a file to the Trash; tests give their own.
    public static func discard(
        _ files: [GitFile], in root: String,
        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) -> String? {
        let files = files.filter { !$0.isConflicted && $0.unstaged != nil }
        for file in files where file.isUntracked {
            let url = URL(fileURLWithPath: root).appendingPathComponent(file.path)
            do {
                try trash(url)
            } catch {
                return "Could not move \(file.path) to the Trash: \(error.localizedDescription)"
            }
        }
        let tracked = files.filter { !$0.isUntracked }.map(\.path)
        guard !tracked.isEmpty else { return nil }
        return change(["restore", "--worktree", "--"] + tracked, in: root)
    }

    /// Puts files' changes in the index: additions, edits and deletions.
    public static func stage(_ files: [GitFile], in root: String) -> String? {
        guard !files.isEmpty else { return nil }
        return change(["add", "-A", "--"] + files.map(\.path), in: root)
    }

    /// Takes files' changes back out of the index, leaving the working tree
    /// as it is.
    public static func unstage(_ files: [GitFile], in root: String) -> String? {
        guard !files.isEmpty else { return nil }
        // A renamed file is in the index under both names.
        let paths = files.flatMap { [$0.originalPath, $0.path].compactMap { $0 } }
        // Before the first commit there is no HEAD to restore from.
        let hasHead = run(["rev-parse", "--verify", "-q", "HEAD"], in: root) != nil
        return change((hasHead ? ["restore", "--staged", "--"] : ["rm", "--cached", "-r", "-q", "--"]) + paths, in: root)
    }
}
