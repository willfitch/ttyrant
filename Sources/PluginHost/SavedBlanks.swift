import Foundation
import TTYrantKit

/// What a plugin filled the blanks of its ticket patterns with, kept so that
/// tickets are found from launch on, also offline, without starting the
/// plugin: that has its secrets read, which can bring up macOS's prompt.
public struct SavedBlanks: Codable, Equatable, Sendable {
    public var blanks: [String: [String]]
    /// The settings it had then, without the secret ones. With others, such
    /// as another site, the blanks are not to be used.
    public var settings: [String: String]
    public var at: Date

    public init(blanks: [String: [String]], settings: [String: String], at: Date) {
        self.blanks = blanks
        self.settings = settings
        self.at = at
    }
}

extension PluginFolders {
    func blanks(_ id: String) -> URL { root.appendingPathComponent("blanks/\(id).json") }

    /// Nil when there are none, or none this build can read.
    public func savedBlanks(of id: String) -> SavedBlanks? {
        let read = FileFormat.pluginBlanks.read(try? Data(contentsOf: blanks(id)))
        guard read.status.allowsWriting, let body = read.body else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SavedBlanks.self, from: body)
    }

    /// Nil deletes them. A newer build's file is left as it is.
    public func save(_ saved: SavedBlanks?, of id: String) {
        let file = blanks(id)
        guard let saved else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard FileFormat.pluginBlanks.allowsWriting(over: try? Data(contentsOf: file)), let data = try? encoder.encode(saved)
        else { return }
        // The names of projects and accounts are nobody else's to read.
        try? PrivateFiles.createFolder(at: file.deletingLastPathComponent())
        try? PrivateFiles.write(FileFormat.pluginBlanks.stamped(data), to: file)
    }
}
