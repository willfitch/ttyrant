import Foundation

/// Waits for a process to end, in place of `waitUntilExit()`.
///
/// `waitUntilExit()` runs the run loop of the thread it is called on, and
/// often returns some 66 ms after the process has ended: at each call on the
/// main thread, and at most calls on a queue of background priority. It also
/// lets whatever else that run loop has to do run in the middle of the caller.
/// This waits on a semaphore that the process's `terminationHandler` signals,
/// which is on time on every thread.
public final class ProcessExit: Sendable {
    private let ended = DispatchSemaphore(value: 0)

    /// Takes the process's `terminationHandler`, so make it before the
    /// process is started, and set no handler of your own.
    public init(of process: Process) {
        process.terminationHandler = { [ended] _ in ended.signal() }
    }

    /// Blocks until the process has ended; its `terminationStatus` can be
    /// read from then on. Never returns for a process that was not started.
    public func wait() {
        ended.wait()
        // For whoever waits next.
        ended.signal()
    }
}
