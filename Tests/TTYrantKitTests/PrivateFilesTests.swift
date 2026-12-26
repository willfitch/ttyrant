import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PrivateFilesTests {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("private-\(UUID().uuidString)")

    private func mode(_ path: String) throws -> Int? {
        try files.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.posixPermissions] as? Int
    }

    /// Everything under `root` that somebody else has any permission for.
    private func open() throws -> [String] {
        try (files.subpathsOfDirectory(atPath: root.path) + [""]).filter { try mode($0).map { $0 & 0o077 != 0 } ?? true }
    }

    @Test func whatIsWrittenIsTheUsersAlone() throws {
        defer { try? files.removeItem(at: root) }
        let file = root.appendingPathComponent("a/b/file.json")
        try PrivateFiles.createFolder(at: file.deletingLastPathComponent())
        for text in ["one", "two"] { try PrivateFiles.write(Data(text.utf8), to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "two")
        #expect(try mode("a") == 0o700 && mode("a/b") == 0o700 && mode("a/b/file.json") == 0o600)
    }

    @Test func whatAnOlderVersionLeftIsShut() throws {
        let outside = files.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        defer { for url in [root, outside] { try? files.removeItem(at: url) } }
        try files.createDirectory(at: root.appendingPathComponent("turns/.hidden"), withIntermediateDirectories: true)
        for (path, mode) in [("turns/a.json", 0o644), ("turns/.hidden/b", 0o666), ("script", 0o755), ("read-only", 0o444)] {
            #expect(files.createFile(
                atPath: root.appendingPathComponent(path).path, contents: nil, attributes: [.posixPermissions: mode]))
        }
        #expect(files.createFile(atPath: outside.path, contents: nil, attributes: [.posixPermissions: 0o644]))
        try files.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)

        PrivateFiles.restrictAll(in: root)
        #expect(try open().filter { $0 != "link" } == [])
        #expect(try mode("turns/a.json") == 0o600 && mode("script") == 0o700 && mode("read-only") == 0o400)
        #expect(try files.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int == 0o644)
    }

    /// What the app and the session hook keep, from when it is made.
    @Test func theAppsOwnFolderHasNothingForOthers() throws {
        defer { try? files.removeItem(at: root) }
        let integration = ShellIntegration(root: root)
        try integration.install()
        integration.appendToRestoreLog("a line\n")
        try SavedState(windows: []).save(to: root.appendingPathComponent("state.json"))

        let hook = Process(), input = Pipe()
        hook.executableURL = root.appendingPathComponent("bin/ttyrant-session")
        hook.arguments = ["start"]
        hook.environment = ["PATH": "/usr/bin:/bin", "TTYRANT_PANE_ID": "pane"]
        hook.standardInput = input
        try hook.run()
        try input.fileHandleForWriting.write(contentsOf: Data("{}".utf8))
        try input.fileHandleForWriting.close()
        hook.waitUntilExit()

        #expect(files.fileExists(atPath: root.appendingPathComponent("sessions/pane.json").path))
        #expect(try open() == [])
    }
}
