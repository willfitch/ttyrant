import DatabaseDriver
import Foundation
import Observation
import TTYrantKit

/// The user's macros, for every window. They are kept in a file of their own.
@MainActor
@Observable
final class MacroStore {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ttyrant/macros.json")

    private(set) var saved = SavedMacros()
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var file: WatchedFile?

    /// `fileURL` nil keeps everything in memory, for tests.
    init(fileURL: URL? = fileURL) {
        self.fileURL = fileURL
    }

    func start() {
        guard let fileURL, file == nil else { return }
        // A command may name hosts and accounts: no one else needs them.
        let file = WatchedFile(url: fileURL, format: .macros) { [weak self] data in
            self?.saved = SavedMacros(json: data)
        }
        self.file = file
        file.start()
    }

    /// Writes what is waiting to be written, when the app quits.
    func stop() { file?.flush() }

    func save(_ macro: Macro) { change { $0.save(macro) } }
    func remove(_ id: String) { change { $0.remove(id) } }
    @discardableResult
    func duplicate(_ id: String) -> Macro? { change { $0.duplicate(id) } }

    private func change<Result>(_ change: (inout SavedMacros) -> Result) -> Result {
        defer { file?.write(saved.encoded()) }
        return change(&saved)
    }
}

/// How a filled-in script is run: from a file of its own, so that it can have
/// many lines, and a program in it can read the keyboard.
enum MacroScript {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-macros")

    /// Writes the script and returns the command that runs it. macOS clears
    /// the file away in time: until then the command can be run again.
    static func command(running text: String, name: String, in folder: URL = folder) throws -> String {
        let own = folder.appendingPathComponent(String(UUID().uuidString.prefix(8)))
        // The values are in it: no one else can read it.
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let words = MacroArgument.variable(for: name).split(separator: "_").joined(separator: "-")
        let file = own.appendingPathComponent(String(words.prefix(40)) + ".sh")
        guard FileManager.default.createFile(atPath: file.path, contents: Data((text + "\n").utf8), attributes: [.posixPermissions: 0o700])
        else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path]) }
        return (MacroCommand(text: text).interpreter == nil ? "bash " : "") + ShellQuoting.word(file.path)
    }
}

/// What a macro's query needs to know of its connection.
@MainActor
struct MacroQueryPlace {
    let query: MacroQuery
    let connection: SavedConnection?
    let driver: (any DatabaseDriver)?

    init(_ query: MacroQuery, _ store: ConnectionStore?) {
        self.query = query
        connection = store?.saved.connection(query.connection)
        driver = connection.flatMap { store?.driver(of: $0) }
    }

    /// Why it cannot run where it says, or nil.
    var problem: String? {
        if query.connection.isEmpty { return "Choose the connection to run the query on." }
        guard let connection else { return "Its connection is gone. Choose another." }
        guard let driver else { return "This version of TTYrant cannot open \(connection.name)." }
        if driver.databaseField != nil, (query.database ?? "").isEmpty { return "Choose the database." }
        if driver.hasSchemas, (query.schema ?? "").isEmpty { return "Choose the schema." }
        return nil
    }

    func filled(_ values: [String: String]) -> String {
        query.filled(values) { driver?.literal($0, type: "text") ?? "NULL" }
    }

    /// Why a value cannot go where an argument stands in the query, and what to do about it.
    func problem(_ argument: MacroArgument) -> String? {
        guard argument.value != .sql, let driver else { return nil }
        let text = query.text as NSString
        let tokens = SQLTokenizer.tokens(in: query.text, dialect: driver.dialect)
        let written = argument.placeholder
        for place in MacroPlaceholder.all(in: query.text) where place.variable == argument.variable {
            switch tokens.first(where: { NSIntersectionRange($0.range, place.range).length > 0 })?.kind {
            case .comment: return "Take \(written) out of the comment."
            case .quotedIdentifier: return "A name in quotes cannot be filled in. Take them away and choose SQL code."
            case .string:
                return argument.value == .number
                    ? "Remove the quotes around \(written)."
                    : "Remove the quotes around \(written). They are added for you. For a pattern, write concat('%', \(written), '%')."
            default: break
            }
            // `E'…'` and `'…''…'` read otherwise than the string alone.
            let before = place.range.location == 0 ? " " : text.substring(with: NSRange(location: place.range.location - 1, length: 1))
            let end = NSMaxRange(place.range)
            let after = end == text.length ? " " : text.substring(with: NSRange(location: end, length: 1))
            func joins(_ character: String) -> Bool {
                character.contains { $0.isLetter || $0.isNumber || "_$&@'\"`".contains($0) }
            }
            if joins(before) || joins(after) { return "Put a space before and after \(written)." }
        }
        return nil
    }
}

/// The databases and schemas to choose from for a macro's query, read when a
/// menu opens or a connection is chosen.
@MainActor
@Observable
final class MacroPlaces {
    private(set) var databases: [String]?
    private(set) var schemas: [String]?
    private(set) var problem: String?
    @ObservationIgnored private let store: ConnectionStore?
    /// Bumped to forget what is being read.
    @ObservationIgnored private var reading = 0

    init(store: ConnectionStore?) { self.store = store }

    func forget() {
        reading += 1
        databases = nil
        schemas = nil
        problem = nil
    }

    func forgetSchemas() {
        reading += 1
        schemas = nil
        problem = nil
    }

    /// Reads the databases, and says which one the connection lands on.
    func readDatabases(_ id: String, found: @escaping @MainActor (String?) -> Void = { _ in }) {
        read { store in
            guard let saved = store.saved.connection(id), let driver = store.driver(of: saved),
                let settings = try await store.settings(for: id)
            else { return nil }
            let opened = try await ConnectionStore.connectToBrowse(driver, settings)
            // Not allowed to list them: the one it is on is still there.
            let names = (try? await opened.databases()) ?? [opened.database].compactMap { $0 }
            let current = opened.database
            await opened.close()
            return { places in
                places.databases = names
                found(current)
            }
        }
    }

    /// The same for a database's schemas.
    func readSchemas(_ id: String, database: String?, found: @escaping @MainActor (String?) -> Void = { _ in }) {
        read { store in
            let (names, current) = try await store.withConnection(id, database: database) {
                (try await $0.schemas(), await $0.currentSchema())
            }
            let driver = store.saved.connection(id).flatMap(store.driver)
            return { places in
                places.schemas = names.filter { driver?.isSystemSchema($0) != true }
                found(current)
            }
        }
    }

    private func read(_ ask: @escaping @MainActor (ConnectionStore) async throws -> (@MainActor (MacroPlaces) -> Void)?) {
        guard let store else { return }
        let reading = reading
        Task { [weak self] in
            do {
                let show = try await ask(store)
                guard let self, self.reading == reading else { return }
                problem = nil
                show?(self)
            } catch {
                guard let self, self.reading == reading else { return }
                problem = ConnectionStore.describe(error)
            }
        }
    }
}
