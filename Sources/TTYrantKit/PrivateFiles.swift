import Foundation

/// Files and folders of the app's own, which only the user may read: they
/// have prompts, paths and settings in them, and a home folder on macOS lets
/// in the group that every account is in. Not for a file the user saves
/// somewhere, such as an exported result.
///
/// The app's umask would do this in one place, but the shells in its panes
/// would get it too.
public enum PrivateFiles {
    /// Creates the folder, and those above it that are missing, for its owner alone.
    public static func createFolder(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Writes the file in one step, for its owner alone.
    public static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        // An atomic write puts a new file in place, made with the default permissions.
        try restrict(url)
    }

    /// Makes an empty file to write to bit by bit, for its owner alone. One already there is replaced.
    public static func create(at url: URL) throws -> FileHandle {
        try? FileManager.default.removeItem(at: url)
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Takes a file or folder from everybody but its owner. The owner's own permissions stay.
    public static func restrict(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        guard let mode = attributes[.posixPermissions] as? Int, mode & 0o077 != 0 else { return }
        guard chmod(url.path, mode_t(mode & 0o700)) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EPERM) }
    }

    /// The same for all that is in a folder, as older versions left theirs
    /// open. The folder comes first, which shuts the rest off at once. What a
    /// link leads to is not the app's, so links are left alone.
    public static func restrictAll(in folder: URL) {
        let files = FileManager.default
        guard (try? files.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType == .typeDirectory else { return }
        try? restrict(folder)
        guard let all = files.enumerator(atPath: folder.path) else { return }
        for case let path as String in all {
            // Of a link, these are the attributes of the link itself.
            guard let type = all.fileAttributes?[.type] as? FileAttributeType, type == .typeRegular || type == .typeDirectory
            else { continue }
            try? restrict(folder.appendingPathComponent(path))
        }
    }
}
