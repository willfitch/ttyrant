import AppKit
import SwiftUI
import TTYrantKit

/// An agent's pull requests and tickets by whether they are still worked on.
/// A `/clear` does not matter to that: work goes on over it.
struct SessionWork: Equatable {
    struct Pull: Equatable, Identifiable {
        var pull: PullRequest
        /// From before a `/clear`.
        var isEarlier: Bool
        var id: String { pull.url }
    }

    struct Ticket: Equatable, Identifiable {
        var ticket: AgentTicket
        var isEarlier: Bool
        var id: AgentTicket.ID { ticket.id }
    }

    /// Those not done, or only since the user last asked something: whoever
    /// waited for one sees it say so, where they were looking.
    var pulls: [Pull] = []
    var tickets: [Ticket] = []
    /// That of the branch, when it is no session's.
    var branch: PullRequest?
    /// Those only mentioned, without any that is listed as an earlier one.
    var mentioned: [AgentTicket] = []
    var donePulls: [Pull] = []
    var doneTickets: [Ticket] = []

    init(agent: Agent, pulls: AgentPulls) {
        /// Whether the user has been told, for something that ended at a time.
        /// One whose end is not known is taken for an old one.
        func isOld(_ ended: Date?) -> Bool {
            guard let ended, let prompted = agent.prompted else { return true }
            return ended <= prompted
        }
        let listed = pulls.session.map { Pull(pull: $0, isEarlier: false) } + pulls.earlier.map { Pull(pull: $0, isEarlier: true) }
        for item in listed {
            if item.pull.state == .open {
                self.pulls.append(item)
            } else if !item.isEarlier, agent.hides(pullRequest: item.id) {
                continue
            } else if isOld(item.pull.ended) {
                donePulls.append(item)
            } else {
                self.pulls.append(item)
            }
        }
        // Cleared, it does not come back as the branch's.
        branch = pulls.branch.flatMap { $0.state != .open && agent.hides(pullRequest: $0.url) ? nil : $0 }

        let earlier = agent.earlierTickets
        for item in agent.tickets.map({ Ticket(ticket: $0, isEarlier: false) }) + earlier.map({ Ticket(ticket: $0, isEarlier: true) }) {
            if item.ticket.progress != .done {
                tickets.append(item)
            } else if !item.isEarlier, agent.hides(ticket: item.id) {
                continue
            } else if isOld(item.ticket.finished) {
                doneTickets.append(item)
            } else {
                tickets.append(item)
            }
        }
        let shown = Set(earlier.map(\.id))
        mentioned = agent.mentionedTickets.filter { !shown.contains($0.id) }
    }

    var hasDone: Bool { !donePulls.isEmpty || !doneTickets.isEmpty }

    /// Those with a row of their own, for the heading over them.
    var shownPulls: AgentPulls {
        var shown = AgentPulls()
        shown.session = pulls.map(\.pull)
        shown.branch = branch
        return shown
    }

    /// Such as `3 pull requests, 1 ticket`.
    static func count(pulls: Int, tickets: Int) -> String {
        [
            pulls > 0 ? (pulls == 1 ? "1 pull request" : "\(pulls) pull requests") : nil,
            tickets > 0 ? (tickets == 1 ? "1 ticket" : "\(tickets) tickets") : nil,
        ].compactMap(\.self).joined(separator: ", ")
    }
}

/// The pull requests and tickets that are done, in one line until it is
/// opened. Once cleared, the line offers them back.
struct DoneBlock: View {
    let work: SessionWork
    /// How many the user has just cleared.
    let clearedPulls: Int
    let clearedTickets: Int
    /// What says of a pull request, by its URL, that its last check failed.
    let pullMark: (String) -> PullRequestMark
    /// The mark of a plugin, by its id.
    let ticketMark: (String) -> NSImage?
    let show: (AgentTicket) -> Void
    /// Each removes one from the session, or from those before a `/clear`.
    let removePull: (String, Bool) -> Void
    let removeTicket: (AgentTicket.ID, Bool) -> Void
    let clear: () -> Void
    let undo: () -> Void
    @State var isOpen = false
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if work.hasDone {
                    fold
                    Spacer(minLength: 0)
                    HeadingButton(title: "Clear", help: "Take these off the list. Search still finds them.") {
                        isOpen = false
                        clear()
                    }
                } else {
                    Text("Cleared \(SessionWork.count(pulls: clearedPulls, tickets: clearedTickets))")
                        .foregroundStyle(Color.part(.faintText))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    HeadingButton(title: "Undo", icon: .undo, help: "Bring back what was just cleared", action: undo)
                }
            }
            .monospacedDigit()
            if isOpen, work.hasDone {
                Group {
                    rows(earlier: false)
                    if work.donePulls.contains(where: \.isEarlier) || work.doneTickets.contains(where: \.isEarlier) {
                        Text("Before /clear")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.part(.faintText))
                            .padding(.top, 4)
                        rows(earlier: true)
                    }
                }
                .padding(.leading, 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func rows(earlier: Bool) -> some View {
        ForEach(work.donePulls.filter { $0.isEarlier == earlier }) { item in
            PullRequestRow(pull: item.pull, mark: pullMark(item.id)) { removePull(item.id, earlier) }
        }
        ForEach(work.doneTickets.filter { $0.isEarlier == earlier }) { item in
            TicketRow(
                ticket: item.ticket, mark: ticketMark(item.ticket.plugin), show: { show(item.ticket) },
                remove: { removeTicket(item.id, earlier) })
        }
    }

    private var fold: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 4) {
                FoldArrow(isOpen: isOpen, isLit: isHovered)
                Text("Done: \(SessionWork.count(pulls: work.donePulls.count, tickets: work.doneTickets.count))").lineLimit(1)
            }
            .foregroundStyle(Color.part(isHovered ? .text : .faintText))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(isOpen ? "Collapse" : "Expand")
        .foldState(isOpen: isOpen)
    }
}
