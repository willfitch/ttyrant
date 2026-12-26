import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ProcessExitTests {
    private let folder = FileManager.default.temporaryDirectory.path

    /// `waitUntilExit()` runs the run loop of its thread, which is what makes
    /// it late; whatever waits there would run in the middle of `Git.run`.
    @MainActor @Test func gitRunsWithoutRunningTheMainRunLoop() {
        nonisolated(unsafe) var ran = false
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) { ran = true }
        for _ in 0..<5 { #expect(Git.run(["--version"], in: folder) != nil) }
        #expect(!ran)
    }

    @Test func gitGivesNilForAFailedCommandUnlessItsExitCodeIsAccepted() {
        // 129 is git's answer to an option it does not know.
        #expect(Git.run(["--no-such-option"], in: folder) == nil)
        #expect(Git.run(["--no-such-option"], in: folder, accepting: [129]) != nil)
        #expect(Git.run(["--version"], in: folder, accepting: [129]) == nil)
    }

    @Test func waitsForTheEndAsOftenAsAsked() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exit 7"]
        let exit = ProcessExit(of: process)
        try process.run()
        exit.wait()
        exit.wait()
        #expect(!process.isRunning)
        #expect(process.terminationStatus == 7)
    }
}
