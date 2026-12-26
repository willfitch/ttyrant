import AppKit
import SwiftUI
import TTYrantKit

/// Markdown drawn as such, in the app's fonts and the theme's ink: what
/// Claude writes at the end of a turn.
struct MarkdownView: View {
    let text: String
    let font: NSFont
    let codeFont: NSFont
    /// Words of a search to mark.
    var found: SearchQuery?
    /// Whether the search is to scroll to the words here.
    var isTarget = false

    var body: some View {
        ParsedMarkdownView(blocks: MarkdownBlock.parse(text), font: font, codeFont: codeFont, found: found, isTarget: isTarget)
    }
}

/// Markdown already parsed, drawn as `MarkdownView` draws it: for a view
/// that needs the blocks themselves, to go from one to the next.
struct ParsedMarkdownView: View {
    let blocks: [MarkdownBlock]
    let font: NSFont
    let codeFont: NSFont
    var found: SearchQuery?
    var isTarget = false

    var body: some View {
        MarkdownBlocksView(blocks: blocks, font: font, codeFont: codeFont, found: found, isTarget: isTarget)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownBlocksView: View {
    @Environment(\.surface) private var surface
    let blocks: [MarkdownBlock]
    let font: NSFont
    let codeFont: NSFont
    var found: SearchQuery?
    var isTarget = false
    /// The room between blocks: less inside a list's item, whose blocks
    /// belong together.
    var spacing: CGFloat = 12

    /// The room between the lines of one block. Without it wrapped lines sit
    /// as close as a list's items, and the shading of code runs together.
    private static let lineSpacing: CGFloat = 4
    /// The room between a list's items: more than between an item's lines,
    /// so that each item reads as one.
    private static let itemSpacing: CGFloat = 9

    var body: some View {
        let target = isTarget ? found?.best(of: blocks.map(\.words)) : nil
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                if index == target, !block.hasBlocks {
                    view(block, isTarget: true).id(FoundWords.id)
                } else {
                    view(block, isTarget: index == target)
                }
            }
        }
    }

    @ViewBuilder
    private func view(_ block: MarkdownBlock, isTarget: Bool) -> some View {
        switch block {
        case .heading(let level, let runs):
            text(runs)
                .font(Font(NSFont.systemFont(ofSize: font.pointSize + CGFloat(max(0, 4 - level)) * 2, weight: .semibold) as CTFont))
                .foregroundStyle(Color.part(.text, on: surface))
                .padding(.top, 4)
        case .paragraph(let runs):
            text(runs).lineSpacing(Self.lineSpacing).foregroundStyle(Color.part(.text, on: surface))
        case .list(let items, let start):
            let target = isTarget ? found?.best(of: items.map { $0.blocks.map(\.words).joined(separator: "\n") }) : nil
            VStack(alignment: .leading, spacing: Self.itemSpacing) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        marker(item, number: start.map { $0 + index })
                        MarkdownBlocksView(
                            blocks: item.blocks, font: font, codeFont: codeFont, found: found, isTarget: index == target,
                            spacing: Self.itemSpacing)
                    }
                }
            }
        case .code(_, let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(FoundWords.mark(code, found))
                    .font(Font(codeFont as CTFont))
                    .lineSpacing(2)
                    .foregroundStyle(Color.part(.text, on: surface))
                    .fixedSize()
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.part(.text, on: surface).opacity(0.05)))
        case .table(let header, let rows, let alignments):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(Array(header.enumerated()), id: \.offset) { column, cell in
                            text(cell).fontWeight(.semibold).foregroundStyle(Color.part(.text, on: surface))
                                .tableCell(alignments[column])
                        }
                    }
                    .background(Color.part(.text, on: surface).opacity(0.06))
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                                text(cell).foregroundStyle(Color.part(.text, on: surface)).tableCell(alignments[column])
                            }
                        }
                        .background(Color.part(.text, on: surface).opacity(index % 2 == 1 ? 0.025 : 0))
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.part(.separator, on: surface)))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        case .quote(let blocks):
            MarkdownBlocksView(blocks: blocks, font: font, codeFont: codeFont, found: found, isTarget: isTarget)
                .foregroundStyle(Color.part(.secondaryText, on: surface))
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(Color.part(.text, on: surface).opacity(0.2)).frame(width: 2) }
        case .rule:
            Rectangle().fill(Color.part(.separator, on: surface)).frame(height: 1)
        case .html(let html):
            Text(html).font(Font(codeFont as CTFont)).foregroundStyle(Color.part(.secondaryText, on: surface))
        }
    }

    @ViewBuilder
    private func marker(_ item: MarkdownItem, number: Int?) -> some View {
        if let checked = item.checked {
            IconView(checked ? .checkboxChecked : .checkboxUnchecked)
                .foregroundStyle(checked ? Color.part(.added, on: surface) : Color.part(.faintText, on: surface))
        } else {
            Text(number.map { "\($0)." } ?? "•")
                .monospacedDigit()
                .foregroundStyle(Color.part(.faintText, on: surface))
                .frame(minWidth: 14, alignment: .trailing)
        }
    }

    private func text(_ runs: [MarkdownRun]) -> Text {
        MarkdownView.text(runs, font: font, codeFont: codeFont, found: found, on: surface)
    }
}

/// Markdown in one flow for a preview: its bold, code and links set as
/// such, its tables and lists read as lines. A view of its own and equatable,
/// so the Markdown is parsed again only when the text, the font or the theme
/// changes, and not whenever the view around it is drawn.
struct MarkdownPreview: View, Equatable {
    let markdown: String
    /// Never changed once made, so `==` may read it from any thread.
    nonisolated(unsafe) let font: NSFont

    #if DEBUG
    /// The Markdown of each preview built, for the tests.
    @MainActor static var built: [String] = []
    #endif

    nonisolated static func == (one: Self, other: Self) -> Bool {
        one.markdown == other.markdown && one.font == other.font
    }

    var body: some View {
        #if DEBUG
        let _ = Self.built.append(markdown)
        #endif
        MarkdownView.text(
            MarkdownBlock.preview(markdown), font: font,
            codeFont: .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular))
    }
}

extension MarkdownView {
    /// A block's runs, each set as Markdown asked.
    static func text(_ runs: [MarkdownRun], font: NSFont, codeFont: NSFont, found: SearchQuery? = nil, on surface: ThemeSurface = .panel) -> Text {
        var styled = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            if run.isCode {
                piece.font = Font(codeFont as CTFont)
                piece.backgroundColor = Color.part(.text, on: surface).opacity(0.08)
            } else if run.isBold || run.isItalic {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if run.isBold { traits.insert(.bold) }
                if run.isItalic { traits.insert(.italic) }
                let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
                piece.font = Font((NSFont(descriptor: descriptor, size: font.pointSize) ?? font) as CTFont)
            }
            if run.isStruck { piece.strikethroughStyle = .single }
            if let link = run.link, let url = URL(string: link), url.scheme == "https" || url.scheme == "http" {
                piece.link = url
                piece.underlineStyle = .single
            }
            styled += piece
        }
        return Text(FoundWords.mark(styled, found))
    }
}

private extension View {
    func tableCell(_ alignment: MarkdownAlignment) -> some View {
        let frame: Alignment =
            switch alignment {
            case .leading: .leading
            case .center: .center
            case .trailing: .trailing
            }
        return padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: frame)
    }
}

/// The words a search led to, marked as Find marks them.
enum FoundWords {
    /// The view to scroll to.
    static let id = "found words"

    static func mark(_ text: String, _ query: SearchQuery?) -> AttributedString { mark(AttributedString(text), query) }

    /// `current` marks them as the match Find is at, apart from the others.
    static func mark(_ text: AttributedString, _ query: SearchQuery?, current: Bool = false) -> AttributedString {
        guard let query else { return text }
        var marked = text
        let plain = String(text.characters)
        for range in query.ranges(in: plain) {
            let start = marked.index(
                marked.startIndex, offsetByCharacters: plain.distance(from: plain.startIndex, to: range.lowerBound))
            let end = marked.index(start, offsetByCharacters: plain.distance(from: range.lowerBound, to: range.upperBound))
            marked[start..<end].backgroundColor = current ? .orange : Color(nsColor: .findHighlightColor)
            marked[start..<end].foregroundColor = .black
        }
        return marked
    }
}

private extension MarkdownBlock {
    /// Whether it is made of blocks, one of which is the one to scroll to.
    var hasBlocks: Bool {
        switch self {
        case .list, .quote: true
        default: false
        }
    }
}

extension MarkdownBlock {
    /// Its text as it is shown.
    var words: String {
        func text(_ runs: [MarkdownRun]) -> String { runs.map(\.text).joined() }
        return switch self {
        case .heading(_, let runs), .paragraph(let runs): text(runs)
        case .list(let items, _): items.flatMap(\.blocks).map(\.words).joined(separator: "\n")
        case .code(_, let code): code
        case .table(let header, let rows, _): ([header] + rows).flatMap { $0.map(text) }.joined(separator: "\n")
        case .quote(let blocks): blocks.map(\.words).joined(separator: "\n")
        case .rule: ""
        case .html(let html): html
        }
    }
}
