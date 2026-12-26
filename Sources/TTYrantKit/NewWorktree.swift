import Foundation

/// Making a working tree for a new agent: a new branch in a new directory
/// beside the repository, never a change to a checkout that exists.
public enum NewWorktree {
    /// Where a branch's working tree goes by default: beside the main one,
    /// named by the repository and the branch (`feature/12-do-it` gives
    /// `repo-feature-12-do-it`: a slash would make directories inside one
    /// another). With a `parent`, it goes in there instead, under the same name.
    public static func directory(forBranch branch: String, mainWorktree: String, in parent: String? = nil) -> String {
        let main = URL(fileURLWithPath: mainWorktree, isDirectory: true)
        let place = parent.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? main.deletingLastPathComponent()
        let name = "\(main.lastPathComponent)-\(branch.replacingOccurrences(of: "/", with: "-"))"
        return place.appendingPathComponent(name).path
    }

    /// The main working tree of the repository `directory` is in, whichever of
    /// its working trees that is; nil outside a repository. Blocking.
    public static func mainWorktree(of directory: String) -> String? {
        guard Git.run(["rev-parse", "--show-toplevel"], in: directory) != nil,
            let listed = Git.run(["worktree", "list", "--porcelain", "-z"], in: directory)
        else { return nil }
        return GitWorktree.list(listed).first { !$0.isBare }?.path
    }

    /// What a new branch starts from: the remote's default branch when the
    /// repository has one, and otherwise wherever it is now.
    public static func base(in repository: String) -> String {
        let remote = Git.run(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], in: repository)
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let remote, !remote.isEmpty { return remote }
        return "HEAD"
    }

    /// Makes the branch and its working tree. Returns what git said when it
    /// refused, and nil when it is done. Blocking.
    ///
    /// A base on the remote is fetched first, so the branch starts from what
    /// the remote has now; a fetch that fails or takes too long is let go,
    /// and the branch starts from what is known here.
    public static func create(branch: String, at path: String, from base: String, in repository: String) -> String? {
        let branch = branch.trimmingCharacters(in: .whitespaces)
        guard !branch.isEmpty else { return "Give the branch a name." }
        guard !path.isEmpty else { return "Give the working tree a directory." }
        guard !FileManager.default.fileExists(atPath: path) else { return "\(path) already exists." }
        if base.hasPrefix("origin/") {
            _ = Git.change(["fetch", "--quiet", "origin", String(base.dropFirst("origin/".count))], in: repository, limit: 20)
        }
        let result = Git.change(["worktree", "add", "-b", branch, path, base], in: repository, limit: 60)
        guard result.status != 0 else { return nil }
        let said = result.errors.trimmingCharacters(in: .whitespacesAndNewlines)
        return said.isEmpty ? "git worktree add failed." : said
    }
}

extension Git {
    /// Runs a git command that may write, and keeps what it complained of.
    static func change(
        _ arguments: [String], in directory: String, limit: TimeInterval, environment extra: [String: String] = [:]
    ) -> (status: Int32, errors: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        // Nobody is there to answer a question.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(extra) { $1 }
        process.environment = environment
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        do {
            try process.run()
        } catch {
            return (-1, "Could not run git: \(error.localizedDescription)")
        }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: deadline)
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        deadline.cancel()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
