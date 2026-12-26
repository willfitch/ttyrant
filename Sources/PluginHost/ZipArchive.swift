import Foundation

/// Reads single files of a zip archive, with nothing unpacked to disk.
public enum ZipArchive {
    /// The file at `path` in the archive, or nil when it has none or is
    /// damaged. Text only. Not for the main thread.
    public static func file(_ path: String, in archive: URL) -> Data? {
        // `unzip` takes a path as a pattern.
        let exact = path.reduce(into: "") { result, character in
            if "\\*?[]".contains(character) { result.append("\\") }
            result.append(character)
        }
        // An empty password, or it asks for one.
        let result = try? Tool.run("/usr/bin/unzip", ["-p", "-P", "", archive.path, exact], timeLimit: 15)
        guard let result, result.status == 0 else { return nil }
        return Data(result.output.utf8)
    }
}
