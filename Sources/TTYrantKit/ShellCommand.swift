import Foundation

/// A shell command a keybinding runs: out of sight, or in a new pane.
///
/// In the keybindings file it is `{"run": "open ."}`, which runs in the
/// background, or `{"run": "lazygit", "in": "splitRight"}`, which opens a pane
/// and types the command into its shell.
public struct ShellCommand: Equatable, Sendable {
    public enum Place: String, CaseIterable, Sendable {
        /// Out of sight, in the active pane's directory. Only a failure is shown.
        case background
        case tab
        case splitRight
        case splitDown

        public var title: String {
            switch self {
            case .background: "In the Background"
            case .tab: "In a New Tab"
            case .splitRight: "In a Split to the Right"
            case .splitDown: "In a Split Below"
            }
        }
    }

    public var command: String
    public var place: Place

    public init(_ command: String, in place: Place = .background) {
        self.command = command
        self.place = place
    }

    /// How a background run ended.
    public struct Outcome: Equatable, Sendable {
        public var status: Int32
        /// The last lines the command wrote to its error output, for a failure.
        public var errorTail: String

        public var succeeded: Bool { status == 0 }
    }

    /// The most of a failed command's error output kept for showing.
    static let errorTailLines = 8

    /// Runs the command in the user's shell, as a login shell so the `PATH`
    /// is the one their terminals have, with no terminal and no input.
    /// Blocks until it ends: call it off the main thread.
    public func runInBackground(
        shell: String, directory: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", command]
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true) }
        var environment = environment
        environment["TERM_PROGRAM"] = "ttyrant"
        process.environment = environment
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        let exit = ProcessExit(of: process)
        do {
            try process.run()
        } catch {
            return Outcome(status: -1, errorTail: "Could not start \(shell): \(error.localizedDescription)")
        }
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(Self.errorTailLines)
        return Outcome(status: process.terminationStatus, errorTail: lines.joined(separator: "\n"))
    }
}
