import AppKit
import SwiftUI
import TTYrantKit

/// One turn of an agent's: the prompt, how it went, the subagents it
/// started, the files it changed and the commands that failed. A click
/// reviews the turn in a tab of its own; a click on a file goes straight to
/// that file's change there, and one on a subagent opens that in a tab.
///
/// Equatable, so that a change to the agent, as every tool call is, draws
/// only the cards it changes. The closures are left out, as they cannot be
/// compared: they may depend only on what is.
struct TurnCard: View, Equatable {
    /// The agent's pane, which the closures act on.
    let pane: String
    let turn: Agent.Turn
    /// The panel's font, which Claude's Markdown is set in. Never changed
    /// once made, so `==` may read it from any thread.
    nonisolated(unsafe) var font = NSFont.systemFont(ofSize: 13)
    /// Reviews the turn, at a file when one was clicked.
    var review: (String?) -> Void = { _ in }
    /// Opens one of the turn's subagents, by its id, in a tab of its own.
    var openSubagent: (String) -> Void = { _ in }
    /// Marks the turn reviewed, or not, without opening its review.
    var markReviewed: (Bool) -> Void = { _ in }
    /// Removes the turn from the panel and from where it is saved.
    var remove: () -> Void = {}
    /// What the search found here: the turn is shown whole, the words marked.
    var found: SearchQuery?
    /// Folds a found turn back to a card like the others.
    var fold: () -> Void = {}

    /// How many files a card lists before it folds the rest away.
    static let shownFiles = 8
    /// How many subagents a card lists before it folds the rest away.
    static let shownSubagents = 5

    #if DEBUG
    /// The prompt of each card built, for the tests.
    @MainActor static var built: [String] = []
    #endif

    nonisolated static func == (one: Self, other: Self) -> Bool {
        one.pane == other.pane && one.turn == other.turn && one.found == other.found && one.font == other.font
    }

    @State private var showsAllFiles = false
    @State private var showsAllSubagents = false
    @State private var isHovered = false

    var body: some View {
        #if DEBUG
        let _ = Self.built.append(turn.prompt)
        #endif
        VStack(alignment: .leading, spacing: 6) {
            Text(FoundWords.mark(turn.prompt.isEmpty ? "(no text)" : turn.prompt, found))
                .lineLimit(found == nil ? 3 : nil)
                .id(foundPlace == .prompt ? FoundWords.id : "prompt")
                .foregroundStyle(Color.part(turn.prompt.isEmpty ? .faintText : .text))
                .frame(maxWidth: .infinity, alignment: .leading)
                // Clear of the review mark in the corner.
                .padding(.trailing, marksWidth)
            standing
            if turn.isRunning, let call = turn.tools.last {
                // The latest call, kept until the next: steady, where the
                // call in progress would flash on and off.
                Text(call.line)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color.part(.secondaryText))
                    .help(call.line)
            }
            subagents
            files
            ForEach(turn.openedPullRequests ?? [], id: \.self) { url in
                if let link = URL(string: url) {
                    Link(destination: link) {
                        Label { Text(FoundWords.mark(Self.opened(url), found)) } icon: { IconView(.merge, size: 14) }
                    }
                    .foregroundStyle(Color.part(.text))
                    .help(url)
                    .id(foundPlace == .pullRequest ? FoundWords.id : url)
                }
            }
            failures
            if let message = turn.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                if found != nil {
                    let codeFont = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                    MarkdownView(text: message, font: font, codeFont: codeFont, found: found, isTarget: foundPlace == .message)
                } else {
                    MarkdownPreview(markdown: message, font: font)
                        .equatable()
                        .lineLimit(3)
                        .foregroundStyle(Color.part(.secondaryText))
                        .help(message)
                }
            }
            if found != nil {
                Button("Show less", action: fold).buttonStyle(.plain).foregroundStyle(Color.part(.secondaryText))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.part(isHovered ? .turnHover : turn.isRunning ? .runningTurn : .turn)))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(
                    found != nil
                        ? Color.part(.accent)
                        : turn.isRunning
                        ? Color.part(.working).opacity(0.5)
                        : turn.needsReview ? Color.part(.review).opacity(0.45) : Color.part(.separator)))
        .overlay(alignment: .topTrailing) {
            HStack(spacing: Self.markSpacing) {
                // A running turn stays: its hooks still write to it.
                if !turn.isRunning { CornerButton(icon: .delete, help: "Remove Turn", action: remove) }
                if showsReviewMark { ReviewMark(reviewed: turn.reviewed) { markReviewed(!turn.reviewed) } }
            }
            .padding(7)
        }
        .contentShape(Rectangle())
        .textSelection(.disabled)
        .onTapGesture { review(nil) }
        .onHover { isHovered = $0 }
        .help("Review this turn")
    }

    private enum Place { case prompt, message, files, pullRequest }

    /// What the card says of a pull request opened in the turn.
    private static func opened(_ url: String) -> String {
        "Opened PR \(PullRequest.number(of: url).map(String.init) ?? url)"
    }

    /// Where in the card to scroll to.
    private var foundPlace: Place? {
        guard let found else { return nil }
        let files = turn.parts.flatMap { $0.files ?? [] }.map(\.path).joined(separator: "\n")
        let places: [Place] = [.prompt, .message, .files, .pullRequest]
        let pulls = (turn.openedPullRequests ?? []).map { Self.opened($0) + " " + $0 }.joined(separator: "\n")
        return found.best(of: [turn.prompt, turn.message ?? "", files, pulls]).map { places[$0] } ?? .prompt
    }

    /// The changed file the words are in.
    private var foundFile: String? {
        let files = turn.parts.flatMap { $0.files ?? [] }.map(\.path)
        return found?.best(of: files).map { files[$0] }
    }

    private static let markSpacing: CGFloat = 3

    /// The room the marks in the corner take from the prompt.
    private var marksWidth: CGFloat {
        let count = (turn.isRunning ? 0 : 1) + (showsReviewMark ? 1 : 0)
        return count == 0 ? 0 : CGFloat(count) * (ReviewMark.size + Self.markSpacing)
    }

    /// Whether the card has the button that marks it reviewed or takes that back.
    private var showsReviewMark: Bool { turn.reviewed || turn.needsReview }

    /// What marks a turn that waits for review.

    /// How it went: running or how it ended, how long, how many tool calls.
    private var standing: some View {
        HStack(spacing: 6) {
            let (label, color) = Self.label(turn)
            Text(label).foregroundStyle(color)
            ElapsedTime(since: turn.started, until: turn.ended)
            if turn.toolCount > 0 {
                Text("·")
                Text(turn.toolCount == 1 ? "1 tool call" : "\(turn.toolCount) tool calls").monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.part(.faintText))
        .lineLimit(1)
    }

    static func label(_ turn: Agent.Turn) -> (String, Color) {
        switch turn.end {
        case nil: ("Working", Color.part(.working))
        case .finished: ("Finished", Color.part(.secondaryText))
        case .interrupted: ("Interrupted", Color.part(.warning))
        case .failed: ("Failed", Color.part(.blocked))
        }
    }

    /// The repositories worth a line: every one that has changes, else
    /// the first, to say there were none.
    private var shownParts: [Agent.Turn.Part] {
        let changed = turn.parts.filter { $0.files?.isEmpty == false }
        return changed.isEmpty ? Array(turn.parts.prefix(1)) : changed
    }

    @ViewBuilder
    private var files: some View {
        let parts = shownParts
        if parts.isEmpty {
            Text(turn.looked ? "Not in a git repository" : "Looking at changes…").foregroundStyle(Color.part(.faintText))
        } else {
            // The repository is named when the turn moved into another one.
            let names = turn.parts.count > 1
            VStack(alignment: .leading, spacing: 1) {
                ForEach(parts) { part in
                    if names {
                        Label((part.root as NSString).lastPathComponent, icon: .branch, size: 14)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.part(.secondaryText))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(PathDisplay.abbreviated(part.root, home: NSHomeDirectory()))
                            .padding(.top, part.id == parts.first?.id ? 0 : 4)
                    }
                    partFiles(part)
                }
            }
        }
    }

    @ViewBuilder
    private func partFiles(_ part: Agent.Turn.Part) -> some View {
        if let files = part.files {
            if files.isEmpty {
                Text("No files changed").foregroundStyle(Color.part(.faintText))
            } else {
                let shown = showsAllFiles || found != nil ? files : Array(files.prefix(Self.shownFiles))
                ForEach(shown) { file in
                    TurnFileRow(file: file, found: found) { review(file.path) }
                        .id(foundPlace == .files && file.path == foundFile ? FoundWords.id : "file:\(part.root)/\(file.path)")
                }
                if files.count > Self.shownFiles, found == nil {
                    Button(showsAllFiles ? "Show fewer" : "\(files.count - Self.shownFiles) more files") {
                        showsAllFiles.toggle()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.part(.secondaryText))
                    .padding(.top, 2)
                }
            }
        } else {
            Text("Looking at changes…").foregroundStyle(Color.part(.faintText))
        }
    }

    /// The subagents the turn started, running or done, oldest first. The
    /// latest show when there are many: those are the ones still at work.
    @ViewBuilder
    private var subagents: some View {
        if !turn.subagents.isEmpty {
            let all = turn.subagents
            let shown = showsAllSubagents ? all : Array(all.suffix(Self.shownSubagents))
            VStack(alignment: .leading, spacing: 1) {
                if all.count > Self.shownSubagents {
                    Button(showsAllSubagents ? "Show fewer" : "\(all.count - Self.shownSubagents) earlier subagents") {
                        showsAllSubagents.toggle()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.part(.secondaryText))
                    .padding(.bottom, 2)
                }
                ForEach(shown) { subagent in
                    SubagentRow(subagent: subagent, isCompact: true) { openSubagent(subagent.id) }
                }
            }
        }
    }

    @ViewBuilder
    private var failures: some View {
        let failed = turn.failedCommands
        if !failed.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(failed.suffix(3)) { call in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        IconView(.dismissCircleFilled, size: 12)
                            .foregroundStyle(Color.part(.blocked))
                            .help("Failed command")
                        Text(call.detail ?? call.name)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(Color.part(.text))
                            .help(call.detail ?? call.name)
                    }
                }
                if failed.count > 3 {
                    Text("\(failed.count - 3) more failed").foregroundStyle(Color.part(.faintText))
                }
            }
        }
    }
}

/// The button in a card's corner that marks the turn reviewed: a check in the
/// review color until then, a green one after, which takes the mark back.
private struct ReviewMark: View {
    static var size: CGFloat { CornerButton.size }
    let reviewed: Bool
    let action: () -> Void

    var body: some View {
        CornerButton(
            icon: .checkmarkBold, iconSize: 12, color: reviewed ? Color.part(.added) : Color.part(.review),
            help: reviewed ? "Reviewed: click to mark it not reviewed" : "Mark Reviewed",
            label: reviewed ? "Mark Not Reviewed" : "Mark Reviewed", action: action)
    }
}

/// A round button of macOS in the corner of a card or over a row. A button,
/// so its click is not the card's.
struct CornerButton: View {
    static let size: CGFloat = 22
    let icon: Icon
    var iconSize: CGFloat = 14
    /// The color of its icon, when not the usual one.
    var color: Color?
    let help: String
    /// What VoiceOver calls it, when not its help.
    var label: String?
    /// Whether it covers what is behind it, for one that lies over text.
    var isOpaque = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            IconView(icon, size: iconSize).foregroundStyle(color ?? .primary)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .frame(width: Self.size, height: Self.size)
        .background { if isOpaque { Circle().fill(Color.part(.tabBar)) } }
        .help(help)
        .accessibilityLabel(label ?? help)
    }
}

/// A file a turn changed: its name, its folder, and its line counts.
private struct TurnFileRow: View {
    let file: GitSnapshot.File
    var found: SearchQuery?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        // A button, not a tap on text: the detail view's text is
        // selectable, and selectable text takes the click for itself.
        Button(action: action) {
            HStack(spacing: 6) {
                Text(FoundWords.mark((file.path as NSString).lastPathComponent, found))
                    .foregroundStyle(Color.part(.text))
                    .underline(isHovered)
                    .lineLimit(1)
                    .layoutPriority(1)
                let folder = (file.path as NSString).deletingLastPathComponent
                if !folder.isEmpty {
                    Text(FoundWords.mark(folder, found))
                        .foregroundStyle(Color.part(.faintText))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 4)
                if let added = file.added, let deleted = file.deleted {
                    if added > 0 { Text("+\(added)").foregroundStyle(Color.part(.added)).fixedSize() }
                    if deleted > 0 { Text("−\(deleted)").foregroundStyle(Color.part(.deleted)).fixedSize() }
                } else {
                    Text(file.isTooLarge == true ? "too large" : "binary").foregroundStyle(Color.part(.faintText)).fixedSize()
                }
            }
            .monospacedDigit()
            .padding(.vertical, 2)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 4).fill(isHovered ? Color.part(.rowHover) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help("Review this turn at \(file.path)")
    }
}

/// A subagent, running or done: what it is and how long it ran. A click
/// opens it in a tab of its own.
struct SubagentRow: View {
    let subagent: Agent.Subagent
    /// On one line, as a turn's card lists it.
    var isCompact = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        // A button, not a tap on text: see `TurnFileRow`.
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isCompact {
                    IconView(.stack, size: 12)
                        .foregroundStyle(subagent.isRunning ? Color.part(.working) : Color.part(.faintText))
                    Text(subagent.title).foregroundStyle(Color.part(.text)).underline(isHovered).lineLimit(1).layoutPriority(1)
                    if let subtitle = subagent.subtitle {
                        Text(subtitle).foregroundStyle(Color.part(.faintText)).lineLimit(1)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(subagent.title).foregroundStyle(Color.part(.text)).underline(isHovered).lineLimit(2)
                        if let subtitle = subagent.subtitle {
                            Text(subtitle).foregroundStyle(Color.part(.faintText)).lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 4)
                ElapsedTime(since: subagent.started, until: subagent.ended)
                    .foregroundStyle(Color.part(.faintText))
                    .fixedSize()
            }
            .padding(.vertical, 2)
            .padding(.horizontal, isCompact ? 4 : 0)
            .background(RoundedRectangle(cornerRadius: 4).fill(isHovered && isCompact ? Color.part(.rowHover) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(subagent.isRunning ? "Open this subagent: it is still running" : "Open this subagent")
    }
}

/// Where a `/clear` started a new session between two turns.
struct SessionDivider: View {
    var body: some View {
        HStack(spacing: 6) {
            Rectangle().fill(Color.part(.separator)).frame(height: 1)
            Text("cleared").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.part(.faintText)).fixedSize()
            Rectangle().fill(Color.part(.separator)).frame(height: 1)
        }
        .padding(.vertical, 2)
    }
}
