import CoreGraphics
import Foundation

/// Themes made for other apps, read as TTYrant's own. What a file leaves out
/// is filled in: ANSI colors from the standard theme, the rest as for a theme
/// file without them. None has an id yet: see `ThemeLibrary.renamed(_:)`.
extension Theme {
    /// A theme's JSON file: TTYrant's own or a VS Code color theme.
    /// `reading` gives the file at a path beside it, for a VS Code theme that includes another.
    public init(json data: Data, fileName: String, reading: (String) -> Data? = { _ in nil }) throws(ThemeImportProblem) {
        if let object = VSCodeTheme.object(data), VSCodeTheme.isTheme(object) {
            self = try VSCodeTheme.theme(object, path: "", name: fileName, reading: reading)
        } else {
            self = try Theme(exported: data, fileName: fileName)
        }
    }

    /// iTerm2's `.itermcolors`. It has no name of its own.
    public init(iTermColors data: Data, fileName: String) throws(ThemeImportProblem) {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ThemeImportProblem(message: "It is not an iTerm2 color preset.")
        }
        // A preset with separate colors for each mode has every key twice more, with these after it.
        if list["Background Color (Dark)"] != nil, list["Background Color (Light)"] != nil {
            let dark = try Self.iTermColors(list, suffix: " (Dark)"), light = try Self.iTermColors(list, suffix: " (Light)")
            self = dark == light ? Theme(name: fileName, colors: dark) : Theme(id: "", name: fileName, dark: dark, light: light)
        } else {
            self = Theme(name: fileName, colors: try Self.iTermColors(list, suffix: ""))
        }
    }

    private static func iTermColors(_ list: [String: Any], suffix: String) throws(ThemeImportProblem) -> Colors {
        func color(_ name: String) -> ClearColor? { (list[name + suffix] as? [String: Any]).flatMap(ClearColor.init(iTerm:)) }
        guard let background = color("Background Color")?.rgb else { throw ThemeImportProblem(message: "It has no background color.") }
        guard let foreground = color("Foreground Color") else { throw ThemeImportProblem(message: "It has no text color.") }
        return Colors(
            foreground: foreground.over(background).hex, background: background.hex,
            cursor: color("Cursor Color")?.over(background).hex, selection: color("Selection Color")?.over(background).hex,
            palette: palette(on: background) { color("Ansi \($0) Color") })
    }

    /// A theme with one half, the one its background is for. What a file says
    /// of itself is not asked: many say nothing, and some are wrong.
    fileprivate init(name: String, colors: Colors) {
        let isLight = RGB(hex: colors.background)?.isLight == true
        self = isLight
            ? Theme(id: "", name: name, dark: nil, light: colors)! : Theme(id: "", name: name, dark: colors, light: nil)!
    }

    /// The 16 ANSI colors, with the standard theme's for those that are missing.
    fileprivate static func palette(on background: RGB, _ color: (Int) -> ClearColor?) -> [String] {
        let standard = background.isLight ? Theme.standard.light.palette : Theme.standard.dark.palette
        return standard.indices.map { color($0)?.over(background).hex ?? standard[$0] }
    }
}

/// The themes of a VS Code extension, a `.vsix` file.
public struct VSCodeExtension: Sendable {
    public struct Entry: Sendable {
        public let name: String
        public let theme: Result<Theme, ThemeImportProblem>

        public init(name: String, theme: Result<Theme, ThemeImportProblem>) {
            self.name = name
            self.theme = theme
        }
    }

    public let themes: [Entry]

    /// `reading` gives the file at a path in the archive.
    public init(reading: (String) -> Data?) throws(ThemeImportProblem) {
        let folder = "extension/"
        guard let manifest = reading(folder + "package.json").flatMap(VSCodeTheme.object) else {
            throw ThemeImportProblem(message: "It is not a VS Code extension, or it is damaged.")
        }
        let listed = (manifest["contributes"] as? [String: Any])?["themes"] as? [[String: Any]] ?? []
        let found = listed.compactMap { entry in (entry["path"] as? String).map { (path: $0, label: entry["label"] as? String) } }
        guard !found.isEmpty else { throw ThemeImportProblem(message: "The extension has no color themes.") }
        // A label such as "%theme.label%" is a key of this file.
        let texts =
            found.contains { $0.label?.hasPrefix("%") == true }
            ? reading(folder + "package.nls.json").flatMap(VSCodeTheme.object) : nil

        themes = found.map { entry in
            let path = VSCodeTheme.path(entry.path, from: folder + "package.json")
            var name = entry.label ?? ""
            if name.count > 2, name.hasPrefix("%"), name.hasSuffix("%") {
                let text = texts?[String(name.dropFirst().dropLast())]
                // Some have a comment beside the text.
                name = text as? String ?? (text as? [String: Any])?["message"] as? String ?? ""
            }
            if name.isEmpty { name = ((entry.path as NSString).lastPathComponent as NSString).deletingPathExtension }
            do throws(ThemeImportProblem) {
                guard let data = path.flatMap(reading) else { throw ThemeImportProblem(message: "Its file is missing.") }
                guard let object = VSCodeTheme.object(data) else { throw ThemeImportProblem(message: "Its file is not JSON.") }
                var theme = try VSCodeTheme.theme(object, path: path ?? "", name: name, reading: reading)
                theme.name = name
                return Entry(name: name, theme: .success(theme))
            } catch {
                return Entry(name: name, theme: .failure(error))
            }
        }
    }
}

enum VSCodeTheme {
    /// Comments and trailing commas are fine in VS Code's files.
    static func object(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any]
    }

    static func isTheme(_ object: [String: Any]) -> Bool {
        object["dark"] == nil && object["light"] == nil
            && (object["colors"] != nil || object["tokenColors"] != nil || object["include"] is String)
    }

    /// `path`, as written in the file at `base`, from the same place as `base`.
    /// Nil when it leads out of there.
    static func path(_ path: String, from base: String) -> String? {
        var parts = base.split(separator: "/").dropLast().map(String.init)
        for part in path.split(separator: "/") where part != "." {
            if part != ".." {
                parts.append(String(part))
            } else if parts.popLast() == nil {
                return nil
            }
        }
        return parts.joined(separator: "/")
    }

    static func theme(
        _ object: [String: Any], path: String, name: String, reading: (String) -> Data?
    ) throws(ThemeImportProblem) -> Theme {
        let all = try colors(object, path: path, reading: reading, depth: 0)
        func color(_ names: String...) -> ClearColor? {
            for name in names { if let color = all[name] { return color } }
            return nil
        }
        // Behind a terminal background that is see-through.
        guard let editor = color("editor.background", "terminal.background")?.rgb else {
            throw ThemeImportProblem(message: "It has no background color.")
        }
        guard let foreground = color("terminal.foreground", "editor.foreground", "foreground") else {
            throw ThemeImportProblem(message: "It has no text color.")
        }
        let background = color("terminal.background")?.over(editor) ?? editor
        let panel = color("sideBar.background")?.over(editor)
        let own = (object["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        return Theme(
            name: own.isEmpty ? name : own,
            colors: Theme.Colors(
                foreground: foreground.over(background).hex, background: background.hex,
                cursor: color("terminalCursor.foreground", "editorCursor.foreground")?.over(background).hex,
                selection: color("terminal.selectionBackground", "editor.selectionBackground")?.over(background).hex,
                palette: Theme.palette(on: background) { all["terminal.ansi" + ansiNames[$0]] },
                panelBackground: panel?.hex,
                appBorder: color("titleBar.activeBackground", "activityBar.background")?.over(panel ?? background).hex))
    }

    private static let ansiNames: [String] = {
        let names = ["Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"]
        return names + names.map { "Bright" + $0 }
    }()

    /// The theme's colors over those of the file it includes.
    private static func colors(
        _ object: [String: Any], path: String, reading: (String) -> Data?, depth: Int
    ) throws(ThemeImportProblem) -> [String: ClearColor] {
        var colors: [String: ClearColor] = [:]
        if let include = object["include"] as? String {
            guard depth < 8 else { throw ThemeImportProblem(message: "It includes too many files, one in another.") }
            guard let file = Self.path(include, from: path), let data = reading(file) else {
                throw ThemeImportProblem(message: "It includes another file, “\(include)”, which is not there.")
            }
            guard let included = Self.object(data) else {
                throw ThemeImportProblem(message: "It includes another file, “\(include)”, which is not JSON.")
            }
            colors = try Self.colors(included, path: file, reading: reading, depth: depth + 1)
        }
        // Older themes have the editor's colors with those of the code, in an entry for no kind of code.
        for entry in object["tokenColors"] as? [[String: Any]] ?? [] where entry["scope"] == nil {
            guard let settings = entry["settings"] as? [String: Any] else { continue }
            for name in ["background", "foreground"] {
                if let color = (settings[name] as? String).flatMap(ClearColor.init(hex:)) { colors["editor." + name] = color }
            }
        }
        for (name, value) in object["colors"] as? [String: Any] ?? [:] {
            if let color = (value as? String).flatMap(ClearColor.init(hex:)) { colors[name] = color }
        }
        return colors
    }
}

/// A color that can be see-through, as other apps have them.
private struct ClearColor {
    let rgb: RGB
    let opacity: Double

    func over(_ background: RGB) -> RGB { PartColor(rgb: rgb, opacity: opacity).solid(on: background, accent: rgb) }

    /// `#rgb`, `#rgba`, `#rrggbb` or `#rrggbbaa`.
    init?(hex: String) {
        guard hex.hasPrefix("#") else { return nil }
        var digits = String(hex.dropFirst())
        if digits.count == 3 || digits.count == 4 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6 || digits.count == 8, digits.allSatisfy(\.isHexDigit), let rgb = RGB(hex: "#" + digits.prefix(6))
        else { return nil }
        self.rgb = rgb
        opacity = digits.count == 8 ? Double(UInt8(digits.suffix(2), radix: 16) ?? 255) / 255 : 1
    }

    /// iTerm2 names the color space, or means macOS's calibrated one, whose
    /// numbers are not those of the same color in sRGB.
    init?(iTerm entry: [String: Any]) {
        let parts = ["Red", "Green", "Blue"].compactMap { (entry[$0 + " Component"] as? NSNumber).map { CGFloat(truncating: $0) } }
        let space: CFString =
            switch entry["Color Space"] as? String {
            case "sRGB": CGColorSpace.sRGB
            case "P3": CGColorSpace.displayP3
            // What AppKit's calibrated colors are in; Core Graphics has no constant for it in Swift.
            default: "kCGColorSpaceGenericRGB" as CFString
            }
        guard parts.count == 3, parts.allSatisfy(\.isFinite), let from = CGColorSpace(name: space),
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
            let color = CGColor(colorSpace: from, components: parts + [1])?.converted(to: sRGB, intent: .defaultIntent, options: nil),
            let converted = color.components, converted.count >= 3
        else { return nil }
        let bytes = converted.prefix(3).map { UInt8((min(max($0, 0), 1) * 255).rounded()) }
        rgb = RGB(red: bytes[0], green: bytes[1], blue: bytes[2])
        opacity = (entry["Alpha Component"] as? NSNumber).map { min(max($0.doubleValue, 0), 1) } ?? 1
    }
}
