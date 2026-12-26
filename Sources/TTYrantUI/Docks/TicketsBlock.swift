import AppKit
import PluginKit
import SwiftUI
import TTYrantKit

/// An agent's tickets in its detail: those its session works on, those only
/// mentioned in its prompts, and those from before a `/clear`.
struct TicketsBlock: View {
    let agent: Agent
    let store: AgentStore
    /// Shows a ticket in the Tickets panel.
    let show: (AgentTicket) -> Void
    @State private var isAdding = false

    private var finder: TicketFinder { store.tickets }

    /// Whether there is anything to show, or a ticket could be added.
    static func isShown(for agent: Agent, finder: TicketFinder) -> Bool {
        agent.sessionID != nil && finder.isAvailable || !agent.tickets.isEmpty || !agent.mentionedTickets.isEmpty
            || !agent.earlierTickets.isEmpty || agent.canUndoClearingTickets
    }

    var body: some View {
        DetailBlock("Tickets") {
            if finder.isAvailable, agent.sessionID != nil {
                HeadingButton(title: "Add", icon: .add, help: "Add a ticket by its link, key or number") { isAdding.toggle() }
            }
        } content: {
            if isAdding {
                TicketField(finder: finder, linked: agent.tickets.count) {
                    await finder.add(pasted: $0, pane: agent.paneID)
                } close: {
                    isAdding = false
                }
                // Room under the heading's button.
                .padding(.top, 4)
                // Why it was not added, where the user is looking.
                note
            }
            ForEach(agent.tickets) { ticket in
                TicketRow(ticket: ticket, mark: finder.mark(ticket.plugin), show: { show(ticket) }, remove: { remove(ticket, earlier: false) })
            }
            if !agent.mentionedTickets.isEmpty {
                MentionedTickets(
                    tickets: agent.mentionedTickets, finder: finder, show: show, link: { store.link(ticket: $0.id, paneID: agent.paneID) },
                    remove: { remove($0, earlier: false) })
            }
            earlier
            if !isAdding { note }
        }
        // Kept current while it is on screen.
        .task {
            while !Task.isCancelled {
                finder.retry(pane: agent.paneID)
                finder.refresh(pane: agent.paneID)
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    @ViewBuilder private var note: some View {
        if let note = finder.note(for: agent) {
            if let trouble = store.signInTrouble(), trouble.message == note.message {
                SignInTroubleNote(trouble: trouble) { finder.dismiss(note) }
            } else {
                AccessNote(message: note.message ?? "", page: note.url.flatMap(URL.init(string:))) { finder.dismiss(note) }
            }
        }
    }

    @ViewBuilder private var earlier: some View {
        let tickets = agent.earlierTickets
        let undoes = agent.canUndoClearingTickets
        if !tickets.isEmpty || undoes {
            HStack(spacing: 6) {
                Text("Before /clear").foregroundStyle(Color.part(.faintText))
                Spacer(minLength: 0)
                if undoes {
                    HeadingButton(title: "Undo", icon: .undo, help: "Bring back the tickets just cleared") {
                        store.undoClearingTickets(paneID: agent.paneID)
                    }
                } else {
                    HeadingButton(title: "Clear", help: "Take these off the list. Search still finds them.") {
                        store.hideEarlierTickets(paneID: agent.paneID)
                    }
                }
            }
            .font(.system(size: 10, weight: .semibold))
            .padding(.top, 4)
            ForEach(tickets) { ticket in
                TicketRow(ticket: ticket, mark: finder.mark(ticket.plugin), show: { show(ticket) }, remove: { remove(ticket, earlier: true) })
            }
        }
    }

    private func remove(_ ticket: AgentTicket, earlier: Bool) {
        store.remove(ticket: ticket.id, earlier: earlier, paneID: agent.paneID)
    }
}

/// Where the user pastes a ticket.
private struct TicketField: View {
    let finder: TicketFinder
    /// How many tickets the session works on.
    let linked: Int
    let add: (String) async -> TicketFinder.AddProblem?
    let close: () -> Void
    @State private var text = ""
    @State private var problem: TicketFinder.AddProblem?
    /// Who would be asked for the text; nil until that is known.
    @State private var takers: [TicketFinder.Taker]?
    @State private var isBusy = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Paste a ticket", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .disabled(isBusy)
                .onSubmit(submit)
                .onExitCommand(perform: close)
                .onChange(of: text) { problem = nil }
                // What waited was looked up.
                .onChange(of: linked) { if $1 > $0, problem?.isWaiting == true { close() } }
            if let problem {
                Text(problem.message)
                    .foregroundStyle(Color.part(.warning))
                    .fixedSize(horizontal: false, vertical: true)
            } else if let takers {
                TicketTakers(takers: takers, mark: finder.mark)
            }
        }
        // A turn later: asked at once, the terminal kept the keyboard in the app, though not in a test's window.
        .onAppear { Task { isFocused = true } }
        .task(id: text) {
            let found = await finder.takers(of: text)
            if !Task.isCancelled { takers = found }
        }
    }

    private func submit() {
        guard !isBusy, !text.allSatisfy(\.isWhitespace) else { return }
        isBusy = true
        problem = nil
        Task {
            problem = await add(text)
            isBusy = false
            if problem == nil { close() } else { isFocused = true }
        }
    }
}

/// The plugins that would be asked for a ticket, and what each takes it for: a line each.
struct TicketTakers: View {
    let takers: [TicketFinder.Taker]
    let mark: (String) -> NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if takers.isEmpty { Text(TicketFinder.noTicket) }
            ForEach(takers) { taker in
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    TicketMark(mark: mark(taker.id), size: 12)
                    Text(([taker.name] + taker.labels).joined(separator: " · ")).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Color.part(.faintText))
        .padding(.leading, 2)
        .textSelection(.disabled)
    }
}

/// The mark of a ticket's plugin in the color around it, or a ticket for a plugin that has none.
struct TicketMark: View {
    let mark: NSImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let mark {
                Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
                    .alignmentGuide(.firstTextBaseline) { $0.height * 0.85 }
            } else {
                IconView(.ticket, size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The tickets only mentioned, in one line until it is opened.
private struct MentionedTickets: View {
    let tickets: [AgentTicket]
    let finder: TicketFinder
    let show: (AgentTicket) -> Void
    let link: (AgentTicket) -> Void
    let remove: (AgentTicket) -> Void
    @State private var isOpen = false
    @State private var isHovered = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 4) {
                IconView(isOpen ? .chevronDown : .chevronRight, size: 12)
                Text("\(tickets.count) mentioned").monospacedDigit()
            }
            .foregroundStyle(Color.part(isHovered ? .text : .faintText))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(isOpen ? "Collapse" : "Expand")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        if isOpen {
            ForEach(tickets) { ticket in
                TicketRow(ticket: ticket, mark: finder.mark(ticket.plugin), show: { show(ticket) }, link: { link(ticket) }, remove: { remove(ticket) })
            }
            .padding(.leading, 16)
        }
    }
}

/// A ticket's title, with its key, how it stands and its comments below.
struct TicketRow: View {
    let ticket: AgentTicket
    /// Its plugin's.
    let mark: NSImage?
    let show: () -> Void
    /// Nil for one that is linked.
    var link: (() -> Void)?
    let remove: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: show) {
            HStack(spacing: 8) {
                TicketMark(mark: mark, size: 20).foregroundStyle(Color.part(.secondaryText))
                VStack(alignment: .leading, spacing: 2) {
                    Text(ticket.title)
                        .underline(isHovered)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    details
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(ticket.key): \(ticket.title)")
        .accessibilityLabel(Self.spoken(ticket))
        // Over the text, so that nothing moves on hover and the title has the whole width.
        .overlay(alignment: .trailing) {
            HStack(spacing: 6) {
                if let link {
                    CornerButton(icon: .link, help: "Link: this session works on it", isOpaque: true, action: link)
                }
                CornerButton(
                    icon: .delete, help: "Remove from this session. Search will no longer find it here.", isOpaque: true,
                    action: remove)
            }
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(true)
        }
        .padding(.vertical, 3)
        // Selectable text would answer a right click with a menu of its own.
        .textSelection(.disabled)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Open in Browser", action: ticket.openInBrowser)
            Button("Copy Key", action: copyKey)
            if let link { Button("Link", action: link) }
            Button("Remove", action: remove)
        }
        .accessibilityActions {
            Button("Open in Browser", action: ticket.openInBrowser)
            Button("Copy Key", action: copyKey)
            if let link { Button("Link", action: link) }
            Button("Remove", action: remove)
        }
    }

    private var details: some View {
        HStack(spacing: 10) {
            Text(ticket.shortKey).layoutPriority(1)
            HStack(spacing: 4) {
                Image(nsImage: ticket.progress.mark(size: 11, color: ticket.progress.nsColor))
                Text(ticket.status).truncationMode(.tail)
            }
            if let count = Self.shownComments(ticket) {
                HStack(spacing: 4) {
                    IconView(.comment, size: 12)
                    Text("\(count)")
                }
                .fixedSize()
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .lineLimit(1)
        .foregroundStyle(Color.part(.secondaryText))
    }

    private func copyKey() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ticket.key, forType: .string)
    }

    /// Nil when there are none, or it is not known.
    static func shownComments(_ ticket: AgentTicket) -> Int? {
        ticket.commentCount.flatMap { $0 > 0 ? $0 : nil }
    }

    /// What VoiceOver reads for the row.
    static func spoken(_ ticket: AgentTicket) -> String {
        let comments = shownComments(ticket).map { $0 == 1 ? "1 comment" : "\($0) comments" }
        return [ticket.title, ticket.key, ticket.status, comments].compactMap(\.self).joined(separator: ", ")
    }
}
