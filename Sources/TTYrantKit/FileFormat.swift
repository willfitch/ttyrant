import Foundation

/// The versions of one of the app's JSON files, and how to bring an older
/// file up to the version this build writes.
///
/// A file names its version in a top-level `version` field. One without it
/// was written before files had versions and is version 1. The version goes
/// up only when the file's shape changes, not with each release of the app.
///
/// To change a file's shape, add a migration to the end of its list. Each one
/// takes the version before it to the next, so `migrations[0]` takes version
/// 1 to 2. A migration works on the raw JSON object, never on the app's types:
/// those change, and an old migration must keep doing what it did. Once
/// released, a migration is never edited.
public struct FileFormat: Sendable {
    public typealias Migration = @Sendable (inout [String: Any]) throws -> Void

    /// What the file is, in plain words, for messages.
    public let name: String
    public let migrations: [Migration]

    public init(name: String, migrations: [Migration] = []) {
        self.name = name
        self.migrations = migrations
    }

    /// The version this build reads and writes.
    public var currentVersion: Int { migrations.count + 1 }

    public enum Status: Equatable, Sendable {
        /// No file, or one at the current version.
        case current
        /// It was at an older version; the body is at the current one now.
        case upgraded(from: Int)
        /// It was written by a newer build. The body is the file as it is.
        case newer(Int)
        /// Its version is not a whole number from 1 up.
        case unknownVersion
        /// A migration failed. The body is the file as it is.
        case failed(from: Int, reason: String)
        /// It is not a JSON object; the reader says what is wrong with it.
        case notAnObject

        /// False when saving over the file could lose what it holds: this
        /// build does not know its version, or could not bring it up to date.
        public var allowsWriting: Bool {
            switch self {
            case .current, .upgraded, .notAnObject: true
            case .newer, .unknownVersion, .failed: false
            }
        }
    }

    public struct Read: Sendable {
        /// The file's contents for its reader: at the current version where
        /// that could be done, and without the `version` field. Nil when
        /// there is no file.
        public var body: Data?
        public var status: Status
    }

    /// Brings a file's contents up to the current version.
    public func read(_ data: Data?) -> Read {
        guard let data, !data.isEmpty else { return Read(body: data, status: .current) }
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Read(body: data, status: .notAnObject)
        }
        let stated = object.removeValue(forKey: Self.versionKey)
        let version: Int
        if let stated {
            // A JSON number that is a whole number from 1 up; a Bool is no version.
            guard let number = stated as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                let whole = Int(exactly: number.doubleValue), whole >= 1
            else { return Read(body: Self.serialized(object), status: .unknownVersion) }
            version = whole
        } else {
            version = 1
        }
        if version > currentVersion { return Read(body: Self.serialized(object), status: .newer(version)) }
        if version == currentVersion { return Read(body: Self.serialized(object), status: .current) }

        let original = object
        do {
            for step in (version - 1)..<migrations.count { try migrations[step](&object) }
        } catch {
            return Read(body: Self.serialized(original), status: .failed(from: version, reason: "\(error)"))
        }
        return Read(body: Self.serialized(object), status: .upgraded(from: version))
    }

    /// The contents with the current version written in. Contents that are
    /// not a JSON object are returned as they are.
    public func stamped(_ data: Data) -> Data {
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        object[Self.versionKey] = currentVersion
        return Self.serialized(object)
    }

    /// Whether this build may save over a file holding `data`, or over no file.
    public func allowsWriting(over data: Data?) -> Bool {
        read(data).status.allowsWriting
    }

    /// Reads the file at `url` and, when it was at an older version, saves it
    /// at the current one, keeping the original beside it as
    /// `<name>.v<old version>.bak`. A backup already there is kept as it is.
    /// The original stays in place if the backup or the save fails.
    @discardableResult
    public func upgradeInPlace(at url: URL) throws -> Read {
        let data = try? Data(contentsOf: url)
        let read = read(data)
        guard case .upgraded(let from) = read.status, let data, let body = read.body else { return read }
        try keepOriginal(data, of: url, version: from)
        let permissions = Self.permissions(of: url)
        try stamped(body).write(to: url, options: .atomic)
        // An atomic write puts a new file in place, made with the default permissions.
        if let permissions {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
        return read
    }

    /// Where the original of a file upgraded from `version` is kept.
    public static func backupURL(of url: URL, version: Int) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).v\(version).bak")
    }

    /// Copies the original before it is saved over, with its permissions: a
    /// private file's backup is as private as the file.
    public func keepOriginal(_ data: Data, of url: URL, version: Int) throws {
        let backup = Self.backupURL(of: url, version: version)
        guard !FileManager.default.fileExists(atPath: backup.path) else { return }
        // Made with the original's permissions, so it is never readable by more accounts than that.
        let attributes = Self.permissions(of: url).map { [FileAttributeKey.posixPermissions: $0] }
        guard FileManager.default.createFile(atPath: backup.path, contents: data, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: backup.path])
        }
    }

    private static func permissions(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    }

    static let versionKey = "version"

    static func serialized(_ object: [String: Any]) -> Data {
        let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return (data ?? Data("{}".utf8)) + Data("\n".utf8)
    }
}

extension FileFormat {
    /// `~/.config/ttyrant/keybindings.json`: the user's bindings, by chord.
    public static let keybindings = FileFormat(
        name: "keybindings",
        migrations: [
            // 1 to 2: entries may be {"run": ...}. The shape of the rest is unchanged; the
            // version goes up so a build that does not know them will not save over them.
            { _ in },
            // 2 to 3: cmd+1 to cmd+6 went from the panels to the tabs, and the panels to
            // cmd+opt. A null on one of them turned off a panel's shortcut, so it moves along.
            { file in
                /// The number of a chord such as `cmd+1`, with cmd and `others` as its only modifiers.
                func number(_ chord: String, with others: Set<String> = []) -> String? {
                    let names = ["command": "cmd", "option": "opt", "alt": "opt"]
                    var parts = chord.trimmingCharacters(in: .whitespaces).lowercased().components(separatedBy: "+")
                    guard let key = parts.popLast(), ["1", "2", "3", "4", "5", "6"].contains(key),
                        Set(parts.map { names[$0] ?? $0 }) == others.union(["cmd"])
                    else { return nil }
                    return key
                }
                let taken = Set(file.keys.compactMap { number($0, with: ["opt"]) })
                for (chord, value) in file where value is NSNull {
                    guard let number = number(chord) else { continue }
                    file[chord] = nil
                    if !taken.contains(number) { file["opt+cmd+\(number)"] = NSNull() }
                }
            },
        ])
    /// `~/.config/ttyrant/config.json`: the look and the settings.
    public static let config = FileFormat(
        name: "config",
        migrations: [
            // 1 to 2: each theme has a dark and a light half, and holds the opacity, the cursor
            // and the colors the user set, which were in this file. Those go to `carriedOver`,
            // in the shape of a theme's file, for the app to put in the file of the theme in use.
            // Which half shows follows the system, so `matchSystem` has nothing left to say.
            { file in
                var colors = file["colors"] as? [String: Any] ?? [:]
                let pairs = [
                    "solarized-dark": "solarized", "solarized-light": "solarized", "classic-light": "classic",
                    "soft-light": "soft", "catppuccin-mocha": "catppuccin", "gruvbox-dark": "gruvbox",
                ]
                let lightIDs: Set<String> = ["soft-light", "classic-light", "solarized-light"]
                let old = colors["theme"] as? String ?? "soft"
                let theme = pairs[old] ?? old
                let matches = colors["matchSystem"] as? Bool == true
                let oldLight = colors["lightTheme"] as? String ?? "soft-light"

                var carried: [String: Any] = [:]
                // The user's own colors were for dark themes only.
                var dark: [String: Any] = [:]
                for key in ["foreground", "background", "cursor", "selection", "ansi"] {
                    dark[key] = colors.removeValue(forKey: key)
                }
                // An agent's usage had the same colors with every theme.
                if var agents = file["agents"] as? [String: Any], let usage = agents.removeValue(forKey: "usageColors") {
                    dark["usageColors"] = usage
                    carried["light"] = ["usageColors": usage]
                    file["agents"] = agents.isEmpty ? nil : agents
                }
                if !dark.isEmpty { carried["dark"] = dark }
                for key in ["backgroundOpacity", "backgroundBlur"] { carried[key] = colors.removeValue(forKey: key) }
                carried["cursor"] = file.removeValue(forKey: "cursor")
                // A light theme picked apart from the dark one becomes the light half.
                if matches, lightIDs.contains(oldLight), let light = pairs[oldLight], light != theme {
                    carried["lightFrom"] = light
                }

                for key in ["theme", "matchSystem", "lightTheme"] { colors[key] = nil }
                if theme != "soft" { colors["theme"] = theme }
                file["colors"] = colors.isEmpty ? nil : colors
                file["carriedOver"] = carried.isEmpty ? nil : carried
            },
        ])
    /// `~/.config/ttyrant/themes/<id>.json`: a theme of the user's own, or the changes to a built-in one.
    public static let theme = FileFormat(name: "theme")
    /// `~/.config/ttyrant/connections.json`: the saved database connections.
    public static let connections = FileFormat(name: "connections")
    /// `~/.config/ttyrant/macros.json`: the saved macros.
    public static let macros = FileFormat(
        name: "macros",
        migrations: [
            // 1 to 2: a command is a script's text with `{$variable}` in it, not a path and
            // a list of arguments with `{$value}` in each.
            { file in
                guard var macros = file["macros"] as? [Any] else { return }
                for index in macros.indices {
                    guard var macro = macros[index] as? [String: Any], let command = macro["command"] as? [String: Any],
                        let script = command["script"] as? String
                    else { continue }
                    var parts = [script.trimmingCharacters(in: .whitespaces)]
                    // A path was quoted when it ran; several commands were not.
                    let first = parts[0]
                    if first.hasPrefix("/") || first.hasPrefix("~/"), first.contains(" "), !first.contains(where: { "&|;<>$()'\"".contains($0) }) {
                        parts = [first.hasPrefix("~/") ? "~/'\(first.dropFirst(2))'" : "'\(first)'"]
                    }
                    var arguments: [[String: Any]] = []
                    var taken: Set<String> = []
                    for var argument in command["arguments"] as? [[String: Any]] ?? [] {
                        let template = argument.removeValue(forKey: "template") as? String ?? ""
                        let isSwitch = !template.contains("{$value}")
                        if isSwitch, argument["isRequired"] as? Bool == true {
                            parts.append(template)
                            continue
                        }
                        let words = (argument["name"] as? String ?? "").lowercased()
                            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "_")
                        let name = words.isEmpty ? "value" : words.first!.isNumber ? "_" + words : words
                        var variable = name
                        var number = 2
                        while !taken.insert(variable).inserted {
                            variable = "\(name)_\(number)"
                            number += 1
                        }
                        argument["variable"] = variable
                        if isSwitch {
                            argument["value"] = "switch"
                            argument["flag"] = template
                            parts.append("{$\(variable)}")
                        } else {
                            parts.append(template.replacingOccurrences(of: "{$value}", with: "{$\(variable)}"))
                        }
                        arguments.append(argument)
                    }
                    macro["command"] = ["text": parts.filter { !$0.isEmpty }.joined(separator: " "), "arguments": arguments] as [String: Any]
                    macros[index] = macro
                }
                file["macros"] = macros
            },
        ])
    /// `~/.config/ttyrant/plugins/<id>/settings.json`: what the user set for one plugin.
    public static let pluginSettings = FileFormat(name: "plugin settings")
    /// `plugins/installed/<id>/.ttyrant-install.json`: what was found out about a plugin as it was installed.
    public static let pluginInstall = FileFormat(name: "installed plugin")
    /// `plugins/running/<pid>.json`: a plugin that is running, for the launch after a crash.
    public static let pluginRun = FileFormat(name: "running plugin")
    /// `plugins/blanks/<id>.json`: what a plugin filled the blanks of its ticket patterns with.
    public static let pluginBlanks = FileFormat(name: "ticket patterns")
    /// The first line of `history/<pane>.history`: what a terminal showed.
    public static let history = FileFormat(name: "terminal history")
    /// `state.json`: the windows and panes to open with next time.
    public static let state = FileFormat(
        name: "saved windows",
        migrations: [
            // 1 to 2: docks have a lower slot and an upper share, panels may sit on any edge,
            // and the docks for a new window are `docks`, not `leftDock`. Older files read
            // as they are; the version goes up so a build that does not know these will not
            // save over them.
            { _ in },
            // 2 to 3: a window may hold `ticket`. Nothing else changes.
            { _ in },
        ])
}
