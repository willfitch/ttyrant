/// A named look for the whole window: the app's border and panels, and what a
/// terminal is drawn in. A theme with a dark and a light half follows the
/// system; one with a single half looks the same in both modes. The config file picks one with `colors.theme`; a change
/// to one is kept in its own file (see `ThemeLibrary`).
public struct Theme: Equatable, Identifiable, Sendable {
    /// The colors of one half.
    public struct Colors: Equatable, Sendable {
        public var foreground: String
        /// Behind the terminals, and the panes that share their background.
        public var background: String
        /// Nil leaves the cursor in the terminal's own color.
        public var cursor: String?
        /// Behind selected text, as the theme's authors publish it for terminals.
        /// Nil makes one from the background.
        public var selection: String?
        /// Black, red, green, yellow, blue, magenta, cyan and white, then the
        /// bright eight.
        public var palette: [String]
        /// Behind the side panels. The tab bar is a shade of it.
        public var panelBackground: String
        /// The frame around the panels, and what is drawn as one shape with
        /// it: the strip under the tabs, the selected tab and the status bar.
        public var appBorder: String
        /// An agent's usage toward its `/clear` mark: with room to spare,
        /// halfway, and at the mark. Between them the color blends.
        public var usage = Appearance.defaultAgentUsageColors
        /// The parts of the app with a color of their own. The rest follow the
        /// other colors, and keep following them when those change.
        public var parts: [ThemePart: String] = [:]

        /// Without colors of their own, the panels take the terminal's
        /// background and the border a shade of the panels'.
        public init(
            foreground: String, background: String, cursor: String? = nil, selection: String? = nil, palette: [String],
            panelBackground: String? = nil, appBorder: String? = nil
        ) {
            self.foreground = foreground
            self.background = background
            self.cursor = cursor
            self.selection = selection
            self.palette = palette
            let panel = panelBackground ?? background
            self.panelBackground = panel
            self.appBorder = appBorder ?? RGB(hex: panel).map { ChromeShades(background: $0).tab.hex } ?? panel
        }
    }

    /// The font of the terminals.
    public struct Font: Equatable, Sendable {
        /// Nil is the system's monospaced font.
        public var family: String?
        public var size: Double
        /// Whether text a program marks as bold is drawn in a heavier font.
        public var bold: Bool

        public init(family: String? = nil, size: Double = Appearance.defaultFontSize, bold: Bool = false) {
            self.family = family
            self.size = size
            self.bold = bold
        }
    }

    /// The name the config file uses, and the name of the theme's own file.
    public private(set) var id: String
    /// The name the settings window shows.
    public var name: String
    /// At least one of them is there.
    private var ownDark: Colors?
    private var ownLight: Colors?
    /// What the theme looks like while the system is dark: its only colors
    /// when it has one half, and a change to them is a change to that half.
    public var dark: Colors {
        get { ownDark ?? ownLight! }
        set { if ownDark == nil { ownLight = newValue } else { ownDark = newValue } }
    }
    /// The same while the system is light.
    public var light: Colors {
        get { ownLight ?? ownDark! }
        set { if ownLight == nil { ownDark = newValue } else { ownLight = newValue } }
    }
    /// How solid the terminals' background is, from 1, solid, down: what is
    /// behind the window shows through it. Text stays as it is.
    public var backgroundOpacity = 1.0
    /// Whether what shows through the background is blurred.
    public var backgroundBlur = false
    /// Nil uses the config file's.
    public var font: Font?
    public var cursorShape = CursorShape.block
    /// Whether the cursor blinks or stays solid. A program can still ask
    /// for its own cursor; this is what it gets otherwise.
    public var cursorBlinks = true

    public init(id: String, name: String, dark: Colors, light: Colors) {
        self.id = id
        self.name = name
        ownDark = dark
        ownLight = light
    }

    public enum Half: String, Sendable {
        case dark, light
    }

    /// A theme with one half, or nil without any.
    init?(id: String, name: String, dark: Colors?, light: Colors?) {
        guard dark != nil || light != nil else { return nil }
        self.id = id
        self.name = name
        ownDark = dark
        ownLight = light
    }

    /// The half of a theme that has just one.
    public var onlyHalf: Half? { ownLight == nil ? .dark : ownDark == nil ? .light : nil }

    /// Gives a theme with one half the other, from the standard theme.
    public mutating func addMissingHalf() {
        if ownDark == nil { ownDark = Theme.standard.dark }
        if ownLight == nil { ownLight = Theme.standard.light }
    }

    /// The same look under another id and name.
    public func copy(id: String, name: String) -> Theme {
        var copy = self
        copy.id = id
        copy.name = name
        return copy
    }

    /// The built-in theme with this id, as shipped.
    public static func builtIn(_ id: String) -> Theme? { builtIns.first { $0.id == id } }
    public var isBuiltIn: Bool { Theme.builtIn(id) != nil }
    /// Whether it is a built-in theme with changes.
    public var isEdited: Bool { Theme.builtIn(id).map { $0 != self } ?? false }

    /// What the app looks like when the file names no theme. The dark half's
    /// background, text and cyan were sampled from the terminal the app
    /// replaced; the rest is a soft set made to sit beside them. The light
    /// half is the same, turned over.
    public static let standard = Theme(
        id: "soft", name: "Soft",
        dark: Colors(
            foreground: "#d2d4da", background: "#17191d",
            palette: [
                "#33373f", "#cf9a9a", "#9bc59d", "#cfc692", "#94aacf", "#bd9fcc", "#8cbdc3", "#d2d4da",
                "#555b66", "#deb0b0", "#b0d6b2", "#ddd5a8", "#abbede", "#ceb5da", "#a5d0d5", "#eceef2",
            ]),
        light: Colors(
            foreground: "#2f333a", background: "#f7f7f5",
            palette: [
                "#2f333a", "#b04f4f", "#4b8650", "#957f28", "#4a6ca8", "#8a5aa2", "#3b8790", "#b9bdc5",
                "#5f6570", "#c46464", "#5c9a61", "#a9933a", "#5e81bd", "#9f70b7", "#4f9ca5", "#e4e6ea",
            ]))

    public static let builtIns: [Theme] = [
        standard,
        Theme(
            id: "classic", name: "Classic",
            dark: Colors(
                foreground: "#dcdcdc", background: "#15191f", selection: "#b3d7ff",
                palette: [
                    "#14191e", "#b43c2a", "#00c200", "#c7c400", "#2744c7", "#c040be", "#00c5c7", "#c7c7c7",
                    "#686868", "#dd7975", "#58e790", "#ece100", "#a7abf2", "#e17ee1", "#60fdff", "#ffffff",
                ]),
            light: Colors(
                foreground: "#000000", background: "#ffffff", selection: "#b3d7ff",
                palette: [
                    "#000000", "#b43c2a", "#00a600", "#999900", "#2744c7", "#b200b2", "#00a6b2", "#bfbfbf",
                    "#666666", "#e50000", "#00d900", "#b3b300", "#0000ff", "#e500e5", "#00b8c8", "#e5e5e5",
                ])),
        // Mocha, and Latte from Catppuccin's iTerm port.
        Theme(
            id: "catppuccin", name: "Catppuccin",
            dark: Colors(
                foreground: "#cdd6f4", background: "#1e1e2e", cursor: "#f5e0dc", selection: "#585b70",
                palette: [
                    "#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de",
                    "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8",
                ]),
            light: Colors(
                foreground: "#4c4f69", background: "#eff1f5", cursor: "#dc8a78", selection: "#acb0be",
                palette: [
                    "#5c5f77", "#d20f39", "#40a02b", "#df8e1d", "#1e66f5", "#ea76cb", "#179299", "#acb0be",
                    "#6c6f85", "#de293e", "#49af3d", "#eea02d", "#456eff", "#fe85d8", "#2d9fa8", "#bcc0cc",
                ])),
        // The light half is Alucard, from Dracula's specification.
        Theme(
            id: "dracula", name: "Dracula",
            dark: Colors(
                foreground: "#f8f8f2", background: "#282a36", selection: "#44475a",
                palette: [
                    "#21222c", "#ff5555", "#50fa7b", "#f1fa8c", "#bd93f9", "#ff79c6", "#8be9fd", "#f8f8f2",
                    "#6272a4", "#ff6e6e", "#69ff94", "#ffffa5", "#d6acff", "#ff92df", "#a4ffff", "#ffffff",
                ]),
            light: Colors(
                foreground: "#1f1f1f", background: "#fffbeb", selection: "#cfcfde",
                palette: [
                    "#fffbeb", "#cb3a2a", "#14710a", "#846e15", "#644ac9", "#a3144d", "#036a96", "#1f1f1f",
                    "#6c664b", "#d74c3d", "#198d0c", "#9e841a", "#7862d0", "#bf185a", "#047fb4", "#2c2b31",
                ])),
        // Both halves are gruvbox.vim's terminal colors. Its selection is inverted, so it is the text's color.
        Theme(
            id: "gruvbox", name: "Gruvbox",
            dark: Colors(
                foreground: "#ebdbb2", background: "#282828", selection: "#ebdbb2",
                palette: [
                    "#282828", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#a89984",
                    "#928374", "#fb4934", "#b8bb26", "#fabd2f", "#83a598", "#d3869b", "#8ec07c", "#ebdbb2",
                ]),
            light: Colors(
                foreground: "#3c3836", background: "#fbf1c7", selection: "#3c3836",
                palette: [
                    "#fbf1c7", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#7c6f64",
                    "#928374", "#9d0006", "#79740e", "#b57614", "#076678", "#8f3f71", "#427b58", "#3c3836",
                ])),
        // Nord publishes no light terminal colors. The light half is ours: its Snow Storm
        // and Polar Night colors turned over, and its hues darkened to read on them.
        Theme(
            id: "nord", name: "Nord",
            dark: Colors(
                foreground: "#d8dee9", background: "#2e3440", selection: "#4c566a",
                palette: [
                    "#3b4252", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#88c0d0", "#e5e9f0",
                    "#4c566a", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#8fbcbb", "#eceff4",
                ]),
            light: Colors(
                foreground: "#2e3440", background: "#eceff4", selection: "#c9d2e1",
                palette: [
                    "#3b4252", "#a5434d", "#5b7a42", "#8f6a1b", "#4a6c96", "#85597d", "#3a7585", "#c2c9d6",
                    "#4c566a", "#bf616a", "#6b8c50", "#a37b26", "#5e81ac", "#966a8f", "#468391", "#d8dee9",
                ])),
        Theme(
            id: "solarized", name: "Solarized",
            dark: Colors(
                foreground: "#839496", background: "#002b36", cursor: "#93a1a1", selection: "#073642",
                palette: solarized),
            light: Colors(
                foreground: "#657b83", background: "#fdf6e3", cursor: "#586e75", selection: "#eee8d5",
                palette: solarized)),
        // Night, and Day from its Alacritty and kitty ports.
        Theme(
            id: "tokyo-night", name: "Tokyo Night",
            dark: Colors(
                foreground: "#c0caf5", background: "#1a1b26", selection: "#283457",
                palette: [
                    "#15161e", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#a9b1d6",
                    "#414868", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#c0caf5",
                ]),
            light: Colors(
                foreground: "#3760bf", background: "#e1e2e7", selection: "#b7c1e3",
                palette: [
                    "#b4b5b9", "#f52a65", "#587539", "#8c6c3e", "#2e7de9", "#9854f1", "#007197", "#6172b0",
                    "#a1a6c5", "#ff4774", "#5c8524", "#a27629", "#358aff", "#a463ff", "#007ea8", "#3760bf",
                ])),
    ]

    /// Solarized's sixteen, the same in both halves by design.
    private static let solarized = [
        "#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
        "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3",
    ]
}
