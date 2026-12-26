import Foundation

/// Every theme there is: the built-in ones, with the user's changes to them,
/// then the user's own by name. Each file in the themes folder is one theme,
/// named by its id. A built-in theme's file holds only what was changed; any
/// other must have a whole dark or light half, or both.
///
/// `{"name": "Sea", "dark": {"foreground": "#d2d4da", "background": "#17191d", "ansi": [16 colors], "cursor": "#ff9f0a", "selection": "#334455", "panelBackground": "#101214", "appBorder": "#35373a", "usageColors": [3 colors], "agents": {"blocked": "#ff5555"}}, "light": {...}, "backgroundOpacity": 0.9, "backgroundBlur": true, "font": {"family": "Menlo", "size": 13, "bold": false}, "cursor": {"shape": "bar", "blink": false}}`
/// The colors of the parts of the app are in five groups: see `ThemePart`.
public struct ThemeLibrary: Equatable, Sendable {
    public private(set) var themes = Theme.builtIns
    /// What is wrong with each file that was not used, or cannot be saved
    /// over, by the theme's id.
    public private(set) var problems: [String: String] = [:]

    /// `files` holds what each file has, by the theme's id, without versions.
    /// A file with a mistake leaves its theme as `previous` had it, so a slip
    /// while typing in one does not change the look of every window.
    public init(files: [String: Data] = [:], previous: ThemeLibrary? = nil) {
        for (id, data) in files.sorted(by: { $0.key < $1.key }) {
            switch Theme.read(data, id: id) {
            case .success(let theme): set(theme)
            case .failure(let failure):
                problems[id] = failure.message
                if let last = previous?.theme(id) { set(last) }
            }
        }
    }

    public func theme(_ id: String) -> Theme? { themes.first { $0.id == id } }

    /// Whether the theme's file can be saved over: not one with a mistake in
    /// it, which the user may be halfway through fixing.
    public func canChange(_ id: String) -> Bool { problems[id] == nil }

    /// Notes a file this build must not save over.
    public mutating func lock(_ id: String, because problem: String) { problems[id] = problem }

    /// Adds the theme, or puts it in place of the one with its id.
    public mutating func set(_ theme: Theme) {
        if let index = themes.firstIndex(where: { $0.id == theme.id }) {
            themes[index] = theme
        } else {
            themes.append(theme)
        }
        let builtIn = themes.filter(\.isBuiltIn)
        let own = themes.filter { !$0.isBuiltIn }.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        themes = builtIn + own
    }

    /// Removes a theme of the user's own; a built-in one goes back to how it was shipped.
    public mutating func remove(_ id: String) {
        problems[id] = nil
        if let shipped = Theme.builtIn(id) { set(shipped) } else { themes.removeAll { $0.id == id } }
    }

    /// A copy of the theme under a new name and id, not added yet.
    public func duplicate(of theme: Theme) -> Theme { copy(theme, named: "\(theme.name) Copy") }

    /// A theme to start from: the standard one as shipped, not added yet.
    public func newTheme() -> Theme { copy(.standard, named: "New Theme") }

    /// The theme under a name and an id of its own, not added yet, so that
    /// one from elsewhere never takes the place of a theme already here.
    public func renamed(_ theme: Theme) -> Theme { copy(theme, named: theme.name) }

    /// The theme in a file exported from TTYrant, not added yet.
    public func theme(importing data: Data, from fileName: String) throws(ThemeImportProblem) -> Theme {
        renamed(try Theme(exported: data, fileName: fileName))
    }

    /// `base`, with a number when that name is taken.
    private func copy(_ theme: Theme, named base: String) -> Theme {
        var number = 1
        while true {
            let name = number == 1 ? base : "\(base) \(number)"
            let id = Self.id(for: name)
            if self.theme(id) == nil, problems[id] == nil, !themes.contains(where: { $0.name == name }) {
                return theme.copy(id: id, name: name)
            }
            number += 1
        }
    }

    /// A file name made from a theme's name.
    static func id(for name: String) -> String {
        let words = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return words.isEmpty ? "theme" : words.joined(separator: "-")
    }
}

/// Why a file could not be imported as a theme, in plain words.
public struct ThemeImportProblem: Error, Equatable {
    public let message: String
}

extension Theme {
    /// Reads a whole theme, as `exported()` writes it. Its id is empty.
    init(exported data: Data, fileName: String) throws(ThemeImportProblem) {
        let read = FileFormat.theme.read(data)
        if case .newer = read.status {
            throw ThemeImportProblem(message: "It was saved by a newer TTYrant. Update TTYrant to use it.")
        }
        guard read.status.allowsWriting else { throw ThemeImportProblem(message: "Its version must be a whole number.") }
        // An id no built-in theme has: the file must have a whole half.
        switch Theme.read(read.body ?? Data(), id: "") {
        case .success(let theme):
            self = theme
            // Read as an empty name when the file has none.
            if name.isEmpty { name = fileName }
        case .failure(let failure):
            throw ThemeImportProblem(message: failure.reason)
        }
    }

    struct FileProblem: Error, Equatable {
        let id: String
        let reason: String
        var message: String { "\(id).json: \(reason)" }
    }

    /// Reads a theme's file. One mistake refuses the whole file, so a theme
    /// is never shown half as it was meant.
    static func read(_ data: Data, id: String) -> Result<Theme, FileProblem> {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(FileProblem(id: id, reason: "It is not a JSON object."))
        }
        var problems: [String] = []
        let theme: Theme
        if var shipped = builtIn(id) {
            shipped.change(by: object, problems: &problems)
            theme = shipped
        } else {
            func half(_ name: String) -> Colors? {
                guard let entry = object[name] else { return nil }
                guard let entries = entry as? [String: Any] else {
                    problems.append("\(name) must be an object with colors.")
                    return nil
                }
                let missing = ["foreground", "background", "ansi"].filter { entries[$0] == nil }
                guard missing.isEmpty else {
                    problems += missing.map { "\(name).\($0) is missing." }
                    return nil
                }
                // Read twice: the panels and the border come from the background when not given.
                var colors = Colors(foreground: "", background: "", palette: [])
                colors.change(by: entries, at: name, problems: &problems)
                var whole = Colors(
                    foreground: colors.foreground, background: colors.background, cursor: colors.cursor,
                    selection: colors.selection, palette: colors.palette,
                    panelBackground: entries["panelBackground"] == nil ? nil : colors.panelBackground,
                    appBorder: entries["appBorder"] == nil ? nil : colors.appBorder)
                whole.usage = colors.usage
                whole.parts = colors.parts
                return whole
            }
            let (dark, light) = (half("dark"), half("light"))
            guard problems.isEmpty, var own = Theme(id: id, name: id, dark: dark, light: light) else {
                if problems.isEmpty { problems.append("It has no colors; a theme needs dark or light ones, or both.") }
                return .failure(FileProblem(id: id, reason: problems.joined(separator: " ")))
            }
            if let name = object["name"] {
                if let name = name as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty {
                    own.name = name
                } else {
                    problems.append("name must be text.")
                }
            }
            own.changeRest(by: object, problems: &problems)
            theme = own
        }
        guard problems.isEmpty else {
            return .failure(FileProblem(id: id, reason: problems.joined(separator: " ")))
        }
        return .success(theme)
    }

    /// Takes what `object` has in place of what is there. An entry with a
    /// mistake is left out and noted.
    mutating func change(by object: [String: Any], problems: inout [String]) {
        for name in ["dark", "light"] {
            guard let entries = object[name] else { continue }
            guard let entries = entries as? [String: Any] else {
                problems.append("\(name) must be an object with colors.")
                continue
            }
            let half = name == "dark" ? \Theme.dark : \Theme.light
            self[keyPath: half].change(by: entries, at: name, problems: &problems)
        }
        changeRest(by: object, problems: &problems)
    }

    private mutating func changeRest(by object: [String: Any], problems: inout [String]) {
        if let opacity = object["backgroundOpacity"] {
            if let opacity = opacity as? Double, Appearance.backgroundOpacityRange.contains(opacity) {
                backgroundOpacity = opacity
            } else {
                problems.append("backgroundOpacity must be between 0.3 and 1.")
            }
        }
        if let blur = object["backgroundBlur"] {
            if let blur = blur as? Bool { backgroundBlur = blur } else { problems.append("backgroundBlur must be true or false.") }
        }
        if let entries = object["font"] {
            if let entries = entries as? [String: Any] {
                font = Font(entries, problems: &problems)
            } else {
                problems.append("font must be an object.")
            }
        }
        if let cursor = object["cursor"] {
            guard let cursor = cursor as? [String: Any] else {
                problems.append("cursor must be an object with a shape and blink; its color goes in dark and light.")
                return
            }
            if let blink = cursor["blink"] {
                if let blink = blink as? Bool { cursorBlinks = blink } else { problems.append("cursor.blink must be true or false.") }
            }
            if let shape = cursor["shape"] {
                if let known = (shape as? String).flatMap(CursorShape.init(rawValue:)) {
                    cursorShape = known
                } else {
                    let names = CursorShape.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
                    problems.append("cursor.shape must be one of \(names).")
                }
            }
        }
    }

    /// What the theme's file should hold: for a built-in theme only what was
    /// changed, and nil when that is nothing.
    public func encoded() -> Data? {
        let shipped = Theme.builtIn(id)
        return shipped == self ? nil : FileFormat.serialized(object(changedFrom: shipped))
    }

    /// The whole theme as a file to take elsewhere, a built-in one too.
    public func exported() -> Data {
        FileFormat.theme.stamped(FileFormat.serialized(object(changedFrom: nil)))
    }

    private func object(changedFrom shipped: Theme?) -> [String: Any] {
        var object: [String: Any] = [:]
        if shipped == nil { object["name"] = name }
        for (key, half) in [("dark", \Theme.dark), ("light", \Theme.light)] where onlyHalf == nil || onlyHalf?.rawValue == key {
            let entries = self[keyPath: half].entries(changedFrom: shipped?[keyPath: half])
            if !entries.isEmpty { object[key] = entries }
        }
        if backgroundOpacity != 1 { object["backgroundOpacity"] = (backgroundOpacity * 100).rounded() / 100 }
        if backgroundBlur { object["backgroundBlur"] = true }
        object["font"] = font?.entries
        var cursor: [String: Any] = [:]
        if !cursorBlinks { cursor["blink"] = false }
        if cursorShape != .block { cursor["shape"] = cursorShape.rawValue }
        if !cursor.isEmpty { object["cursor"] = cursor }
        return object
    }
}

extension Theme.Font {
    /// Reads `{"family": "Menlo", "size": 13, "bold": false}`, every key optional.
    init(_ entries: [String: Any], problems: inout [String]) {
        self.init()
        if let family = entries["family"] as? String, !family.isEmpty { self.family = family }
        if let size = entries["size"] {
            if let size = size as? Double, Appearance.fontSizeRange.contains(size) {
                self.size = size
            } else {
                problems.append("font.size must be between 6 and 72.")
            }
        }
        if let bold = entries["bold"] as? Bool { self.bold = bold }
    }

    var entries: [String: Any] {
        var entries: [String: Any] = ["size": size]
        entries["family"] = family
        if bold { entries["bold"] = true }
        return entries
    }
}

extension Theme.Colors {
    private static let named: [(String, WritableKeyPath<Self, String> & Sendable)] = [
        ("foreground", \.foreground), ("background", \.background),
        ("panelBackground", \.panelBackground), ("appBorder", \.appBorder),
    ]
    private static let optional: [(String, WritableKeyPath<Self, String?> & Sendable)] = [("cursor", \.cursor), ("selection", \.selection)]

    mutating func change(by entries: [String: Any], at half: String, problems: inout [String]) {
        func color(_ name: String) -> String? { entries[name].flatMap { color($0, named: name) } }
        func color(_ value: Any, named name: String) -> String? {
            guard let rgb = (value as? String).flatMap(RGB.init(hex:)) else {
                problems.append("\(half).\(name) must be a color such as \"#1e1e1e\".")
                return nil
            }
            return rgb.hex
        }
        for (name, path) in Self.named { if let color = color(name) { self[keyPath: path] = color } }
        for (name, path) in Self.optional { if let color = color(name) { self[keyPath: path] = color } }
        for group in ThemePart.groups {
            guard let entry = entries[group] else { continue }
            guard let own = entry as? [String: Any] else {
                problems.append("\(half).\(group) must be an object with colors.")
                continue
            }
            for part in ThemePart.allCases where part.group == group {
                if let value = own[part.key], let color = color(value, named: part.rawValue) { parts[part] = color }
            }
        }
        if let usage = entries["usageColors"] {
            let stops = (usage as? [String])?.compactMap(RGB.init(hex:))
            if let stops, stops.count == 3, (usage as? [Any])?.count == 3 {
                self.usage = UsageColors(start: stops[0], middle: stops[1], full: stops[2])
            } else {
                problems.append("\(half).usageColors must be three colors, such as \"#9ad9a4\".")
            }
        }
        if let ansi = entries["ansi"] {
            let colors = (ansi as? [String])?.compactMap { RGB(hex: $0)?.hex }
            if let colors, colors.count == 16, (ansi as? [Any])?.count == 16 {
                palette = colors
            } else {
                problems.append("\(half).ansi must be a list of 16 colors such as \"#17191d\".")
            }
        }
    }

    private var usageHexes: [String] { [usage.start, usage.middle, usage.full].map(\.hex) }

    /// The entries that differ from `shipped`, or all of them without one.
    func entries(changedFrom shipped: Self?) -> [String: Any] {
        var entries: [String: Any] = [:]
        for (name, path) in Self.named where shipped?[keyPath: path] != self[keyPath: path] { entries[name] = self[keyPath: path] }
        for (name, path) in Self.optional where shipped?[keyPath: path] != self[keyPath: path] { entries[name] = self[keyPath: path] }
        if shipped?.palette != palette { entries["ansi"] = palette }
        if shipped?.usage != usage { entries["usageColors"] = usageHexes }
        for group in ThemePart.groups {
            var own: [String: String] = [:]
            for part in ThemePart.allCases where part.group == group && shipped?.parts[part] != parts[part] {
                own[part.key] = parts[part]
            }
            if !own.isEmpty { entries[group] = own }
        }
        return entries
    }
}
