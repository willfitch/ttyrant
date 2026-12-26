import Foundation
import GitHubAPI
import SwiftUI
import TTYrantKit

/// When GitHub last said how the pull requests stand. Apart from the store, as
/// this changes with every answer: only the small views that show it read it.
@MainActor
@Observable
final class PullRequestChecks {
    struct Check: Equatable {
        /// When GitHub last did say; nil when that is not known.
        var checked: Date?
        /// Why it has not said since, when it was asked again.
        var error: GitHubError?
    }

    /// By the URL of the pull request.
    private(set) var checks: [String: Check] = [:]
    /// Until when GitHub's rate limit keeps everything from being asked.
    private(set) var limitedUntil: Date?
    /// The panes whose pull requests the user has asked to be checked, and when.
    private(set) var checking: [String: Date] = [:]

    func take(_ answers: [PullRequestPlace: PullRequestMonitor.Answer]) {
        let now = Self.checks(from: answers)
        if checks != now { checks = now }
    }

    func limit(until date: Date?) {
        if limitedUntil != date { limitedUntil = date }
        // What was asked for will not come now.
        if date != nil, !checking.isEmpty { checking = [:] }
    }

    func start(pane: String, at date: Date) { checking[pane] = date }
    func end(pane: String) { if checking[pane] != nil { checking[pane] = nil } }

    /// A pull request can be asked about in more than one place, such as by its
    /// URL and by its branch: the last time any of them told counts.
    static func checks(from answers: [PullRequestPlace: PullRequestMonitor.Answer]) -> [String: Check] {
        var found: [String: [(answer: PullRequestMonitor.Answer, isByURL: Bool)]] = [:]
        for (place, answer) in answers {
            let own: String? = if case .url(let url) = place { url } else { nil }
            guard let url = answer.pull?.url ?? (answer.error == nil ? nil : own) else { continue }
            found[url, default: []].append((answer, own != nil))
        }
        return found.mapValues { found in
            let checked = found.compactMap(\.answer.checked).max()
            // That its branch could not be asked is no trouble of one asked about by its URL.
            let isByURL = found.contains(where: \.isByURL)
            let failed = found.filter { $0.isByURL == isByURL }.map(\.answer)
                .filter { $0.error != nil && $0.asked > checked ?? .distantPast }
            return Check(checked: checked, error: failed.max { $0.asked < $1.asked }?.error)
        }
    }
}

/// The trouble that notes under the pull requests tell of already.
struct PullRequestTrouble: Equatable {
    var isSignedOut = false
    var refusals: [GitHubRefusal] = []

    /// Whether a pull request's own line has to say that its check failed.
    /// The rate limit is everyone's, and said once, in the heading.
    func leavesUnsaid(_ error: GitHubError) -> Bool {
        switch error {
        case .limited: false
        case .signedOut: !isSignedOut
        case .refused(let refusal): !refusals.contains(refusal)
        default: true
        }
    }
}

/// What the heading of the pull requests says of their checks.
enum PullRequestStanding: Equatable {
    case checking
    /// With when they were last checked.
    case limited(until: Date, checked: Date?)
    case checked(Date)
    /// The last check of those folded away failed, where no line of theirs says so.
    case failed
    /// Nothing that is not said elsewhere.
    case silent

    @MainActor
    init(of pulls: AgentPulls, pane: String, in checks: PullRequestChecks, trouble: PullRequestTrouble, at now: Date) {
        let listed = pulls.session + pulls.earlier
        let all = listed + (pulls.branch.map { [$0] } ?? [])
        // One that has ended is not looked at again by itself: how long ago it
        // was counts only where there is nothing else.
        let open = all.filter { $0.state == .open }
        let counted = (open.isEmpty ? all : open).map { checks.checks[$0.url] ?? .init() }
        // The line of one that failed says how old it is. The oldest of the others, to promise no more than is so.
        let oldest = counted.filter { $0.error == nil || $0.error == .limited }.compactMap(\.checked).min()
        if let until = checks.limitedUntil, until > now {
            self = .limited(until: until, checked: oldest)
        } else if checks.checking[pane] != nil {
            self = .checking
        } else if let oldest {
            self = .checked(oldest)
        } else if pulls.branch == nil, PullRequestFold(listed, at: now).rows.isEmpty,
            counted.contains(where: { $0.error.map(trouble.leavesUnsaid) == true }) {
            self = .failed
        } else {
            self = .silent
        }
    }

    var text: String? {
        switch self {
        case .checking: "Checking…"
        case .limited(let until, _): "Rate limited until \(until.formatted(date: .omitted, time: .shortened))"
        case .failed: "Last check failed"
        case .checked, .silent: nil
        }
    }

    var help: String {
        switch self {
        case .limited(let until, let checked):
            "GitHub’s rate limit is reached. Checks go on by themselves \(PullRequestMark.moment(until))."
                + (checked.map { " Last checked \(PullRequestMark.moment($0))." } ?? "")
        case .checked: "When GitHub last said how these stand"
        default: ""
        }
    }

    var canCheck: Bool {
        switch self {
        case .checking, .limited: false
        case .checked, .failed, .silent: true
        }
    }
}

/// Beside the pull requests' title: when they were last checked, and a button
/// to check now. As high whatever it says, so that nothing under it moves.
struct PullRequestChecksHeading: View {
    let pulls: AgentPulls
    let pane: String
    let checks: PullRequestChecks
    let trouble: PullRequestTrouble
    let check: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if !pulls.isEmpty {
                // Its time passes, and a rate limit ends, with nothing else to draw it again.
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    let now = timeline.date
                    line(.init(of: pulls, pane: pane, in: checks, trouble: trouble, at: now), at: now)
                }
            }
        }
        .frame(height: 20)
    }

    private func line(_ standing: PullRequestStanding, at now: Date) -> some View {
        HStack(spacing: 4) {
            Group {
                if case .checked(let date) = standing {
                    Text("Checked \(AgentTime.elapsed(now.timeIntervalSince(date))) ago")
                } else if let text = standing.text {
                    Text(text)
                }
            }
            .font(.system(size: 10))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(standing == .failed ? Color.part(.warning) : Color.part(.faintText))
            .help(standing.help)
            Button(action: check) {
                IconView(.refresh, size: 14)
                    .foregroundStyle(Color.part(standing.canCheck ? .text : .faintText))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!standing.canCheck)
            .help("Check Now")
            .accessibilityLabel("Check Now")
        }
    }
}

/// In the line of a pull request whose last check failed: how old what the
/// line says is. Nothing in the others.
struct PullRequestMark: View {
    let url: String
    let checks: PullRequestChecks
    let trouble: PullRequestTrouble

    var body: some View {
        if let check = checks.checks[url], let error = check.error, trouble.leavesUnsaid(error) {
            HStack(spacing: 3) {
                IconView(.warning, size: 12)
                if let checked = check.checked {
                    HStack(spacing: 0) {
                        ElapsedTime(since: checked)
                        Text(" ago")
                    }
                }
            }
            .foregroundStyle(Color.part(.warning))
            .fixedSize()
            .help(Self.help(error, checked: check.checked))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.help(error, checked: check.checked))
        }
    }

    static func help(_ error: GitHubError, checked: Date?) -> String {
        let reason = switch error {
        case .signedOut: "Last check failed: not signed in to GitHub."
        case .refused(let refusal): "Last check failed. \(refusal.need)"
        case .unreachable: "Last check failed: GitHub could not be reached."
        case .other(let words) where !words.isEmpty: "Last check failed. GitHub said: \(words)"
        case .other, .limited, .notFound: "Last check failed."
        }
        return reason + (checked.map { "\nThis is how it stood \(moment($0))." } ?? "")
    }

    /// `at 2:32 PM`, with the day when it is not today.
    static func moment(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? "at \(date.formatted(date: .omitted, time: .shortened))"
            : "on \(date.formatted(date: .abbreviated, time: .shortened))"
    }
}
