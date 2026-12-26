import Foundation

/// What happened to a file, as git's status letters say it.
public enum GitChange: Character, Equatable, Sendable {
    case modified = "M"
    case added = "A"
    case deleted = "D"
    case renamed = "R"
    case copied = "C"
    case typeChanged = "T"
    case untracked = "?"
    case conflicted = "U"
}

/// Lines added and taken away. Nil counts mean a binary file.
public struct GitLines: Equatable, Sendable {
    public var added: Int?
    public var deleted: Int?

    public init(added: Int?, deleted: Int?) {
        self.added = added
        self.deleted = deleted
    }
}

/// One path git has something to say about.
public struct GitFile: Equatable, Sendable {
    /// Relative to the repository's root.
    public var path: String
    /// Where a renamed or copied file came from.
    public var originalPath: String?
    /// The change in the index, waiting to be committed.
    public var staged: GitChange?
    /// The change in the working tree, not yet in the index.
    public var unstaged: GitChange?
    public var isConflicted = false
    public var stagedLines: GitLines?
    public var unstagedLines: GitLines?

    public init(path: String) { self.path = path }

    public var isUntracked: Bool { unstaged == .untracked }
}

/// One working tree of a repository: the main one, or one added with
/// `git worktree add`.
public struct GitWorktree: Equatable, Sendable {
    public var path: String
    /// The branch checked out there, or nil with a detached HEAD.
    public var branch: String?
    public var commit: String?
    public var isBare = false
    public var isLocked = false
    /// True when its directory is gone and git would prune it.
    public var isPrunable = false

    public init(path: String) { self.path = path }

    /// What to call it: the branch, a short commit id, or its directory.
    public var name: String {
        if let branch { return branch }
        if let commit { return String(commit.prefix(7)) }
        return (path as NSString).lastPathComponent
    }

    /// Reads the output of `git worktree list --porcelain -z`.
    public static func list(_ data: Data) -> [GitWorktree] {
        var result: [GitWorktree] = []
        for field in data.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }) {
            let parts = field.split(separator: " ", maxSplits: 1)
            guard let label = parts.first else { continue }
            let value = parts.count > 1 ? String(parts[1]) : ""
            if label == "worktree" {
                result.append(GitWorktree(path: value))
                continue
            }
            guard !result.isEmpty else { continue }
            switch label {
            case "HEAD": result[result.count - 1].commit = value
            case "branch":
                let prefix = "refs/heads/"
                result[result.count - 1].branch = value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
            case "bare": result[result.count - 1].isBare = true
            case "locked": result[result.count - 1].isLocked = true
            case "prunable": result[result.count - 1].isPrunable = true
            default: break
            }
        }
        return result
    }

    /// The path of the working tree a directory is in: the deepest one, as
    /// a working tree may lie inside another.
    public static func path(holding directory: String, among paths: [String]) -> String? {
        paths.filter { (directory + "/").hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }
}

/// A repository as `git status` sees it: where HEAD is and what has changed.
public struct GitStatus: Equatable, Sendable {
    /// The top of the working tree.
    public var root: String
    /// The git directories outside the working tree, as a linked worktree
    /// has them: commits and fetches change files there, not under `root`.
    public var gitDirectories: [String] = []
    /// The branch checked out, or nil with a detached HEAD.
    public var branch: String?
    /// The commit HEAD is at, or nil before the first commit.
    public var commit: String?
    public var upstream: String?
    public var ahead = 0
    public var behind = 0
    public var stashes = 0
    /// The remote's default branch (`origin/main`), when the repository has
    /// one and another branch is checked out: what a rebase goes onto.
    public var base: String?
    /// Commits on `base` that the branch does not have.
    public var behindBase = 0
    /// The upstream and the branch have both moved, and every commit only
    /// the upstream has is in the branch as an equal change: they differ
    /// only by a rebase, so pushing over the upstream loses nothing.
    public var upstreamIsRebasedAway = false
    public var files: [GitFile] = []
    /// Every working tree of the repository that has files, the main one first.
    public var worktrees: [GitWorktree] = []

    public var conflicts: [GitFile] { files.filter(\.isConflicted) }
    public var stagedFiles: [GitFile] { files.filter { $0.staged != nil } }
    /// Tracked files changed in the working tree.
    public var changedFiles: [GitFile] { files.filter { $0.unstaged != nil && !$0.isUntracked } }
    public var untrackedFiles: [GitFile] { files.filter(\.isUntracked) }

    /// What to call where HEAD is: the branch, or a short commit id.
    public var headName: String {
        if let branch { return branch }
        if let commit { return String(commit.prefix(7)) }
        return "no commits"
    }

    /// Everything to watch for changes: the working tree and the git
    /// directories that are not inside it.
    public var watchPaths: [String] { [root] + gitDirectories }

    /// Reads the output of `git status --porcelain=v2 --branch --show-stash -z`,
    /// and of `git diff --numstat -z` without and with `--cached`.
    public init(root: String, porcelain: Data, unstagedNumstat: Data = Data(), stagedNumstat: Data = Data()) {
        self.root = root
        let entries = Self.fields(porcelain)
        var index = 0
        while index < entries.count {
            let entry = entries[index]
            index += 1
            if entry.hasPrefix("# ") {
                readHeader(entry.dropFirst(2))
            } else if entry.hasPrefix("1 ") {
                let parts = entry.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard parts.count == 9 else { continue }
                files.append(Self.tracked(path: String(parts[8]), xy: parts[1]))
            } else if entry.hasPrefix("2 ") {
                let parts = entry.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                guard parts.count == 10 else { continue }
                var file = Self.tracked(path: String(parts[9]), xy: parts[1])
                // The path it came from is the next entry.
                if index < entries.count {
                    file.originalPath = entries[index]
                    index += 1
                }
                files.append(file)
            } else if entry.hasPrefix("u ") {
                let parts = entry.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard parts.count == 11 else { continue }
                var file = GitFile(path: String(parts[10]))
                file.isConflicted = true
                files.append(file)
            } else if entry.hasPrefix("? ") {
                var file = GitFile(path: String(entry.dropFirst(2)))
                file.unstaged = .untracked
                files.append(file)
            }
        }
        let unstaged = Self.numstat(unstagedNumstat)
        let staged = Self.numstat(stagedNumstat)
        for position in files.indices {
            let path = files[position].path
            if files[position].unstaged != nil { files[position].unstagedLines = unstaged[path] }
            if files[position].staged != nil { files[position].stagedLines = staged[path] }
        }
    }

    private mutating func readHeader(_ header: Substring) {
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return }
        let value = parts[1]
        switch parts[0] {
        case "branch.oid": commit = value == "(initial)" ? nil : String(value)
        case "branch.head": branch = value == "(detached)" ? nil : String(value)
        case "branch.upstream": upstream = String(value)
        case "branch.ab":
            for count in value.split(separator: " ") {
                if count.hasPrefix("+") { ahead = Int(count.dropFirst()) ?? 0 }
                if count.hasPrefix("-") { behind = Int(count.dropFirst()) ?? 0 }
            }
        case "stash": stashes = Int(value) ?? 0
        default: break
        }
    }

    private static func tracked(path: String, xy: Substring) -> GitFile {
        var file = GitFile(path: path)
        let letters = Array(xy)
        if letters.count == 2 {
            file.staged = GitChange(rawValue: letters[0])
            file.unstaged = GitChange(rawValue: letters[1])
        }
        return file
    }

    /// The parts of NUL-separated output.
    private static func fields(_ data: Data) -> [String] {
        data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Line counts by path. A renamed file's entry has no path of its own:
    /// the old and the new one follow it.
    private static func numstat(_ data: Data) -> [String: GitLines] {
        var result: [String: GitLines] = [:]
        let entries = fields(data)
        var index = 0
        while index < entries.count {
            let parts = entries[index].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            index += 1
            guard parts.count == 3 else { continue }
            var path = String(parts[2])
            if path.isEmpty {
                guard index + 1 < entries.count else { break }
                path = entries[index + 1]
                index += 2
            }
            result[path] = GitLines(added: Int(parts[0]), deleted: Int(parts[1]))
        }
        return result
    }
}

extension GitStatus {
    /// Asks git about the repository a directory is in. Nil when it is in
    /// none. Runs git and waits for it: not for the main thread. Without
    /// `untracked`, files git does not track are left out.
    public static func load(directory: String, untracked: Bool = true) -> GitStatus? {
        guard
            let found = Git.run(
                ["rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir"],
                in: directory)
        else { return nil }
        let paths = String(decoding: found, as: UTF8.self).split(separator: "\n").map(String.init)
        guard let root = paths.first, !root.isEmpty,
            let porcelain = Git.run(
                ["status", "--porcelain=v2", "--branch", "--show-stash", "-z"] + (untracked ? [] : ["-uno"]), in: root)
        else { return nil }
        var status = GitStatus(
            root: root, porcelain: porcelain,
            unstagedNumstat: Git.run(["diff", "--numstat", "-z"], in: root) ?? Data(),
            stagedNumstat: Git.run(["diff", "--cached", "--numstat", "-z"], in: root) ?? Data())
        for path in paths.dropFirst() where !(path + "/").hasPrefix(root + "/") && !status.gitDirectories.contains(path) {
            status.gitDirectories.append(path)
        }
        if let listed = Git.run(["worktree", "list", "--porcelain", "-z"], in: root) {
            status.worktrees = GitWorktree.list(listed).filter { !$0.isBare }
        }
        status.loadBase()
        return status
    }
}

/// Runs git.
public enum Git {
    /// The system's git: an app started from the Dock has no `PATH` of the
    /// user's to look in.
    public static let executable = "/usr/bin/git"

    /// What a git command printed, or nil when it failed or could not run.
    /// `accepting` names the exit codes that are not failures; `environment`
    /// is added to the process's own.
    public static func run(
        _ arguments: [String], in directory: String, accepting: Set<Int32> = [0], environment extra: [String: String] = [:]
    ) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        // Only looking: never take the index lock from under a git the user
        // or Claude is running, and never write the index, which would also
        // wake our own file watcher.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["LC_ALL"] = "C"
        environment.merge(extra) { _, new in new }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        return accepting.contains(process.terminationStatus) ? data : nil
    }
}

extension GitStatus {
    /// Whether the last commit can be amended without rewriting a commit that
    /// was pushed: there is one, and it is not on the upstream yet. Only a
    /// rebase leads to a forced push; an amend leaves a pushed commit alone.
    public var canAmendLastCommit: Bool {
        commit != nil && !(upstream != nil && ahead == 0)
    }
}

extension GitStatus {
    /// Fills `base`, `behindBase` and `upstreamIsRebasedAway`. Blocking.
    mutating func loadBase() {
        guard let branch else { return }
        let base = NewWorktree.base(in: root)
        if base != "HEAD", base.split(separator: "/").dropFirst().joined(separator: "/") != branch {
            self.base = base
            behindBase = Git.run(["rev-list", "--count", "HEAD..\(base)"], in: root)
                .flatMap { Int(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        }
        if upstream != nil, ahead > 0, behind > 0,
            let cherry = Git.run(["cherry", "HEAD", "@{upstream}"], in: root)
        {
            let lines = String(decoding: cherry, as: UTF8.self).split(separator: "\n")
            upstreamIsRebasedAway = !lines.isEmpty && lines.allSatisfy { $0.hasPrefix("-") }
        }
    }
}
