import Foundation

/// A query kept in a file: the saved connection and the database it belongs
/// to, and its name there.
public struct SavedQuery: Hashable, Sendable {
    /// The connection's id, not its name: renaming one keeps its queries.
    public var connection: String
    /// Empty for a connection whose server has no databases to choose from.
    public var database: String
    public var name: String

    public init(connection: String, database: String, name: String) {
        self.connection = connection
        self.database = database
        self.name = name
    }

    /// Why a name cannot be a query's, or nil when it can.
    public static func problem(withName name: String) -> String? {
        if name.isEmpty { return "Type a name for the query." }
        if name.hasPrefix(".") { return "A name cannot start with a period." }
        if name.contains("/") { return "A name cannot contain a slash." }
        return nil
    }
}

/// The saved queries on disk: `<root>/<connection id>/<database>/<name>.sql`,
/// each the whole text of a query tab.
public struct SavedQueryFiles: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func folder(connection: String, database: String) -> URL {
        root.appendingPathComponent(Self.component(connection), isDirectory: true)
            .appendingPathComponent(Self.component(database), isDirectory: true)
    }

    public func url(_ query: SavedQuery) -> URL {
        folder(connection: query.connection, database: query.database).appendingPathComponent(query.name + ".sql")
    }

    /// The queries of one database, by name as Finder sorts them.
    public func queries(connection: String, database: String) -> [SavedQuery] {
        let folder = folder(connection: connection, database: database)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return files.filter { $0.hasSuffix(".sql") && !$0.hasPrefix(".") }
            .map { SavedQuery(connection: connection, database: database, name: String($0.dropLast(4))) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func exists(_ query: SavedQuery) -> Bool {
        FileManager.default.fileExists(atPath: url(query).path)
    }

    public func text(of query: SavedQuery) throws -> String {
        try String(contentsOf: url(query), encoding: .utf8)
    }

    /// The attribute of its file that holds a query's schema: beside the
    /// text, which stays only the user's, and kept when the file is renamed
    /// or copied. An editor that writes a new file in its place loses it.
    static let schemaAttribute = "com.ttyrant.schema"

    /// The schema it was saved with, or nil for none.
    public func schema(of query: SavedQuery) -> String? {
        let path = url(query).path
        let size = getxattr(path, Self.schemaAttribute, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard getxattr(path, Self.schemaAttribute, &bytes, size, 0, 0) == size else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// Writes it, over what was there. It and its folders are its
    /// owner's alone, as the connections file is. A disk that keeps no attributes loses the
    /// schema and not the text.
    public func save(_ text: String, as query: SavedQuery, schema: String? = nil) throws {
        try PrivateFiles.createFolder(at: folder(connection: query.connection, database: query.database))
        let url = url(query)
        try PrivateFiles.write(Data(text.utf8), to: url)
        if let schema {
            let bytes = Array(schema.utf8)
            setxattr(url.path, Self.schemaAttribute, bytes, bytes.count, 0, 0)
        } else {
            removexattr(url.path, Self.schemaAttribute, 0)
        }
    }

    /// Whether another query has the name, as the disk compares names. The
    /// query's own in other capitals is not taken.
    public func isTaken(_ name: String, besides query: SavedQuery) -> Bool {
        var other = query
        other.name = name
        guard let found = fileNumber(other) else { return false }
        return found != fileNumber(query)
    }

    private func fileNumber(_ query: SavedQuery) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url(query).path)
        return attributes?[.systemFileNumber] as? Int
    }

    /// Gives it another name in its place. Throws when that is taken.
    public func rename(_ query: SavedQuery, to name: String) throws -> SavedQuery {
        var renamed = query
        renamed.name = name
        if isTaken(name, besides: query) { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.moveItem(at: url(query), to: url(renamed))
        return renamed
    }

    /// Copies its file, schema and all, to the first free name after its own.
    public func duplicate(_ query: SavedQuery) throws -> SavedQuery {
        var copy = query
        copy.name = "\(query.name) copy"
        var number = 2
        while exists(copy) {
            copy.name = "\(query.name) copy \(number)"
            number += 1
        }
        try FileManager.default.copyItem(at: url(query), to: url(copy))
        return copy
    }

    /// How many a connection has, in all of its databases.
    public func count(connection: String) -> Int {
        let folder = root.appendingPathComponent(Self.component(connection), isDirectory: true)
        let databases = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return databases.reduce(0) { count, database in
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(database).path)) ?? []
            return count + files.filter { $0.hasSuffix(".sql") && !$0.hasPrefix(".") }.count
        }
    }

    /// Hands a connection's folder to `trash`, under a name that says whose
    /// queries they were: its own is only an id. Nothing changes when that fails.
    public func trash(
        connection: String, named name: String,
        with trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) throws {
        let folder = root.appendingPathComponent(Self.component(connection), isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        var renamed = root.appendingPathComponent(Self.component("\(name) queries"), isDirectory: true)
        if FileManager.default.fileExists(atPath: renamed.path) {
            renamed = root.appendingPathComponent(Self.component("\(name) queries \(connection)"), isDirectory: true)
        }
        try FileManager.default.moveItem(at: folder, to: renamed)
        do {
            try trash(renamed)
        } catch {
            try? FileManager.default.moveItem(at: renamed, to: folder)
            throw error
        }
    }

    /// A database's name, or a connection's id, as a folder's: anything is
    /// allowed in one, and a folder's name can hold no slash nor be `..`. The
    /// empty name is a lone `%`, which no other name turns into.
    static func component(_ name: String) -> String {
        if name.isEmpty { return "%" }
        let escaped = name.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
        return escaped.hasPrefix(".") ? "%2E" + escaped.dropFirst() : escaped
    }
}
