import AppKit
import PluginKit
import SwiftUI
import TTYrantKit

/// One ticket with its description and comments, drawn from the fields every
/// platform's tickets have.
struct TicketsPanelView: View {
    let model: TicketsPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    static func hosted(_ model: TicketsPanelModel) -> NSView {
        let view = NSHostingView(rootView: TicketsPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let shown = model.shown {
                    TicketMark(mark: model.finder.mark(shown.listed.plugin), size: 16).foregroundStyle(Color.part(.text))
                }
                Text(model.shown?.listed.key ?? "Tickets")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.part(.text))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let ticket = model.shown?.listed {
                    if model.isLoading {
                        ProgressView().controlSize(.small).frame(width: 24, height: 24).help("Loading")
                    } else {
                        PanelHeaderButton(icon: .refresh, help: "Refresh") { model.load() }
                    }
                    PanelHeaderButton(icon: .globe, help: "Open in Browser") { ticket.openInBrowser() }
                }
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if let shown = model.shown {
                ScrollView {
                    TicketBody(model: model, shown: shown)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 14)
                }
                // Another ticket starts at its top; an update stays where it is.
                .id(shown.listed.id)
            } else {
                Text("Click an agent's ticket to read it here.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.part(.faintText))
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(font)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Kept current while it is on screen.
        .task {
            while !Task.isCancelled {
                model.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
}

private struct TicketBody: View {
    let model: TicketsPanelModel
    let shown: TicketsPanelModel.Known

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            Text(shown.listed.title)
                .font(Font(NSFont.systemFont(ofSize: model.font.pointSize + 3, weight: .semibold) as CTFont))
                .foregroundStyle(Color.part(.text))
                .fixedSize(horizontal: false, vertical: true)
            if let problem = shown.problem {
                VStack(alignment: .leading, spacing: 6) {
                    if let read = shown.read {
                        Text("Out of date: last read \(read.formatted(.relative(presentation: .named))).")
                            .foregroundStyle(Color.part(.warning))
                    }
                    ProblemNote(problem: problem, trouble: model.signInTrouble)
                }
            }
            fields
            if let problem = shown.moveProblem { ProblemNote(problem: problem) }
            if !shown.description.isEmpty {
                DetailBlock("Description") {
                } content: {
                    ParsedMarkdownView(blocks: shown.description, font: model.font, codeFont: model.codeFont)
                }
            }
            if model.readsComments { comments }
        }
        .textSelection(.enabled)
    }

    private var fields: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
            row("Status") { status }
            if let type = shown.ticket?.type { row("Type") { Text(type) } }
            if let assignee = shown.ticket?.assignee { row("Assignee") { Text(assignee.name) } }
            ForEach(Array((shown.ticket?.extra ?? []).enumerated()), id: \.offset) { _, detail in
                row(detail.label) { Text(detail.value) }
            }
        }
    }

    /// A pop-up button with the moves it can make, where the plugin moves tickets.
    @ViewBuilder private var status: some View {
        if model.movesStatus || shown.sending == .move {
            StatusPicker(model: model, shown: shown)
        } else if let reason = model.statusUnavailable {
            TicketStatusPill(name: shown.listed.status, progress: shown.listed.progress).help(reason)
        } else {
            TicketStatusPill(name: shown.listed.status, progress: shown.listed.progress)
        }
    }

    private func row(_ label: String, @ViewBuilder _ value: () -> some View) -> some View {
        GridRow {
            Text(label).foregroundStyle(Color.part(.faintText))
            value()
                .foregroundStyle(Color.part(.text))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var comments: some View {
        DetailBlock("Comments") {
        } content: {
            if let reason = shown.commentsUnavailable {
                Text(reason).foregroundStyle(Color.part(.faintText)).fixedSize(horizontal: false, vertical: true)
            } else {
                // Mostly the same thing stands in the way of both, and is said above.
                if let problem = shown.commentsProblem, problem != shown.problem { ProblemNote(problem: problem, trouble: model.signInTrouble) }
                if let comments = shown.comments {
                    if shown.omitted > 0 {
                        Button("\(shown.omitted) more in the browser") { shown.listed.openInBrowser() }
                            .buttonStyle(.link)
                    } else if comments.isEmpty {
                        Text("No comments").foregroundStyle(Color.part(.faintText))
                    }
                } else if shown.commentsProblem == nil {
                    Text("Loading…").foregroundStyle(Color.part(.faintText))
                }
            }
        }
        if shown.commentsUnavailable == nil {
            ForEach(shown.comments ?? []) { comment in
                CommentView(
                    comment: comment, font: model.font, codeFont: model.codeFont,
                    reply: model.replies && shown.replyingTo != comment.id ? { model.reply(to: comment.id) } : nil)
                if shown.replyingTo == comment.id {
                    CommentField(model: model, shown: shown)
                        .padding(.leading, CGFloat(min(comment.depth + 1, CommentView.deepest)) * 16)
                }
            }
        }
        if model.addsComments {
            // A reply to a comment that is gone is still the user's text.
            if !(shown.comments ?? []).contains(where: { $0.id == shown.replyingTo }) {
                CommentField(model: model, shown: shown)
            }
        } else if let reason = model.addingUnavailable {
            Text(reason).foregroundStyle(Color.part(.faintText)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A line of the status's menu, under the status the ticket has.
struct StatusLine: Identifiable, Equatable {
    enum Action: Equatable {
        case move(TicketMove)
        case open(URL)
    }

    var id: Int
    var title: String
    /// Of the status it leads to.
    var progress: AgentTicket.Progress?
    /// Nil for one that only says something.
    var action: Action?

    /// The moves the ticket can make, or why there are none.
    static func lines(_ moves: TicketsPanelModel.Moves?) -> [StatusLine] {
        if let problem = moves?.problem {
            let link = problem.url.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
            return [StatusLine(id: 0, title: problem.message)]
                + (link.map { [StatusLine(id: 1, title: "Open in Browser", action: .open($0))] } ?? [])
        }
        guard let list = moves?.list else { return [StatusLine(id: 0, title: "Loading…")] }
        if list.isEmpty { return [StatusLine(id: 0, title: "This ticket cannot be moved from here.")] }
        return list.enumerated().map { index, move in
            StatusLine(id: index, title: title(of: move), progress: move.status.map { .init($0.category) }, action: .move(move))
        }
    }

    /// "Resolve → Done", or the status alone when the move has no name of its own.
    private static func title(of move: TicketMove) -> String {
        // Such a move is made there.
        let place = move.asksForMore == true ? ", in the browser" : ""
        guard let status = move.status else { return move.name + place }
        let isNamed = status.name.caseInsensitiveCompare(move.name) != .orderedSame
        return (isNamed ? "\(move.name) → \(status.name)" : status.name) + place
    }
}

/// The status, and in its menu the moves the ticket can make.
private struct StatusPicker: View {
    let model: TicketsPanelModel
    let shown: TicketsPanelModel.Known

    private var lines: [StatusLine] {
        // The keyboard still opens it then.
        shown.sending == nil ? StatusLine.lines(shown.moves) : [StatusLine(id: 0, title: "Sending a change…")]
    }

    var body: some View {
        HStack(spacing: 6) {
            // As wide as the status it shows. A picker is as wide as its longest choice, and those come and go.
            Picker("", selection: .constant(0)) { line(shown.listed.status, shown.listed.progress).tag(0) }
                .labelsHidden()
                // A picker keeps its width when only the words of its choice change.
                .id(shown.listed.status)
                .hidden()
                .overlay { FormLook { picker } }
                // Its picture is in line with the values below; its edge shows only under the pointer.
                .padding(.leading, -12)
            // Always there, so that nothing moves.
            ProgressView().controlSize(.small).opacity(shown.sending == .move ? 1 : 0).accessibilityHidden(shown.sending != .move)
        }
    }

    private var picker: some View {
        // Nil is the status it has. It goes on showing that until it has moved.
        Picker("Status", selection: Binding<Int?>(get: { nil }, set: { pick($0) })) {
            line(shown.listed.status, shown.listed.progress).tag(Int?.none)
            Divider()
            ForEach(lines) { line in
                self.line(line.title, line.progress).tag(Int?.some(line.id)).selectionDisabled(line.action == nil)
            }
        }
        .labelsHidden()
        // Not disabled, which would take its look away for as long as a change is made.
        .allowsHitTesting(shown.sending == nil)
        .help("Change the status")
    }

    private func line(_ title: String, _ progress: AgentTicket.Progress?) -> some View {
        Label {
            Text(title)
        } icon: {
            if let progress { Image(nsImage: progress.menuMark(size: 14)) }
        }
    }

    private func pick(_ id: Int?) {
        switch lines.first(where: { $0.id == id })?.action {
        case .move(let move): model.move(move)
        case .open(let url): NSWorkspace.shared.open(url)
        case nil: break
        }
    }
}

/// Where a comment is written, at the end or under the one it answers.
private struct CommentField: View {
    let model: TicketsPanelModel
    let shown: TicketsPanelModel.Known

    private var isReply: Bool { shown.replyingTo != nil }
    private var isSending: Bool { shown.sending == .comment }
    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: Binding(get: { model.draft }, set: { model.draft = $0 }))
                .font(font)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 3)
                .padding(.vertical, 5)
                .frame(height: 72)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.part(.card)))
                .overlay(alignment: .topLeading) {
                    if shown.draft.isEmpty {
                        Text(isReply ? "Reply" : "Add a comment")
                            .foregroundStyle(Color.part(.faintText))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(isSending)
            if let problem = shown.commentProblem { ProblemNote(problem: problem) }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if isSending { ProgressView().controlSize(.small) }
                if isReply { Button("Cancel") { model.reply(to: nil) }.disabled(isSending) }
                Button(isReply ? "Reply" : "Comment") { model.addComment() }
                    .disabled(shown.sending != nil || shown.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .textSelection(.disabled)
    }
}

private struct CommentView: View {
    let comment: TicketsPanelModel.Comment
    let font: NSFont
    let codeFont: NSFont
    /// Nil where a comment cannot be answered.
    var reply: (() -> Void)?

    /// Deeper replies stay at this depth: the panel is narrow.
    static let deepest = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(comment.comment.author?.name ?? "Unknown").fontWeight(.semibold).foregroundStyle(Color.part(.text))
                if let created = comment.created {
                    Text(created.formatted(.relative(presentation: .named)))
                        .foregroundStyle(Color.part(.faintText))
                        .help(created.formatted(date: .long, time: .shortened))
                }
                Spacer(minLength: 0)
                if let reply { Button("Reply", action: reply).buttonStyle(.link).textSelection(.disabled) }
            }
            .lineLimit(1)
            ParsedMarkdownView(blocks: comment.blocks, font: font, codeFont: codeFont)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.part(.card)))
        .padding(.leading, CGFloat(min(comment.depth, Self.deepest)) * 16)
    }
}

private struct ProblemNote: View {
    let problem: TicketsPanelModel.Problem
    var trouble: SignInTrouble?

    var body: some View {
        if let trouble, trouble.message == problem.message {
            SignInTroubleNote(trouble: trouble)
        } else {
            text
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(problem.message).foregroundStyle(Color.part(.secondaryText)).fixedSize(horizontal: false, vertical: true)
            if let url = problem.url.flatMap(URL.init(string:)), url.scheme == "https" {
                Button("Open in Browser") { NSWorkspace.shared.open(url) }.help(url.absoluteString)
            }
        }
    }
}

extension AgentTicket {
    @MainActor func openInBrowser() {
        if let url = URL(string: url), ["https", "http"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) }
    }
}
