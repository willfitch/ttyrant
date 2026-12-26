import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the Diff panel shows: one file's change, in the index or in the
/// working tree. The window controller fills it when a file is clicked in
/// the Git panel and again whenever the repository changes.
@MainActor
@Observable
final class DiffPanelModel {
    struct Subject: Equatable {
        var root: String
        var file: GitFile
        /// Whether it is the change in the index that is shown.
        var staged: Bool
    }

    var subject: Subject? {
        didSet {
            if subject?.file.path != oldValue?.file.path { highlight() }
        }
    }
    /// Nil until git has answered.
    var diff: GitDiff? {
        didSet { highlight() }
    }
    var font = NSFont.systemFont(ofSize: 13)
    /// The font of the diff's lines.
    var codeFont = NSFont(name: "Monaco", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    var codeColors = CodeColors(Appearance())
    /// Whether a long line wraps, or runs on to be scrolled to.
    var wraps = true
    /// Whether code is colored by its language.
    var colorsSyntax = true {
        didSet {
            if colorsSyntax != oldValue { highlight() }
        }
    }
    /// Each line's tokens by its id; empty when the file's language is not
    /// known, and the lines are drawn plain.
    private(set) var tokens: [Int: [CodeToken]] = [:]

    @ObservationIgnored var onHide: () -> Void = {}
    /// Stages the change on show, or unstages it.
    @ObservationIgnored var onToggleStaged: (Subject) -> Void = { _ in }

    private func highlight() {
        guard colorsSyntax, let diff, let path = subject?.file.path, let language = CodeLanguage.forPath(path) else {
            if !tokens.isEmpty { tokens = [:] }
            return
        }
        tokens = diff.tokens(in: language)
    }
}

/// The colors code is drawn in, from the theme's sixteen colors, so a diff
/// follows the theme as the terminal does.
struct CodeColors: Equatable {
    var keyword: Color
    var typeName: Color
    var string: Color
    var number: Color
    var comment: Color

    /// The sixteen are made for the terminal's background. On a surface that is
    /// light when that one is dark, or the other way around, they are moved as
    /// far as it takes to read there.
    init(_ appearance: Appearance, on surface: ThemeSurface = .center) {
        let palette = appearance.ansiHexes
        let colors = appearance.colors
        let background = colors.background(of: surface)
        let isTurnedOver = background.isLight != colors.background(of: .center).isLight
        let ink = background.isLight ? RGB(red: 0, green: 0, blue: 0) : RGB(red: 255, green: 255, blue: 255)
        func color(_ index: Int, _ fallback: NSColor) -> Color {
            guard palette.indices.contains(index), let own = RGB(hex: palette[index]) else { return Color(nsColor: fallback) }
            let shown = isTurnedOver ? own.readable(on: background, toward: ink) : own
            return Color(nsColor: NSColor(hex: shown.hex) ?? fallback)
        }
        keyword = color(13, .systemPurple)
        typeName = color(14, .systemCyan)
        string = color(2, .systemGreen)
        number = color(3, .systemYellow)
        comment = color(8, .systemGray)
    }

    func color(_ kind: CodeToken.Kind) -> Color {
        switch kind {
        case .keyword: keyword
        case .typeName: typeName
        case .string: string
        case .number: number
        case .comment: comment
        // Not in a diff, whose tokenizer does not tell these.
        case .command: typeName
        case .quotedName: string
        case .parameter, .variable, .option: number
        }
    }
}

struct DiffPanelView: View {
    let model: DiffPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: DiffPanelModel) -> NSView {
        let view = NSHostingView(rootView: DiffPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }
    private var codeFont: Font { Font(model.codeFont as CTFont) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let subject = model.subject {
                if let diff = model.diff {
                    if diff.lines.isEmpty {
                        message(subject.staged ? "Nothing staged in this file." : "No changes in this file.")
                    } else {
                        lines(diff)
                    }
                } else {
                    message("Loading…")
                }
            } else {
                message("Click a file in the Git panel to see its changes.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let subject = model.subject {
                Text((subject.file.path as NSString).lastPathComponent)
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.part(.text))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                    .help(subject.file.path)
                Text(subject.staged ? "Staged" : "Working tree")
                    .font(font)
                    .foregroundStyle(Color.part(.faintText))
                    .lineLimit(1)
                if let diff = model.diff {
                    if diff.added > 0 {
                        Text("+\(diff.added)").foregroundStyle(Color.part(.added)).fixedSize()
                    }
                    if diff.deleted > 0 {
                        Text("−\(diff.deleted)").foregroundStyle(Color.part(.deleted)).fixedSize()
                    }
                }
                Spacer(minLength: 4)
                PanelHeaderButton(
                    icon: subject.staged ? .subtractCircle : .addCircle,
                    help: subject.staged ? "Unstage This File" : "Stage This File",
                    action: { model.onToggleStaged(subject) })
            } else {
                Text("Diff")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.part(.text))
                Spacer()
            }
            PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
        }
        .font(font)
        .monospacedDigit()
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 40)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(font)
            .multilineTextAlignment(.center)
            .foregroundStyle(Color.part(.faintText))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lines(_ diff: GitDiff) -> some View {
        // Wide enough for the largest line number on show.
        let largest = diff.lines.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
        let digits = CGFloat(max(2, String(largest).count))
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: model.codeFont]).width
        let numberWidth = digits * digitWidth + 4
        return GeometryReader { geometry in
            ScrollView(model.wraps ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.lines) { line in
                        DiffLineRow(
                            line: line, tokens: model.tokens[line.id], colors: model.codeColors,
                            numberWidth: numberWidth, wraps: model.wraps)
                    }
                }
                // Rows shorter than the widest still fill the panel.
                .frame(minWidth: geometry.size.width, alignment: .leading)
                .font(codeFont)
                .padding(.bottom, 10)
            }
        }
    }
}

struct DiffLineRow: View {
    @Environment(\.surface) private var surface
    let line: GitDiff.Line
    /// Nil draws the text plain, in one color.
    let tokens: [CodeToken]?
    let colors: CodeColors
    let numberWidth: CGFloat
    let wraps: Bool
    /// What Find looks for, and whether it is at this line.
    var found: SearchQuery?
    var isCurrent = false

    // What is beside the text of a line of code, but for its numbers, and on
    // each side of a note. `DiffHeights` counts on them.
    static let besideCode = leading + signWidth + trailing
    static let notePadding: CGFloat = 10
    private static let leading: CGFloat = 6
    private static let signWidth: CGFloat = 16
    private static let trailing: CGFloat = 8

    private var sign: String {
        switch line.kind {
        case .added: "+"
        case .deleted: "−"
        default: " "
        }
    }

    private var tint: Color {
        switch line.kind {
        case .added: Color.part(.added, on: surface)
        case .deleted: Color.part(.deleted, on: surface)
        default: .clear
        }
    }

    /// The line's text, its tokens colored; the rest takes the row's color.
    private var code: AttributedString {
        guard !line.text.isEmpty else { return AttributedString(" ") }
        guard let tokens, !tokens.isEmpty else { return AttributedString(line.text) }
        let text = line.text
        let length = text.utf16.count
        var result = AttributedString()
        var position = 0
        func piece(_ start: Int, _ end: Int) -> AttributedString {
            let from = String.Index(utf16Offset: start, in: text)
            let to = String.Index(utf16Offset: end, in: text)
            return AttributedString(String(text[from..<to]))
        }
        for token in tokens {
            let start = max(token.range.location, position)
            let end = min(token.range.location + token.range.length, length)
            guard start < end else { continue }
            if start > position { result += piece(position, start) }
            var colored = piece(start, end)
            colored.foregroundColor = colors.color(token.kind)
            result += colored
            position = end
        }
        if position < length { result += piece(position, length) }
        return result
    }

    var body: some View {
        switch line.kind {
        case .hunk:
            Text(line.text)
                .foregroundStyle(Color.part(.hunk, on: surface))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.part(.hunk, on: surface).opacity(0.10))
        case .note:
            Text(line.text)
                .italic()
                .foregroundStyle(Color.part(.faintText, on: surface))
                .padding(.horizontal, Self.notePadding)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .context, .added, .deleted:
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(line.old.map(String.init) ?? "")
                    .frame(width: numberWidth, alignment: .trailing)
                Text(line.new.map(String.init) ?? "")
                    .frame(width: numberWidth, alignment: .trailing)
                Text(sign)
                    .foregroundStyle(tint)
                    .frame(width: Self.signWidth)
                // By default a long line wraps: the dock is narrow, and
                // scrolling sideways to read one line hides the rest.
                Text(FoundWords.mark(code, found, current: isCurrent))
                    .foregroundStyle(Color.part(line.kind == .context ? .secondaryText : .text, on: surface))
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: !wraps, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(Color.part(.faintText, on: surface))
            .padding(.leading, Self.leading)
            .padding(.trailing, Self.trailing)
            .padding(.vertical, 1)
            .background(tint.opacity(line.kind == .context ? 0 : 0.14))
        }
    }
}
