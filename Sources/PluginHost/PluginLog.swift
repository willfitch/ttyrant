import Foundation
import TTYrantKit

/// A plugin's log file: what it prints as errors, and what the host has to
/// say of it. A plugin that never stops printing can fill neither the disk
/// nor the memory: past a limit for each second the rest is left out, and
/// the file starts over when it is full, with the one before it kept.
public final class PluginLog: @unchecked Sendable {
    public let url: URL
    private let perSecond: Int
    private let size: Int

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ttyrant.plugin-log", qos: .utility)

    // Under the lock:
    private var since = DispatchTime.now()
    private var taken = 0
    private var leftOut = 0

    init(url: URL, perSecond: Int = 256 << 10, size: Int = 1 << 20) {
        self.url = url
        self.perSecond = perSecond
        self.size = size
    }

    var previousURL: URL {
        url.deletingPathExtension().appendingPathExtension("previous.log")
    }

    /// Returns at once. What is over the limit is dropped here, before it
    /// can pile up on the queue.
    func add(_ data: Data) {
        lock.withLock {
            let now = DispatchTime.now()
            if now > since + 1 {
                since = now
                taken = 0
            }
            let room = max(perSecond - taken, 0)
            let part = data.prefix(room)
            taken += part.count
            if !part.isEmpty { queue.async { self.write(Data(part)) } }
            guard part.count < data.count else { return }
            if leftOut == 0 { queue.asyncAfter(deadline: since + 1) { self.sayWhatWasLeftOut() } }
            leftOut += data.count - part.count
        }
    }

    /// A line of the host's own, with the time.
    public func note(_ text: String) {
        let time = Date().formatted(.iso8601)
        // Not held back by the plugin's limit: there are few of these.
        queue.async { self.write(Data("[TTYrant] \(time) \(text)\n".utf8)) }
    }

    private func sayWhatWasLeftOut() {
        let count = lock.withLock {
            defer { leftOut = 0 }
            return leftOut
        }
        write(Data("\n[TTYrant] \(count) bytes left out: it printed too much at once.\n".utf8))
    }

    private func write(_ data: Data) {
        let files = FileManager.default
        try? PrivateFiles.createFolder(at: url.deletingLastPathComponent())
        if let size = try? files.attributesOfItem(atPath: url.path)[.size] as? Int, size + data.count > self.size {
            try? files.removeItem(at: previousURL)
            try? files.moveItem(at: url, to: previousURL)
        }
        // A plugin may print what is nobody else's business.
        let file = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else { return }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try? handle.write(contentsOf: data)
    }

    /// Makes the file if there is none, so that there is something to open,
    /// once all that was added is in it.
    public func prepareToShow() async {
        await withCheckedContinuation { done in
            queue.async {
                self.write(Data())
                done.resume()
            }
        }
    }
}
