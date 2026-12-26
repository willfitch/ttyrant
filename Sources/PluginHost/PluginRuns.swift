import Foundation
import TTYrantKit

/// The plugins that are running, a file each, so that the launch after a
/// crash of the app can end those that outlived it. Most do not: their input
/// closes with the app, and that tells them to stop.
struct PluginRuns: Sendable {
    let folder: URL

    private struct Run: Codable {
        var plugin: ProcessIdentity
        /// Two copies of the app may share the folder: the other's plugins are not ours to end.
        var app: ProcessIdentity
    }

    private func file(_ pid: pid_t) -> URL { folder.appendingPathComponent("\(pid).json") }

    func add(_ pid: pid_t, app: pid_t = getpid()) {
        guard let plugin = ProcessIdentity(pid), let app = ProcessIdentity(app),
            let data = try? JSONEncoder().encode(Run(plugin: plugin, app: app))
        else { return }
        try? PrivateFiles.createFolder(at: folder)
        try? PrivateFiles.write(FileFormat.pluginRun.stamped(data), to: file(pid))
    }

    func remove(_ pid: pid_t) {
        try? FileManager.default.removeItem(at: file(pid))
    }

    /// Ends the plugins whose app is gone. Each is checked to still be the
    /// process that was started: its number may be another program's by now.
    func endLeftovers() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            let read = FileFormat.pluginRun.read(try? Data(contentsOf: file))
            // A newer build's, which will see to it itself.
            guard read.status.allowsWriting else { continue }
            if let run = read.body.flatMap({ try? JSONDecoder().decode(Run.self, from: $0) }) {
                guard ProcessIdentity(run.app.pid) != run.app else { continue }
                if ProcessIdentity(run.plugin.pid) == run.plugin {
                    let descendants = ProcessIdentity.descendants(of: run.plugin.pid)
                    kill(-run.plugin.pid, SIGKILL)
                    for descendant in descendants { descendant.signal(SIGKILL) }
                }
            }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
