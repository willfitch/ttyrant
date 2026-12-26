import Foundation
import os

/// GitHub's `gh` tool, whose sign-in is used by those who are not signed in
/// to GitHub in TTYrant.
public struct GitHubCLI: Sendable {
    /// How `gh` stands, and so whether its sign-in can be used.
    public enum Standing: String, Equatable, Sendable {
        case missing, signedOut, ready
        /// It is there, but GitHub did not answer, so nothing is known of
        /// its sign-in.
        case unreachable

        /// The command that puts it right, when one does.
        public var remedy: String? {
            switch self {
            case .missing: "brew install gh"
            case .signedOut: "gh auth login"
            case .ready, .unreachable: nil
            }
        }
    }

    /// The folders `gh` is looked for in, in order.
    public let places: [String]
    /// How long a `gh` is waited for, in seconds. It is never ended for
    /// taking longer: it may be renewing the user's sign-in, which is lost
    /// when that is cut short.
    private let patience: Double
    /// Shared by all copies.
    private let runs = Runs()

    public init(places: [String], patience: Double = 10) {
        self.places = places
        self.patience = patience
    }

    /// The user's own: an app started from the Dock has no `PATH` of theirs
    /// to look in. A debug build looks only in `TTYRANT_GH_DIR` when that is
    /// set, so a missing `gh` can be tried on a machine that has one.
    public static let standard: GitHubCLI = {
        let environment = ProcessInfo.processInfo.environment
        #if DEBUG
        if let only = environment["TTYRANT_GH_DIR"] { return GitHubCLI(places: [only]) }
        #endif
        return GitHubCLI(
            places: ["/opt/homebrew/bin", "/usr/local/bin"]
                + (environment["PATH"] ?? "").split(separator: ":").map(String.init))
    }()

    /// Where `gh` is. Looked up each time: it may be installed while the app runs.
    public var tool: String? {
        places.map { $0 + "/gh" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Asks GitHub who is signed in. Not `gh auth status`: that calls the
    /// token invalid when the network is away. Blocking, over the network,
    /// for ten seconds at most.
    public func standing() -> Standing {
        guard tool != nil else { return .missing }
        guard let ran = run(["api", "user", "--hostname", "github.com", "--silent"], in: NSHomeDirectory(), withErrors: true)
        else { return .unreachable }
        switch ran.status {
        case 0: return .ready
        // What `gh` exits with when it has no token at all.
        case 4: return .signedOut
        // A token that has expired or was revoked.
        default: return String(decoding: ran.output, as: UTF8.self).contains("HTTP 401") ? .signedOut : .unreachable
        }
    }

    /// The token `gh` is signed in to github.com with, without asking GitHub
    /// whether it is still good. All who ask while a `gh` is at it get the
    /// answer of that one. Blocking, for ten seconds at most, and not at all
    /// while one that has had its ten seconds is still running.
    public func token() -> String? {
        let run = runs.shared { [self] ended in
            start(["auth", "token", "--hostname", "github.com"], in: NSHomeDirectory(), ended: ended)
        }
        guard let ran = run?.wait(), ran.status == 0 else { return nil }
        let token = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Runs `gh`, and waits for it for ten seconds at most. Nil when it had
    /// not ended by then, when it could not be started, and when too many
    /// that nobody waits for any more are still running.
    /// `withErrors` adds what it printed as errors to the output.
    func run(_ arguments: [String], in directory: String, withErrors: Bool = false) -> (status: Int32, output: Data)? {
        runs.another { [self] ended in start(arguments, in: directory, withErrors: withErrors, ended: ended) }?.wait()
    }

    /// Starts `gh`. `ended` is called once it has ended, before those who
    /// wait for it go on; never when it could not be started.
    private func start(
        _ arguments: [String], in directory: String, withErrors: Bool = false, ended: @escaping @Sendable () -> Void
    ) -> Run? {
        guard let tool else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // Nobody is there to answer a question.
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["NO_COLOR"] = "1"
        // `gh` runs git, which must be found too.
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = withErrors ? output : FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        guard (try? process.run()) != nil else { return nil }
        let run = Run(patience: patience)
        // Read to the end also when nobody waits any more: a full pipe would
        // hold `gh` up. On a thread of its own, as that may take forever.
        Thread.detachNewThread {
            let data = output.fileHandleForReading.readDataToEndOfFile()
            exit.wait()
            ended()
            run.end(process.terminationStatus, data)
        }
        return run
    }

    /// A `gh` that was started.
    private final class Run: Sendable {
        private let deadline: DispatchTime
        private let running = DispatchGroup()
        private let result = OSAllocatedUnfairLock<(status: Int32, output: Data)?>(initialState: nil)

        init(patience: Double) {
            deadline = .now() + patience
            running.enter()
        }

        var isOverdue: Bool { deadline <= .now() }

        func end(_ status: Int32, _ output: Data) {
            result.withLock { $0 = (status, output) }
            running.leave()
        }

        /// What came of it; nil when it has not ended by its deadline.
        func wait() -> (status: Int32, output: Data)? {
            _ = running.wait(timeout: deadline)
            return result.withLock { $0 }
        }
    }

    /// Those that are running, so that ones that hang do not pile up.
    private final class Runs: Sendable {
        /// How many may be overdue before no other is started. More than
        /// one, so that one that hangs does not end all lookups.
        private static let mostOverdue = 4

        private struct State {
            var shared: Run?
            var others: [UUID: Run] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        /// The one that is running, or else a new one.
        func shared(_ start: @Sendable (_ ended: @escaping @Sendable () -> Void) -> Run?) -> Run? {
            state.withLock { state in
                if let run = state.shared { return run }
                // One that ends at once waits here for the lock.
                state.shared = start { self.state.withLock { $0.shared = nil } }
                return state.shared
            }
        }

        /// A new one; nil when too many are overdue.
        func another(_ start: @Sendable (_ ended: @escaping @Sendable () -> Void) -> Run?) -> Run? {
            state.withLock { state in
                guard state.others.values.count(where: \.isOverdue) < Self.mostOverdue else { return nil }
                let id = UUID()
                let run = start { self.state.withLock { $0.others[id] = nil } }
                state.others[id] = run
                return run
            }
        }
    }
}
