import Foundation

/// The pictures dropped on a terminal with no file behind them, each saved
/// as one so that there is a path to name. They stay `maxAge`, for a command
/// or a Claude session that was given the path to read them.
public enum DroppedImages {
    public static let standardDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("TTYrant-drops", isDirectory: true)
    public static let maxAge: TimeInterval = 7 * 24 * 3600

    /// Saves a picture in a file of its own and gives where it is.
    public static func save(png: Data, in directory: URL = standardDirectory, now: Date = Date()) throws -> URL {
        let stamp = now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let file = directory.appendingPathComponent("dropped-\(stamp)-\(UUID().uuidString.prefix(4)).png")
        try PrivateFiles.createFolder(at: directory)
        try PrivateFiles.write(png, to: file)
        return file
    }

    /// Deletes the files not written in `maxAge`. Folders and links are left
    /// alone, and so is everything when the directory is itself a link: what
    /// it leads to is not ours. Gives the names of the files deleted.
    @discardableResult
    public static func sweep(in directory: URL = standardDirectory, now: Date = Date(), maxAge: TimeInterval = maxAge)
        -> [String]
    {
        let files = FileManager.default
        // Of a link, these are the attributes of the link itself.
        guard let folder = try? files.attributesOfItem(atPath: directory.path), folder[.type] as? FileAttributeType == .typeDirectory
        else { return [] }
        let names = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { name in
            let path = directory.appendingPathComponent(name).path
            guard let file = try? files.attributesOfItem(atPath: path), file[.type] as? FileAttributeType == .typeRegular,
                let modified = file[.modificationDate] as? Date, now.timeIntervalSince(modified) > maxAge
            else { return false }
            return (try? files.removeItem(atPath: path)) != nil
        }
    }
}
