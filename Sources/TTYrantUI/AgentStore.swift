import Foundation
import GitHubAPI
import Observation
import TTYrantKit

/// Where the working tree an agent works in stands in git.
struct AgentGit: Equatable, Sendable {
    var branch: String
    /// The working tree's folder, when it is a linked one and not the main.
    var worktree: String?
    var files: Int
    var added: Int
    var deleted: Int
    /// The branch checked out, when one is: what a pull request is looked up by.
    var branchName: String?
    var root: String
    /// What the branch has committed beyond the remote's default branch.
    var progress: BranchProgress?
    var pull: PullRequest?
    /// What keeps `pull` from being kept current, where the user can do
    /// something about it: no sign-in, or an organization's refusal.
    var pullTrouble: GitHubError?
    /// What `pull` is looked up by; nil when the branch can have none.
    var pullPlace: PullRequestPlace?

    init(_ status: GitStatus) {
        branch = status.headName
        branchName = status.branch
        root = status.root
        if let main = status.worktrees.first?.path, main != status.root {
            worktree = (status.root as NSString).lastPathComponent
        }
        files = status.files.count
        let lines = status.files.flatMap { [$0.stagedLines, $0.unstagedLines] }.compactMap { $0 }
        added = lines.reduce(0) { $0 + ($1.added ?? 0) }
        deleted = lines.reduce(0) { $0 + ($1.deleted ?? 0) }
    }
}

/// An organization that keeps an agent's pull requests from being looked up, and which.
struct PullRequestRefusal: Equatable, Sendable {
    var refusal: GitHubRefusal
    /// Their URLs. None when it is not known whether there are any: only that a branch was pushed.
    var urls: [String] = []

    var message: String { "Can’t check \(missed). \(refusal.need)" }

    private var missed: String {
        let found = urls.compactMap { $0.wholeMatch(of: /https:\/\/github\.com\/([^\/]+)\/([^\/]+)\/pull\/([0-9]+)/) }
        guard let first = found.first else {
            return "\(refusal.organization ?? "GitHub") for this session’s pull requests"
        }
        let isOneRepository = found.allSatisfy { $0.1 == first.1 && $0.2 == first.2 }
        let numbers = found.compactMap { Int($0.3) }.sorted().map(String.init)
        return (numbers.count == 1 ? "PR " : "PRs ") + numbers.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
            + " in \(first.1)" + (isOneRepository ? "/\(first.2)" : "")
    }

    /// Adds one, to those of the same refusal if there are any.
    static func note(_ refusal: GitHubRefusal, of urls: [String], in all: inout [PullRequestRefusal]) {
        guard let index = all.firstIndex(where: { $0.refusal == refusal }) else {
            all.append(PullRequestRefusal(refusal: refusal, urls: urls))
            return
        }
        for url in urls where !all[index].urls.contains(url) { all[index].urls.append(url) }
    }
}

/// The app's agents: every pane's Claude session, in every window, as the
/// hooks report it.
@MainActor
@Observable
final class AgentStore {
    private(set) var roster = AgentRoster()
    /// Where the models' context windows are kept between runs.
    @ObservationIgnored private let defaults: UserDefaults?
    private static let windowsKey = "agentContextWindows"

    /// Where each session's turns are saved; none in tests unless given.
    @ObservationIgnored private let archive: URL?
    /// The sessions whose saved turns each pane has been given.
    @ObservationIgnored private var restored: [String: Set<String>] = [:]
    /// The panes whose turns changed since they were last saved.
    @ObservationIgnored private var unsaved: Set<String> = []
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var sweeping: Task<Void, Never>?
    /// Where token usage and session time are kept by day; none in tests
    /// unless given.
    @ObservationIgnored private let usage: UsageRecorder?
    @ObservationIgnored private var clock = SessionClock()
    @ObservationIgnored private var indexing: Task<Void, Never>?
    /// The turns the user removed this run. By session and start, not by
    /// number: a new Claude in the pane numbers its turns from one again.
    private(set) var removedTurns: Set<RemovedTurn> = []
    struct RemovedTurn: Hashable {
        var pane: String
        var session: String?
        var started: Date
    }

    /// Keeps up with the pull requests, and asks GitHub about them.
    @ObservationIgnored private var monitor: PullRequestMonitor!
    /// What it was last told to keep up with.
    @ObservationIgnored private var tracked: (places: Set<PullRequestPlace>, awaited: Set<PullRequestPlace>) = ([], [])
    /// What it last found out.
    @ObservationIgnored private var answers: [PullRequestPlace: PullRequestMonitor.Answer] = [:]
    /// When GitHub last said so, for the few views that show it.
    let checks = PullRequestChecks()
    @ObservationIgnored private let budget: GitHubBudget?
    /// The branches each pane's session worked in, by pane.
    @ObservationIgnored private var sessionBranches: [String: SessionBranches] = [:]
    /// Its sign-in is used by those who have none in TTYrant.
    @ObservationIgnored private let cli: GitHubCLI
    /// Tells idle sessions what became of the pull requests they opened.
    @ObservationIgnored let pullWatch: PullRequestWatch
    /// Finds the sessions' tickets.
    @ObservationIgnored let tickets: TicketFinder
    /// How `gh` stood when last checked; nil until it has been.
    private(set) var gitHub: GitHubCLI.Standing?
    private(set) var isCheckingGitHub = false
    /// Shows the page to sign in to GitHub on; nil in a build that cannot.
    @ObservationIgnored var showSignIn: (() -> Void)?
    /// Why there is no sign-in to GitHub, though the user is signed in.
    @ObservationIgnored var signInTrouble: () -> SignInTrouble? = { nil }
    /// How `gh` stood when the user dismissed the note about signing in.
    private var dismissedNote: GitHubCLI.Standing? {
        didSet { defaults?.set(dismissedNote?.rawValue, forKey: Self.dismissedNoteKey) }
    }
    private static let dismissedNoteKey = "dismissedGitHubNote"
    /// The messages of the refusals whose note the user has dismissed.
    private var dismissedRefusals: Set<String> {
        didSet { defaults?.set(dismissedRefusals.sorted(), forKey: Self.dismissedRefusalsKey) }
    }
    private static let dismissedRefusalsKey = "dismissedGitHubRefusals"
    /// Every window's workspaces, as the Agents panel groups by them.
    private(set) var groups: [PaneGroup] = []
    /// Whether the Agents panels list the agents under their workspaces: they
    /// do until the user says otherwise.
    var groupsByWorkspace = true {
        didSet { defaults?.set(groupsByWorkspace, forKey: Self.groupsByWorkspaceKey) }
    }
    private static let groupsByWorkspaceKey = "agentsGroupedByWorkspace"
    /// The workspaces whose agents the grouped Agents panels hide, by id;
    /// `noWorkspace` for the agents that are in none.
    private var foldedGroups: Set<String> = [] {
        didSet { defaults?.set(foldedGroups.sorted(), forKey: Self.foldedGroupsKey) }
    }
    private static let foldedGroupsKey = "agentsFoldedWorkspaces"
    private static let noWorkspace = "none"
    /// The sessions that worked on a branch pushed to GitHub, for which no
    /// pull request was found.
    private var pushedSessions: Set<String> = []
    /// The sessions whose pull requests could not be looked up for want of a
    /// sign-in to GitHub.
    private var signedOutSessions: Set<String> = []
    /// The organizations that kept a session's pull requests from being looked
    /// up, by session.
    private var refusals: [String: [PullRequestRefusal]] = [:]

    /// `defaults` remembers each model's context window and the note
    /// dismissed, and `archive` is where turns are saved; neither in tests
    /// unless given. Without a `client`, nobody is signed in to GitHub.
    init(
        defaults: UserDefaults? = nil, archive: URL? = nil, usage: UsageRecorder? = nil,
        client: GitHubClient = GitHubClient(token: { nil }), cli: GitHubCLI = .standard,
        pace: PullRequestMonitor.Pace = .init()
    ) {
        self.defaults = defaults
        self.archive = archive
        self.usage = usage
        self.cli = cli
        budget = client.budget
        pullWatch = PullRequestWatch(defaults: defaults)
        tickets = TicketFinder(defaults: defaults)
        dismissedRefusals = Set(defaults?.stringArray(forKey: Self.dismissedRefusalsKey) ?? [])
        dismissedNote = defaults?.string(forKey: Self.dismissedNoteKey).flatMap(GitHubCLI.Standing.init)
        groupsByWorkspace = defaults?.object(forKey: Self.groupsByWorkspaceKey) as? Bool ?? true
        foldedGroups = Set(defaults?.stringArray(forKey: Self.foldedGroupsKey) ?? [])
        roster.knownWindows = (defaults?.dictionary(forKey: Self.windowsKey) as? [String: Int]) ?? [:]
        tickets.agents = { [weak self] in self?.roster.agents ?? [] }
        tickets.change = { [weak self] in self?.change($0) }
        pullWatch.agent = { [weak self] in self?.roster[$0] }
        pullWatch.answer = { [weak self] in self?.answers[.url($0)] }
        pullWatch.ask = { [weak self] in self?.monitor.refresh(Set($0.map { .url($0) })) }
        pullWatch.onChange = { [weak self] in self?.track() }
        monitor = PullRequestMonitor(client: client, pace: pace) { [weak self] in self?.answered($0) }
    }
    /// Git's view of the working tree each agent works in, by pane id; none
    /// outside a repository.
    private(set) var git: [String: AgentGit] = [:]
    @ObservationIgnored private var gitAsked: [String: Date] = [:]
    /// How the pull requests the sessions worked on stand, by URL, as
    /// GitHub last said.
    private(set) var pulls: [String: PullRequest] = [:]
    /// The new URLs of pull requests GitHub has moved, by their old ones, to
    /// correct saved sessions with.
    @ObservationIgnored private var movedPulls: [String: String] = [:]
    @ObservationIgnored private var pullsAsked: [String: Date] = [:]
    @ObservationIgnored private var pullsLoading: Set<String> = []
    /// The panes to ask again once the search running for them ends, and
    /// whether for a push.
    @ObservationIgnored private var pullsAgain: [String: Bool] = [:]
    @ObservationIgnored private var gitLoading: Set<String> = []
    /// The panes to ask git about again once it has answered: their agents
    /// went to another working tree meanwhile.
    @ObservationIgnored private var gitAgain: Set<String> = []
    /// The directory each pane's session was last in, and the folder it last
    /// wrote a file in.
    @ObservationIgnored private var lastDirectory: [String: String] = [:]
    @ObservationIgnored private var lastWritten: [String: String] = [:]
    @ObservationIgnored private var usageAsked: [String: Date] = [:]
    /// Each pane's transcript reader, which goes on from where it stopped.
    @ObservationIgnored private var contextReaders: [String: ContextReader] = [:]
    /// Each pane's latest read of its transcript, which the next waits for.
    @ObservationIgnored private var usageReads: [String: Task<Void, Never>] = [:]
    /// Each pane's git snapshots, one after another, so a turn's end is never
    /// taken before its start.
    @ObservationIgnored private var snapshots: [String: Task<Void, Never>] = [:]
    /// When a running turn's changes were last looked at, by pane.
    @ObservationIgnored private var snapshotAsked: [String: Date] = [:]
    /// The folders the running turn has been seen working in, by pane, so
    /// each is looked up in git once a turn.
    @ObservationIgnored private var seenFolders: [String: Set<String>] = [:]
    /// The paths and commands the running turn's tools were given, by
    /// pane: a worktree that appears during the turn is the turn's only
    /// when one of them names it, or the turn writes in it.
    @ObservationIgnored private var commands: [String: [String]] = [:]
    /// How many of a turn's commands are kept; the oldest go first.
    nonisolated static let commandLimit = 500
    @ObservationIgnored private var listener: AgentListener?
    /// The hooks waiting for an answer, by request id.
    @ObservationIgnored private var replies: [String: AgentReply] = [:]
    /// Whether the user is looking at a pane right now. An agent that comes
    /// to need them there does not call for them.
    @ObservationIgnored var isWatched: (String) -> Bool = { _ in false }
    /// Called when the set of panes whose agent calls for the user changes.
    @ObservationIgnored var onAttentionChange: () -> Void = {}
    /// Called when anything about any agent changes.
    @ObservationIgnored var onChange: () -> Void = {}
    /// Called with an agent that has just come to need the user, unwatched.
    @ObservationIgnored var onNeedsUser: (Agent) -> Void = { _ in }

    // MARK: Claude without its hooks

    @ObservationIgnored private var silence = SilentClaudes()
    /// The panes where Claude runs and its hooks have reported nothing.
    private(set) var silentPanes: [String] = []
    /// Whether the user has put the note about them away, for this run of the app.
    private(set) var isSilenceDismissed = false

    /// Takes the panes that run Claude now, looked at every few seconds.
    func look(atPanesRunningClaude panes: [String], at date: Date = Date()) {
        silence.look(running: panes, reporting: Set(roster.agents.map(\.paneID)), at: date)
        guard silence.panes != silentPanes else { return }
        for pane in silence.panes where !silentPanes.contains(pane) {
            ShellIntegration.standard.log("agent silent pane=\(pane)")
        }
        silentPanes = silence.panes
    }

    func dismissSilence() { isSilenceDismissed = true }

    func start() {
        startSweeping()
        startIndexing()
        checkGitHub()
    }

    /// Takes the hooks' reports at `socket`, and opens it again when its file
    /// is gone. Without the socket the panes still work; the agent list only
    /// stays empty.
    func listen(at socket: URL) throws {
        if let listener, listener.hasSocketFile { return }
        listener = try AgentListener(path: socket.path) { [weak self] event, reply in
            Task { @MainActor in
                guard let self else { return }
                self.apply(event, reply: reply)
            }
        }
    }

    /// Every window's workspaces in order, each with its tabs' panes; the
    /// agents follow that order.
    func setGroups(_ groups: [PaneGroup]) {
        if self.groups != groups { self.groups = groups }
        change { $0.paneOrder = groups.flatMap(\.panes) }
    }

    /// Whether the grouped Agents panels hide a workspace's agents; nil is
    /// the group of those in no workspace.
    func isFolded(_ group: WorkspaceID?) -> Bool { foldedGroups.contains(Self.foldKey(group)) }

    /// Hides a workspace's agents or shows them again, and forgets the
    /// workspaces that are gone.
    func toggleFolded(_ group: WorkspaceID?) {
        let known = Set(groups.map { Self.foldKey($0.id) } + [Self.noWorkspace])
        foldedGroups = foldedGroups.intersection(known).symmetricDifference([Self.foldKey(group)])
    }

    private static func foldKey(_ group: WorkspaceID?) -> String { group?.rawValue.uuidString ?? noWorkspace }

    func apply(_ event: AgentEvent, reply: AgentReply? = nil, at date: Date = Date()) {
        if event.name == AgentEvent.newsWait {
            // No report: the roster is not to hear of it.
            if let reply { pullWatch.wait(pane: event.paneID, session: event.sessionID, reply: reply) }
            return
        }
        if let id = event.requestID, let reply { replies[id] = reply }
        pullWatch.opened(event.pullRequestURLs)
        if event.name == "SessionStart" {
            ShellIntegration.standard.log(
                "agent start pane=\(event.paneID) source=\(event.reason ?? "none") model=\(event.model ?? "none") "
                    + "tokens=\(event.contextTokens.map(String.init) ?? "none")")
        }
        if silentPanes.contains(event.paneID) { silentPanes.removeAll { $0 == event.paneID } }
        change { roster in
            let called = roster[event.paneID]?.needsAttention ?? false
            roster.apply(event, at: date)
            guard let agent = roster[event.paneID], agent.needsAttention, !called else { return }
            if isWatched(agent.paneID) {
                roster.markSeen(paneID: agent.paneID)
            } else {
                onNeedsUser(agent)
            }
        }
        if let usage, let session = event.sessionID ?? roster[event.paneID]?.sessionID,
            let count = SessionTime(counting: event)
        {
            usage.add(count, session: session, directory: event.directory, at: date)
        }
        // Git and the transcript are asked at the ends of a turn, and now
        // and then during one.
        let ends = ["SessionStart", "Stop", "StopFailure", "Interrupt"].contains(event.name)
        loadUsage(pane: event.paneID, now: ends, at: date)
        if ends, event.name != "SessionStart" || event.reason == "compact" { loadLateUsage(pane: event.paneID) }
        loadSubagent(event)
        loadGit(pane: event.paneID, now: ends, at: date)
        loadPulls(pane: event.paneID, now: ends || !event.pullRequestURLs.isEmpty || event.changesPullRequests,
            pushed: event.changesPullRequests, at: date)
        snapshot(after: event, at: date)
        noteWorktree(after: event)
        if let prompt = event.askedByUser, let agent = roster[event.paneID], let session = agent.sessionID {
            tickets.look(inPrompt: prompt, folder: agent.directory, session: session, pane: event.paneID)
        }
        if ends { tickets.retry(pane: event.paneID) }
    }

    /// The least time between two looks at a running turn's changes.
    static let snapshotInterval: TimeInterval = 5
    /// A look at a running turn's changes put off until the interval is up, by pane.
    @ObservationIgnored private var catchUps: [String: Task<Void, Never>] = [:]

    /// The tools that can change files, after which a running turn's
    /// changes are looked at again.
    private static let changingTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "Bash"]
    /// The tools whose detail is the path of the file they write.
    private static let fileTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    /// Takes the git snapshots a turn's changes are told from: when it
    /// begins, when it comes to another repository, now and then while it
    /// runs, and when it ends.
    private func snapshot(after event: AgentEvent, at date: Date) {
        let pane = event.paneID
        guard let agent = roster[pane], let turn = agent.turns.last else { return }
        if event.name == "UserPromptSubmit" {
            // A turn left open, which this prompt has closed.
            if let previous = agent.turns.dropLast().last, previous.ended == date {
                enqueueChanges(pane: pane, turn: previous.id)
            }
            beginSnapshots(pane: pane, turn: turn.id, directory: agent.directory, known: agent.roots, at: date)
            return
        }
        guard turn.isRunning || turn.ended == date else { return }
        // Where the work goes: the session's folder, and the file a tool writes.
        var folders = [event.directory].compactMap { $0 }
        if let tool = event.toolName, Self.fileTools.contains(tool), let path = event.toolDetail, path.hasPrefix("/") {
            folders.append((path as NSString).deletingLastPathComponent)
        }
        for folder in folders where seenFolders[pane, default: []].insert(folder).inserted {
            enqueueSnapshot(pane: pane) { [weak self] in
                guard let root = GitSnapshot.root(of: folder),
                    let known = await self?.roster[pane]?.turns.first(where: { $0.id == turn.id })
                else { return nil }
                // A tree first come to now is measured from its commit: the
                // write that brought the turn here may have landed already.
                let before = known.snapshots.contains { $0.root == root } ? nil : GitSnapshot.head(in: root)
                return { roster in
                    if let before { roster.note(root: root, before: before, turn: turn.id, paneID: pane) }
                    roster.touch(root: root, turn: turn.id, paneID: pane)
                    roster.work(in: root, turn: turn.id, paneID: pane)
                }
            }
        }
        // A command that names a working tree may have changed it, whatever
        // folder the session is in. Its branch is the session's work only
        // when the command commits there or pushes from it.
        if turn.isRunning, let input = event.toolInput {
            commands[pane, default: []].append(input)
            if let count = commands[pane]?.count, count > Self.commandLimit {
                commands[pane]?.removeFirst(count - Self.commandLimit)
            }
            enqueueSnapshot(pane: pane) { [weak self] in
                guard let known = await self?.roster[pane]?.turns.first(where: { $0.id == turn.id }) else { return nil }
                let named = known.snapshots.map(\.root).filter { !known.touched.contains($0) && GitSnapshot.names($0, in: input) }
                let published = known.snapshots.map(\.root).filter { GitSnapshot.publishes(from: $0, in: input) }
                guard !named.isEmpty || !published.isEmpty else { return nil }
                let linked = published.filter(GitSnapshot.isLinked)
                return { roster in
                    for root in linked { roster.note(worktree: root, session: known.sessionID, paneID: pane) }
                    for root in named { roster.touch(root: root, turn: turn.id, paneID: pane) }
                    for root in published { roster.work(in: root, turn: turn.id, paneID: pane) }
                }
            }
        }
        switch event.name {
        case "PostToolUse", "PostToolUseFailure":
            guard turn.isRunning, event.toolName.map(Self.changingTools.contains) == true else { return }
            if let asked = snapshotAsked[pane], date.timeIntervalSince(asked) < Self.snapshotInterval {
                // Too soon: look once the interval is up, so the last of a
                // burst of edits shows even if the turn then goes quiet.
                guard catchUps[pane] == nil else { return }
                let wait = Self.snapshotInterval - date.timeIntervalSince(asked)
                catchUps[pane] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard let self, !Task.isCancelled else { return }
                    self.catchUps[pane] = nil
                    guard self.roster[pane]?.turns.last.map({ $0.id == turn.id && $0.isRunning }) == true else { return }
                    self.snapshotAsked[pane] = Date()
                    self.enqueueChanges(pane: pane, turn: turn.id)
                }
                return
            }
            snapshotAsked[pane] = date
            enqueueChanges(pane: pane, turn: turn.id)
        case "Stop", "StopFailure", "Interrupt", "SessionStart":
            // Only when this event is what ended the turn.
            guard turn.ended == date else { return }
            enqueueChanges(pane: pane, turn: turn.id)
        default:
            break
        }
    }

    /// Notes the linked working tree a session goes to or writes a file in.
    /// Those it commits in, pushes from or makes are found in its commands.
    private func noteWorktree(after event: AgentEvent) {
        let pane = event.paneID
        guard let agent = roster[pane] else { return }
        var folders: [String] = []
        // A subagent can have a directory of its own: that is no move.
        if event.subagentID == nil, let directory = event.directory {
            // Where it starts is no move either.
            if let last = lastDirectory[pane], last != directory { folders.append(directory) }
            lastDirectory[pane] = directory
        }
        if let tool = event.toolName, Self.fileTools.contains(tool), let path = event.toolDetail, path.hasPrefix("/") {
            let folder = (path as NSString).deletingLastPathComponent
            if lastWritten[pane] != folder || !folders.isEmpty { folders.append(folder) }
            lastWritten[pane] = folder
        } else if !folders.isEmpty {
            // Writing where it wrote before is then a move back.
            lastWritten[pane] = nil
        }
        guard !folders.isEmpty else { return }
        let session = agent.sessionID
        // A tree of a subagent's own is not where the session works.
        let own = event.subagentID == nil ? nil : event.directory
        enqueueSnapshot(pane: pane) { [folders] in
            let ownRoot = own.flatMap(GitSnapshot.root)
            let trees = folders.compactMap(GitSnapshot.root).filter { $0 != ownRoot && GitSnapshot.isLinked($0) }
            guard !trees.isEmpty else { return nil }
            return { roster in
                for tree in trees { roster.note(worktree: tree, session: session, paneID: pane) }
            }
        }
    }

    /// The most working trees a turn snapshots as it begins.
    nonisolated static let worktreeLimit = 12

    /// Snapshots, as a turn begins, the repository its session is in, every
    /// one the agent's earlier turns worked in, and every other working tree
    /// of theirs: a shell command can change any of them without the
    /// session ever going there.
    private func beginSnapshots(pane: String, turn: Int, directory: String?, known: [String], at date: Date) {
        snapshotAsked[pane] = date
        seenFolders[pane] = Set([directory].compactMap { $0 })
        commands[pane] = []
        // The agent's own tree first, and alone: its first edit may come
        // in moments, and the turn's start must be taken before it.
        enqueueSnapshot(pane: pane) {
            let clock = ContinuousClock.now
            guard let here = directory.flatMap(GitSnapshot.root), let before = GitSnapshot.take(in: here) else { return nil }
            Self.log("start", pane: pane, trees: 1, since: clock)
            return { roster in
                roster.note(root: here, before: before, turn: turn, paneID: pane)
                roster.touch(root: here, turn: turn, paneID: pane)
                roster.work(in: here, turn: turn, paneID: pane)
            }
        }
        // Then every other tree the agent may come to: its repositories'
        // other worktrees, and those it worked in before.
        enqueueSnapshot(pane: pane) {
            let clock = ContinuousClock.now
            let here = directory.flatMap(GitSnapshot.root)
            var roots = [here].compactMap { $0 }
            for root in known.reversed() where !roots.contains(root) && FileManager.default.fileExists(atPath: root) {
                roots.append(root)
            }
            var worktrees = Set<String>()
            for root in roots {
                for tree in GitSnapshot.worktrees(of: root) {
                    worktrees.insert(tree)
                    if !roots.contains(tree) { roots.append(tree) }
                }
            }
            let others = roots.prefix(Self.worktreeLimit).filter { $0 != here }
            let taken = others.compactMap { root in GitSnapshot.take(in: root).map { (root, $0) } }
            if !others.isEmpty { Self.log("worktrees", pane: pane, trees: others.count, since: clock) }
            let seen = worktrees
            return { roster in
                for (root, before) in taken { roster.note(root: root, before: before, turn: turn, paneID: pane) }
                roster.noteLooked(turn: turn, worktrees: seen, paneID: pane)
            }
        }
    }

    /// Puts how long a turn's snapshots took in the restore log: the start,
    /// the end, and any other that was slow. There to tell what they cost
    /// in a large repository.
    nonisolated private static func log(
        _ what: String, pane: String, trees: Int, since start: ContinuousClock.Instant, skipped: Int = 0, always: Bool = true
    ) {
        let elapsed = ContinuousClock.now - start
        guard always || elapsed >= .seconds(1) || skipped > 0 else { return }
        let ms = Int(elapsed / .milliseconds(1))
        ShellIntegration.standard.log(
            "snapshot \(what) pane=\(pane) trees=\(trees) ms=\(ms)" + (skipped > 0 ? " skipped=\(skipped)" : ""))
    }

    /// Looks at what a turn has changed in each of its repositories, and in
    /// any working tree made since it began.
    private func enqueueChanges(pane: String, turn: Int) {
        let commands = self.commands[pane] ?? []
        enqueueSnapshot(pane: pane) { [weak self] in
            // The turn's parts are known by now: the snapshots run in order.
            guard let started = await self?.roster[pane].flatMap({ agent in
                (agent.turns + agent.clearedTurns).first { $0.id == turn }
            }) else { return nil }
            var parts = started.parts
            var made: [Agent.Turn.Part] = []
            if started.looked {
                var listed = Set(started.snapshots.map(\.root))
                for part in started.snapshots {
                    for tree in GitSnapshot.worktrees(of: part.root)
                    where !started.worktrees.contains(tree) && !listed.contains(tree) {
                        // Another session may add one while this turn runs:
                        // only one this turn's commands named is its own.
                        // One it wrote in is in its snapshots already.
                        guard commands.contains(where: { GitSnapshot.names(tree, in: $0) }),
                            let before = GitSnapshot.creation(of: tree)
                        else { continue }
                        listed.insert(tree)
                        made.append(Agent.Turn.Part(root: tree, before: before))
                    }
                }
                parts += made
            }
            let clock = ContinuousClock.now
            var skipped = 0
            let found = parts.compactMap { part -> (String, String, [GitSnapshot.File])? in
                // A working tree removed since shows no change of its own.
                guard FileManager.default.fileExists(atPath: part.root) else { return (part.root, part.before, []) }
                guard let after = GitSnapshot.snapshot(in: part.root),
                    var files = GitSnapshot.changes(from: part.before, to: after.tree, in: part.root)
                else { return nil }
                // A file too large to be in the snapshots, changed during
                // the turn, still counts: with no diff.
                let large = after.skipped.filter { $0.value >= started.started }.keys.sorted()
                if !large.isEmpty {
                    skipped += large.count
                    files.removeAll { large.contains($0.path) }
                    files += large.map { GitSnapshot.File(path: $0, added: nil, deleted: nil, isTooLarge: true) }
                    files.sort { $0.path < $1.path }
                }
                return (part.root, after.tree, files)
            }
            Self.log(
                started.ended == nil ? "during" : "end", pane: pane, trees: parts.count, since: clock, skipped: skipped,
                always: started.ended != nil)
            let added = made
            // Its commands ran before it was known to be there.
            let published = Set(made.map(\.root)).filter { root in
                commands.contains { GitSnapshot.publishes(from: root, in: $0) }
            }
            return { roster in
                for part in added {
                    roster.note(root: part.root, before: part.before, turn: turn, paneID: pane)
                    roster.touch(root: part.root, turn: turn, paneID: pane)
                    // One it has worked in since is known, and in its place.
                    roster.note(worktree: part.root, isLatest: false, session: started.sessionID, paneID: pane)
                    if published.contains(part.root) { roster.work(in: part.root, turn: turn, paneID: pane) }
                }
                for (root, after, files) in found {
                    roster.note(after: after, files: files, root: root, turn: turn, paneID: pane)
                }
            }
        }
    }

    /// Runs `work` off the main thread after the pane's earlier snapshots,
    /// then applies what it gives to the roster.
    private func enqueueSnapshot(
        pane: String, _ work: @escaping @Sendable () async -> (@Sendable (inout AgentRoster) -> Void)?
    ) {
        let previous = snapshots[pane]
        snapshots[pane] = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard let apply = await work() else { return }
            await self?.applySnapshot(apply)
        }
    }

    private func applySnapshot(_ apply: (inout AgentRoster) -> Void) {
        change(apply)
    }

    /// Reads the transcript for the model and how full the context is, which
    /// the hooks do not say. By itself, not behind git: a large repository
    /// takes git a while, and a resumed session has nothing else to show.
    private func loadUsage(pane: String, now: Bool, at date: Date) {
        guard let transcript = roster[pane]?.transcriptPath else { return }
        if !now, let asked = usageAsked[pane], date.timeIntervalSince(asked) < 15 { return }
        usageAsked[pane] = date
        let previous = usageReads[pane]
        usageReads[pane] = Task.detached(priority: .utility) { [weak self] in
            // After the last read is done, so this one goes on from there.
            await previous?.value
            var reader = await self?.contextReaders[pane].flatMap { $0.path == transcript ? $0 : nil }
                ?? ContextReader(path: transcript)
            reader.read()
            let usage = TranscriptUsage(path: transcript)
            await self?.loadedUsage(pane, transcript, usage, reader)
        }
    }

    /// When a transcript is looked at again after a turn's end, in seconds
    /// from one look to the next.
    private static let lateLooks = [0.25, 0.75, 2]
    /// The looks still to come after each pane's latest turn.
    @ObservationIgnored private var lateUsage: [String: Task<Void, Never>] = [:]

    /// Reads the transcript again when it grows just after a turn's end or a
    /// compaction: Claude may report either before it has written it down.
    private func loadLateUsage(pane: String) {
        lateUsage[pane]?.cancel()
        guard let transcript = roster[pane]?.transcriptPath else { return }
        var size = Self.size(ofFile: transcript)
        lateUsage[pane] = Task { [weak self] in
            for wait in Self.lateLooks {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, let self, self.roster[pane]?.transcriptPath == transcript else { return }
                let now = Self.size(ofFile: transcript)
                guard now != size else { continue }
                size = now
                self.loadUsage(pane: pane, now: true, at: Date())
            }
            self?.lateUsage[pane] = nil
        }
    }

    private static func size(ofFile path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue
    }

    /// The subagents whose files are being read.
    @ObservationIgnored private var subagentsLoading: Set<String> = []

    /// Reads what Claude's file on a subagent says of it. The file is not
    /// there yet when the subagent starts, so it is looked for as the
    /// subagent works and as it stops, until it has been read.
    private func loadSubagent(_ event: AgentEvent) {
        let pane = event.paneID
        guard event.name != "SubagentStart", let id = event.subagentID, let transcript = event.transcriptPath,
            let known = roster[pane]?.turns.last(where: { $0.subagents.contains { $0.id == id } })?
                .subagents.first(where: { $0.id == id }),
            known.description == nil, known.model == nil, subagentsLoading.insert(id).inserted
        else { return }
        Task.detached(priority: .utility) { [weak self] in
            let file = SubagentFile(subagent: id, transcript: transcript)
            await self?.loadedSubagent(file, id: id, pane: pane)
        }
    }

    private func loadedSubagent(_ file: SubagentFile?, id: String, pane: String) {
        subagentsLoading.remove(id)
        guard let file else { return }
        change { $0.note(file, subagent: id, paneID: pane) }
    }

    private func loadedUsage(_ pane: String, _ transcript: String, _ usage: TranscriptUsage?, _ reader: ContextReader) {
        // The pane's agent is gone: so is its reader.
        guard roster[pane] != nil else {
            contextReaders[pane] = nil
            return
        }
        // A `/clear` while it was read moved the agent on to another session.
        guard roster[pane]?.transcriptPath == transcript else { return }
        contextReaders[pane] = reader
        change {
            if let usage { $0.note(usage, paneID: pane) }
            $0.note(context: reader.breakdown, paneID: pane)
            $0.note(compactions: reader.compactions, paneID: pane)
        }
    }

    /// Asks git about the working tree an agent works in: the latest linked
    /// one its session worked in that is still there, else its directory.
    private func loadGit(pane: String, now: Bool, at date: Date) {
        guard let agent = roster[pane], let directory = agent.directory else {
            git[pane] = nil
            return
        }
        let worktrees = agent.worktrees
        if !now, let asked = gitAsked[pane], date.timeIntervalSince(asked) < 15 { return }
        guard !gitLoading.contains(pane) else { return }
        gitAsked[pane] = date
        gitLoading.insert(pane)
        let known = git[pane]
        let asked = Date()
        Task.detached(priority: .utility) { [weak self] in
            let place = worktrees.last(where: GitSnapshot.isLinked) ?? directory
            var loaded = GitStatus.load(directory: place).map(AgentGit.init)
            if let facts = loaded {
                loaded?.progress = BranchProgress.load(in: facts.root)
                if known?.branchName == facts.branchName, known?.root == facts.root {
                    loaded?.pull = known?.pull
                    loaded?.pullTrouble = known?.pullTrouble
                }
                // The default branch has no pull request of its own.
                if let branch = facts.branchName, NewWorktree.base(in: facts.root) != "origin/\(branch)" {
                    loaded?.pullPlace = PullRequestPlace(branch: branch, in: facts.root)
                }
                if loaded?.pullPlace == nil {
                    loaded?.pull = nil
                    loaded?.pullTrouble = nil
                }
            }
            await self?.loadedGit(pane, loaded, asked: now ? asked : nil)
        }
    }

    /// The branches a session's turns worked in, each with where its pull
    /// request is looked up.
    private struct SessionBranches: Sendable {
        struct Branch: Sendable {
            var name: String
            /// Nil when it is not certain which branch on GitHub is meant.
            var place: PullRequestPlace?
            /// Whether a pull request would be missed.
            var isLikely: Bool
        }
        var session: String?
        var branches: [Branch] = []
    }

    /// Finds the branches the session's turns worked in, and keeps up with
    /// their pull requests, the session's others, and those from before a
    /// `/clear`. With `now` GitHub is asked at once; it is asked every so
    /// often anyway. Runs git, so otherwise once a minute at most.
    func loadPulls(pane: String, now: Bool, pushed: Bool = false, at date: Date = Date()) {
        guard let agent = roster[pane] else { return }
        if !now, let asked = pullsAsked[pane], date.timeIntervalSince(asked) < 60 { return }
        guard !pullsLoading.contains(pane) else {
            if now { pullsAgain[pane] = pushed || pullsAgain[pane] == true }
            return
        }
        pullsAsked[pane] = date
        pullsLoading.insert(pane)
        let roots = agent.sessionRoots
        let session = agent.sessionID
        if let session { tickets.look(inBranchesOf: roots, session: session, pane: pane) }
        let asked = Date()
        Task.detached(priority: .utility) { [weak self] in
            var found = SessionBranches(session: session)
            for root in roots where FileManager.default.fileExists(atPath: root) {
                guard let head = Git.run(["symbolic-ref", "--short", "-q", "HEAD"], in: root) else { continue }
                let branch = String(decoding: head, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                // The default branch has no pull request of its own.
                guard !branch.isEmpty, NewWorktree.base(in: root) != "origin/\(branch)" else { continue }
                found.branches.append(.init(
                    name: branch, place: PullRequestPlace(branch: branch, in: root),
                    isLikely: PullRequest.isLikely(branch: branch, in: root)))
            }
            await self?.loadedBranches(pane, found, asked: now ? asked : nil, pushed: pushed)
        }
    }

    private func loadedBranches(_ pane: String, _ found: SessionBranches, asked: Date?, pushed: Bool) {
        pullsLoading.remove(pane)
        defer { if let pushed = pullsAgain.removeValue(forKey: pane) { loadPulls(pane: pane, now: true, pushed: pushed) } }
        // A `/clear` since starts the list over without these.
        guard let agent = roster[pane], agent.sessionID == found.session else { return checks.end(pane: pane) }
        sessionBranches[pane] = found
        track()
        if let asked { monitor.refresh(places(of: agent), since: asked, pushed: pushed) }
        takePulls(pane)
    }

    /// Where the pull requests an agent shows are looked up.
    private func places(of agent: Agent) -> Set<PullRequestPlace> {
        var places = Set((agent.pullRequests + agent.earlierPullRequests).map { PullRequestPlace.url($0) })
        if let known = sessionBranches[agent.paneID], known.session == agent.sessionID {
            places.formUnion(known.branches.compactMap(\.place))
        }
        if let place = git[agent.paneID]?.pullPlace { places.insert(place) }
        return places
    }

    /// Has the monitor keep up with what the agents show now, and only that.
    private func track() {
        let places = roster.agents.reduce(into: Set<PullRequestPlace>()) { $0.formUnion(self.places(of: $1)) }
        let awaited = Set(pullWatch.awaited.map { PullRequestPlace.url($0) })
        defer { endChecks() }
        guard places != tracked.places || awaited != tracked.awaited else { return }
        tracked = (places, awaited)
        answers = answers.filter { places.contains($0.key) }
        checks.take(answers)
        monitor.track(places, awaited: awaited)
    }

    /// The app has come to the front or gone from it.
    func isInFront(_ isInFront: Bool) {
        monitor.isInFront(isInFront)
        // Not at each switch back and forth.
        if isInFront { monitor.refresh(since: Date() - 5) }
    }

    /// Asks GitHub about all that is shown, as when the Mac has slept.
    func refreshPulls() { monitor.refresh() }

    /// The user wants to know how an agent's pull requests stand now.
    func checkPulls(pane: String) {
        // Nothing is sent before then: the heading says so.
        checks.limit(until: budget?.pause())
        guard checks.limitedUntil == nil, checks.checking[pane] == nil, roster[pane] != nil else { return }
        checks.start(pane: pane, at: Date())
        loadPulls(pane: pane, now: true)
    }

    /// Ends what the user asked for once GitHub was asked about all of it,
    /// whether or not it did say.
    private func endChecks() {
        for (pane, date) in checks.checking {
            let isDone = roster[pane].map { places(of: $0).allSatisfy { answers[$0].map { $0.asked >= date } ?? false } }
            if isDone ?? true { checks.end(pane: pane) }
        }
    }

    /// GitHub has said how some pull requests stand, or did not say.
    private func answered(_ found: [PullRequestPlace: PullRequestMonitor.Answer]) {
        var changed: Set<PullRequestPlace> = []
        for (place, answer) in found where tracked.places.contains(place) {
            if answers[place].map({ $0.pull != answer.pull || $0.error != answer.error }) ?? true { changed.insert(place) }
            answers[place] = answer
        }
        checks.take(answers)
        checks.limit(until: budget?.pause())
        if !changed.isEmpty {
            for pane in git.keys {
                guard var facts = git[pane], let place = facts.pullPlace, changed.contains(place) else { continue }
                takePull(&facts)
                show(facts, pane: pane)
            }
            for agent in roster.agents where !changed.isDisjoint(with: places(of: agent)) { takePulls(agent.paneID) }
            askBranches(ofGone: changed)
        }
        endChecks()
        pullWatch.answered()
    }

    /// Whether GitHub says there is no such pull request, or none for the user to see.
    private func isGone(_ url: String) -> Bool {
        answers[.url(url)].map { $0.error == nil && $0.pull == nil } ?? false
    }

    /// A branch is seldom asked about once its pull request is known: when
    /// that one is gone, what the branch said of it is out of date.
    private func askBranches(ofGone changed: Set<PullRequestPlace>) {
        let gone = Set(changed.compactMap { if case .url(let url) = $0, isGone(url) { url } else { nil } })
        guard !gone.isEmpty else { return }
        let branches = answers.filter { place, answer in
            if case .branch = place, let url = answer.pull?.url { gone.contains(url) } else { false }
        }
        if !branches.isEmpty { monitor.refresh(Set(branches.keys)) }
    }

    /// Puts what is known of the branch's pull request with the rest.
    private func takePull(_ facts: inout AgentGit) {
        guard let place = facts.pullPlace, let answer = answers[place] else { return }
        switch answer.error {
        case nil: (facts.pull, facts.pullTrouble) = (answer.pull, nil)
        // What GitHub did not say is no change, but a note may say why.
        case .signedOut, .refused: facts.pullTrouble = answer.error
        default: break
        }
    }

    /// Goes through what is known of an agent's pull requests: the session's
    /// own, those of the branches it worked in, and those from before a `/clear`.
    private func takePulls(_ pane: String) {
        guard let agent = roster[pane], let known = sessionBranches[pane], known.session == agent.sessionID else { return }
        let listed = agent.listedPullRequests
        var found: [PullRequest] = []
        var branches: [String] = []
        var isPushed = false
        var isSignedOut = false
        var refusals: [PullRequestRefusal] = []
        // Whether GitHub left something unsaid for a reason that passes.
        var isUnsure = false
        // A refusal is noted when the user would miss the pull request: that of `url`, or a branch's.
        func answer(_ place: PullRequestPlace, url: String? = nil, isMissed: Bool) -> PullRequest? {
            guard let answer = answers[place] else {
                isUnsure = true
                return nil
            }
            switch answer.error {
            case nil: return answer.pull
            case .signedOut: isSignedOut = true
            case .refused(let refusal):
                if isMissed { PullRequestRefusal.note(refusal, of: url.map { [$0] } ?? [], in: &refusals) }
            default: isUnsure = true
            }
            return nil
        }
        for branch in known.branches {
            if !branches.contains(branch.name) { branches.append(branch.name) }
            if let pull = branch.place.flatMap({ answer($0, isMissed: branch.isLikely) }) {
                if !found.contains(where: { $0.url == pull.url }) { found.append(pull) }
            } else if branch.isLikely {
                isPushed = true
            }
        }
        // GitHub answers with another URL once the repository has moved.
        var moved: [String: String] = [:]
        for url in agent.pullRequests where !found.contains(where: { $0.url == url }) {
            guard let pull = answer(.url(url), url: url, isMissed: listed.contains(url)) else { continue }
            if pull.url != url { moved[url] = pull.url }
            if !found.contains(where: { $0.url == pull.url }) { found.append(pull) }
        }
        // Apart from the rest: these are not the current session's.
        var before: [PullRequest] = []
        for url in agent.earlierPullRequests where !(found + before).contains(where: { $0.url == url }) {
            guard let pull = answer(.url(url), url: url, isMissed: true) else { continue }
            if pull.url != url { moved[url] = pull.url }
            if !(found + before).contains(where: { $0.url == pull.url }) { before.append(pull) }
        }
        loadedPulls(
            pane, session: known.session, found, earlier: before, moved: moved, branches: branches, isPushed: isPushed,
            isSignedOut: isSignedOut, refusals: refusals, isUnsure: isUnsure)
    }

    /// Finds out how `gh` stands. Once it is ready where it was not, the
    /// pull requests missed until now are looked up.
    func checkGitHub() {
        guard !isCheckingGitHub else { return }
        isCheckingGitHub = true
        let cli = cli
        Task.detached(priority: .utility) { [weak self] in
            let standing = cli.standing()
            await self?.checkedGitHub(standing)
        }
    }

    private func checkedGitHub(_ standing: GitHubCLI.Standing) {
        isCheckingGitHub = false
        let before = gitHub
        gitHub = standing
        if standing == .ready, let before, before != .ready { signInChanged() }
    }

    /// There may be a sign-in to GitHub where there was none, none where there
    /// was one, or another: looks up the pull requests missed until now again,
    /// and those listed, whose note may come or go.
    func signInChanged() {
        monitor.forgetLimits()
        checks.limit(until: nil)
        for agent in roster.agents {
            let isMissed = agent.sessionID.map { signedOutSessions.contains($0) || refusals[$0] != nil } == true
            let facts = git[agent.paneID]
            guard isMissed || facts?.pull != nil || facts?.pullTrouble != nil
                || !(agent.listedPullRequests + agent.earlierPullRequests).isEmpty
            else { continue }
            loadPulls(pane: agent.paneID, now: true)
            loadGit(pane: agent.paneID, now: true, at: Date())
        }
    }

    /// How `gh` stands, when the want of a sign-in to GitHub keeps an agent's
    /// pull requests from showing or from being kept current, and the user has
    /// not dismissed that.
    func gitHubNote(for agent: Agent) -> GitHubCLI.Standing? {
        let hasListed = !(agent.listedPullRequests + agent.earlierPullRequests).isEmpty
        let facts = git[agent.paneID]
        let isMissed = agent.sessionID.map { signedOutSessions.contains($0) && (hasListed || pushedSessions.contains($0)) } == true
        guard let gitHub, gitHub != dismissedNote, gitHub.remedy != nil || showSignIn != nil,
            isMissed || (facts?.pull != nil && facts?.pullTrouble == .signedOut)
        else { return nil }
        return gitHub
    }

    func dismissGitHubNote() {
        dismissedNote = gitHub
    }

    /// The organizations that keep an agent's pull requests from showing or
    /// from being kept current, but for those the user has dismissed.
    func gitHubRefusals(for agent: Agent) -> [PullRequestRefusal] {
        let listed = agent.listedPullRequests + agent.earlierPullRequests
        var all = (agent.sessionID.flatMap { refusals[$0] } ?? []).compactMap { known -> PullRequestRefusal? in
            // One may have been removed from the list since.
            let urls = known.urls.filter(listed.contains)
            return urls.isEmpty && !known.urls.isEmpty ? nil : PullRequestRefusal(refusal: known.refusal, urls: urls)
        }
        if let facts = git[agent.paneID], let pull = facts.pull, case .refused(let refusal) = facts.pullTrouble {
            PullRequestRefusal.note(refusal, of: [pull.url], in: &all)
        }
        return all.filter { !dismissedRefusals.contains($0.refusal.message) }
    }

    func dismiss(_ refusal: GitHubRefusal) {
        dismissedRefusals.insert(refusal.message)
    }

    private func loadedPulls(
        _ pane: String, session: String?, _ found: [PullRequest], earlier: [PullRequest], moved: [String: String],
        branches: [String], isPushed: Bool, isSignedOut: Bool, refusals refused: [PullRequestRefusal], isUnsure: Bool
    ) {
        if let session, pushedSessions.contains(session) != isPushed {
            if isPushed { pushedSessions.insert(session) } else { pushedSessions.remove(session) }
        }
        if let session, signedOutSessions.contains(session) != isSignedOut {
            if isSignedOut { signedOutSessions.insert(session) } else { signedOutSessions.remove(session) }
            // `gh` may have been signed out since it was looked at.
            if isSignedOut, gitHub == .ready { checkGitHub() }
        }
        if let session {
            let before = refusals[session] ?? []
            // What GitHub did not say does not end a refusal.
            var now = isUnsure ? before : refused
            if isUnsure { for one in refused { PullRequestRefusal.note(one.refusal, of: one.urls, in: &now) } }
            if now != before { refusals[session] = now.isEmpty ? nil : now }
            // One that has ended is news if it comes back. Only by what the
            // organization now gives: it lets anyone see what is public.
            for refusal in before.map(\.refusal) where !now.contains(where: { $0.refusal == refusal }) {
                guard let organization = refusal.organization?.lowercased() else { continue }
                let isLetIn = (found + earlier).contains {
                    $0.url.lowercased().hasPrefix("https://github.com/\(organization)/")
                }
                if isLetIn, dismissedRefusals.contains(refusal.message) { dismissedRefusals.remove(refusal.message) }
            }
        }
        // Trouble that comes back is news again.
        if !(found.isEmpty && earlier.isEmpty), dismissedNote != nil { dismissedNote = nil }
        for (old, new) in moved {
            // One moved before may have moved on, or back.
            movedPulls = movedPulls.mapValues { $0 == old ? new : $0 }
            movedPulls[old] = new
            pullWatch.moved(old, to: new)
        }
        let titles = Dictionary(found.filter { !$0.title.isEmpty }.map { ($0.url, $0.title) }) { $1 }
        change {
            // First, so that none is taken for one not listed before.
            $0.follow(movedPullRequests: moved)
            $0.note(pullRequests: found.map(\.url), paneID: pane)
            $0.note(branches: branches, pullRequestTitles: titles, paneID: pane)
        }
        if let session, let opened = roster[pane]?.openedPullRequests {
            tickets.look(inTitles: titles.filter { opened.contains($0.key) }, session: session, pane: pane)
        }
        for pull in found + earlier where pulls[pull.url] != pull { pulls[pull.url] = pull }
        let listed = Set(roster.agents.flatMap { $0.pullRequests + $0.earlierPullRequests + $0.pullRequestsToBringBack })
        // One that is gone stays with its session, and shows again if GitHub does.
        let shown = Set((found + earlier).map(\.url))
        for url in pulls.keys where !listed.contains(url) || (isGone(url) && !shown.contains(url)) { pulls[url] = nil }
    }

    private func loadedGit(_ pane: String, _ loaded: AgentGit?, asked: Date?) {
        gitLoading.remove(pane)
        let again = gitAgain.remove(pane) != nil
        guard roster[pane] != nil else { return }
        var loaded = loaded
        if var facts = loaded {
            takePull(&facts)
            loaded = facts
        }
        show(loaded, pane: pane)
        track()
        if let asked, let place = loaded?.pullPlace { monitor.refresh([place], since: asked) }
        if again { loadGit(pane: pane, now: true, at: Date()) }
    }

    private func show(_ facts: AgentGit?, pane: String) {
        // `gh` may have been signed out since it was looked at.
        if facts?.pullTrouble == .signedOut, git[pane]?.pullTrouble != .signedOut, gitHub == .ready { checkGitHub() }
        if git[pane] != facts { git[pane] = facts }
    }

    /// Answers a permission request from outside its pane.
    func answer(approval id: String, allow: Bool) {
        replies.removeValue(forKey: id)?.send(allow ? AgentReply.allow : AgentReply.deny)
        change { $0.resolve(approval: id) }
    }

    /// Hangs up on the hooks whose request is no longer open: it was
    /// answered in the pane, or the session moved on.
    private func dropAnsweredRequests() {
        let open = roster.approvals
        for id in replies.keys where !open.contains(id) {
            replies.removeValue(forKey: id)?.send(nil)
        }
    }

    /// The user has looked a turn over, or takes that back.
    func mark(turn: Int, reviewed: Bool, paneID: String) {
        change { $0.mark(turn: turn, reviewed: reviewed, paneID: paneID) }
    }

    /// The user's comments on a turn's lines, as they are now.
    func set(comments: [ReviewComment], turn: Int, paneID: String) {
        change { $0.set(comments: comments, turn: turn, paneID: paneID) }
    }

    /// The files of a turn's repository the user has reverted, as they are now.
    func set(reverted: [String], root: String, turn: Int, paneID: String) {
        change { $0.set(reverted: reverted, root: root, turn: turn, paneID: paneID) }
    }

    /// The user has looked over every turn of an agent's that waits for review.
    func markAllReviewed(paneID: String) {
        guard roster[paneID]?.toReview ?? 0 > 0 else { return }
        change { $0.markAllReviewed(paneID: paneID) }
    }

    /// The user has cleared the pull requests from before a `/clear`.
    func hideEarlierPullRequests(paneID: String) {
        let titles = pulls.mapValues(\.title)
        change { $0.hideEarlierPullRequests(titles: titles, paneID: paneID) }
    }

    /// The user takes that back.
    func undoClearingPullRequests(paneID: String) {
        change { $0.undoClearingPullRequests(paneID: paneID) }
        // Not asked for while they were off the list.
        loadPulls(pane: paneID, now: true)
    }

    /// The user says a pull request is not the session's, or not that of the
    /// sessions before a `/clear`.
    func remove(pullRequest url: String, earlier: Bool, paneID: String) {
        change { $0.remove(pullRequest: url, earlier: earlier, paneID: paneID) }
    }

    /// The user says that the session works on a ticket it had mentioned.
    func link(ticket id: AgentTicket.ID, paneID: String) {
        change { $0.link(ticket: id, paneID: paneID) }
    }

    /// The user says a ticket is not the session's, or not that of the
    /// sessions before a `/clear`.
    func remove(ticket id: AgentTicket.ID, earlier: Bool, paneID: String) {
        change { $0.remove(ticket: id, earlier: earlier, paneID: paneID) }
    }

    /// The user has cleared the tickets from before a `/clear`.
    func hideEarlierTickets(paneID: String) {
        change { $0.hideEarlierTickets(paneID: paneID) }
    }

    /// The user takes that back.
    func undoClearingTickets(paneID: String) {
        change { $0.undoClearingTickets(paneID: paneID) }
    }

    /// The user is looking at a pane.
    func seen(pane: String) {
        guard roster[pane]?.needsAttention == true else { return }
        change { $0.markSeen(paneID: pane) }
    }

    private func change(_ body: (inout AgentRoster) -> Void) {
        var changed = roster
        body(&changed)
        defer { dropAnsweredRequests() }
        guard changed != roster else { return }
        let calling = roster.attention
        if changed.knownWindows != roster.knownWindows {
            defaults?.set(changed.knownWindows, forKey: Self.windowsKey)
        }
        let before = roster
        roster = changed
        noteTime()
        pullWatch.agentsChanged()
        for agent in changed.agents {
            if let session = agent.sessionID, restored[agent.paneID, default: []].insert(session).inserted {
                restore(session: session, pane: agent.paneID)
            }
            let was = before[agent.paneID]
            if agent.turns != was?.turns || agent.sessionPullRequests != was?.sessionPullRequests
                || agent.sessionTickets != was?.sessionTickets
                || agent.sessionDetails != was?.sessionDetails
            {
                scheduleSave(agent.paneID)
            }
            if agent.worktrees.last != was?.worktrees.last {
                if gitLoading.contains(agent.paneID) {
                    gitAgain.insert(agent.paneID)
                } else {
                    loadGit(pane: agent.paneID, now: true, at: Date())
                }
            }
        }
        for pane in lastDirectory.keys where changed[pane] == nil { lastDirectory[pane] = nil }
        for pane in lastWritten.keys where changed[pane] == nil { lastWritten[pane] = nil }
        for pane in restored.keys where changed[pane] == nil { restored[pane] = nil }
        for pane in git.keys where changed[pane] == nil {
            git[pane] = nil
            gitAsked[pane] = nil
        }
        for pane in pullsAsked.keys where changed[pane] == nil {
            pullsAsked[pane] = nil
            sessionBranches[pane] = nil
        }
        track()
        for pane in snapshots.keys where changed[pane] == nil {
            snapshots[pane] = nil
            snapshotAsked[pane] = nil
            seenFolders[pane] = nil
            commands[pane] = nil
            catchUps.removeValue(forKey: pane)?.cancel()
        }
        if changed.attention != calling { onAttentionChange() }
        onChange()
    }

    func stop() {
        listener?.stop()
        listener = nil
        sweeping?.cancel()
        indexing?.cancel()
        saveNow(synchronously: true)
    }

    // MARK: Saved turns

    /// Gives a pane's agent the turns saved for a session it has come to.
    private func restore(session: String, pane: String) {
        guard let archive else { return }
        Self.archiveQueue.async { [weak self] in
            guard let saved = TurnArchive.load(sessionID: session, from: archive) else { return }
            Task { @MainActor in self?.restored(saved, pane: pane) }
        }
    }

    private func restored(_ saved: TurnArchive, pane: String) {
        change { $0.restore(saved, paneID: pane) }
        // Asked at the session's start, before its turns were back to tell
        // which branches it worked in.
        loadPulls(pane: pane, now: true)
        tickets.retry(pane: pane)
    }

    private func scheduleSave(_ pane: String) {
        guard archive != nil else { return }
        unsaved.insert(pane)
        guard saving == nil else { return }
        saving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.saveNow()
        }
    }

    /// Every read and write of saved turns, in the order they were asked
    /// for: two writes of one session from detached tasks could land out of
    /// order, and an older copy of its turns replace the newer one.
    private nonisolated static let archiveQueue = DispatchQueue(label: "ttyrant.turn-archive", qos: .utility)

    /// Writes each changed agent's turns, one file per session: in the
    /// background, or before returning when the app is quitting.
    func saveNow(synchronously: Bool = false) {
        saving?.cancel()
        saving = nil
        if synchronously, let usage {
            noteTime(settling: true)
            usage.save()
        }
        guard let archive else { return }
        let agents = unsaved.compactMap { roster[$0] }
        let archives = agents.flatMap(Self.archives)
        let moved = movedPulls
        unsaved = []
        guard !agents.isEmpty else { return }
        let write: @Sendable () -> Void = {
            for saved in archives {
                do { try saved.save(in: archive) } catch { NSLog("Could not save the turns of \(saved.sessionID): \(error)") }
            }
            for agent in agents { Self.saveTurnless(of: agent, moved: moved, in: archive) }
        }
        if synchronously { Self.archiveQueue.sync(execute: write) } else { Self.archiveQueue.async(execute: write) }
    }

    /// An agent's turns by the session they were asked in.
    nonisolated static func archives(of agent: Agent) -> [TurnArchive] {
        let sessions = Dictionary(grouping: agent.turns.filter { $0.sessionID != nil }) { $0.sessionID! }
        return sessions.map { session, turns in
            let details = agent.sessionDetails[session]
            return TurnArchive(
                sessionID: session, transcriptPath: agent.transcripts[session], turns: turns,
                pullRequests: agent.sessionPullRequests[session], name: details?.name,
                branches: details.flatMap { $0.branches.isEmpty ? nil : $0.branches },
                pullRequestTitles: details.flatMap { $0.pullRequestTitles.isEmpty ? nil : $0.pullRequestTitles },
                openedPullRequests: details.flatMap { $0.openedPullRequests.isEmpty ? nil : $0.openedPullRequests },
                removedPullRequests: details.flatMap {
                    $0.removedPullRequests.isEmpty ? nil : $0.removedPullRequests.sorted()
                }, tickets: agent.sessionTickets[session],
                worktrees: details.flatMap { $0.worktrees.isEmpty ? nil : $0.worktrees })
        }
    }

    /// Saves what is known of an agent's sessions that have no turns, as
    /// when the user removed them. Added to what is in the file, never in
    /// place of it: a session just resumed may not have its turns back yet.
    /// Only a pull request that has moved gives up its old URL there.
    private nonisolated static func saveTurnless(of agent: Agent, moved: [String: String], in archive: URL) {
        let withTurns = Set(agent.turns.compactMap(\.sessionID))
        let known = Set(agent.sessionPullRequests.keys).union(agent.sessionDetails.keys).union(agent.sessionTickets.keys)
        for session in known.subtracting(withTurns) {
            let was = TurnArchive.load(sessionID: session, from: archive)
            var saved = was ?? TurnArchive(sessionID: session, transcriptPath: nil, turns: [])
            saved.follow(movedPullRequests: moved)
            saved.merge(
                details: agent.sessionDetails[session], pullRequests: agent.sessionPullRequests[session] ?? [],
                tickets: agent.sessionTickets[session], transcriptPath: agent.transcripts[session])
            guard saved != was else { continue }
            do { try saved.save(in: archive) } catch { NSLog("Could not save the session \(session): \(error)") }
        }
    }

    /// A saved session that Claude can still resume.
    struct PastSession: Sendable {
        var id: String
        var transcript: String
        /// Empty when it has none.
        var name: String
        var ended: Date?
        var record: SessionRecord
        /// When each of its turns began, by the turn's number.
        var turnStarts: [Int: Date]
    }

    /// The names read from the transcripts of sessions saved without one;
    /// an empty one has none.
    @ObservationIgnored private var transcriptNames: [String: String] = [:]

    /// The sessions with saved turns, the latest first, read off the main
    /// thread. Those a pane's agent holds are among them.
    func pastSessions() async -> [PastSession] {
        guard let archive else { return [] }
        // On the queue of the saves, so none is read half way through them.
        let all = await withCheckedContinuation { done in
            Self.archiveQueue.async { done.resume(returning: TurnArchive.all(in: archive)) }
        }
        let known = transcriptNames
        // Side by side: reading a name goes through the end of a transcript.
        let sessions = await withTaskGroup(of: (Int, PastSession?).self) { group in
            for (index, saved) in all.enumerated() {
                group.addTask(priority: .userInitiated) { (index, Self.pastSession(saved, name: known[saved.sessionID])) }
            }
            var found = [PastSession?](repeating: nil, count: all.count)
            for await (index, session) in group { found[index] = session }
            return found.compactMap { $0 }
        }
        for session in sessions { transcriptNames[session.id] = session.name }
        return sessions
    }

    /// A saved session by its id; nil when Claude can't resume it.
    func pastSession(id: String) async -> PastSession? {
        guard let archive else { return nil }
        let name = transcriptNames[id]
        return await withCheckedContinuation { done in
            Self.archiveQueue.async {
                let saved = TurnArchive.load(sessionID: id, from: archive)
                done.resume(returning: saved.flatMap { Self.pastSession($0, name: name) })
            }
        }
    }

    /// A saved session as the search lists it; nil when Claude can't resume it.
    private nonisolated static func pastSession(_ saved: TurnArchive, name: String?) -> PastSession? {
        guard UUID(uuidString: saved.sessionID) != nil, let transcript = saved.transcriptPath,
            FileManager.default.fileExists(atPath: transcript)
        else { return nil }
        var saved = saved
        let name = saved.name ?? name ?? TranscriptUsage(path: transcript)?.sessionName ?? ""
        saved.name = name.isEmpty ? nil : name
        let last = saved.turns.last
        // With its turns removed, the transcript says when it was last at work.
        let written = last == nil ? try? FileManager.default.attributesOfItem(atPath: transcript)[.modificationDate] as? Date : nil
        return PastSession(
            id: saved.sessionID, transcript: transcript, name: name, ended: last?.ended ?? last?.started ?? written,
            record: SessionRecord(saved),
            turnStarts: Dictionary(saved.turns.map { ($0.id, $0.started) }) { _, last in last })
    }

    /// Deletes saved turns whose transcript Claude has deleted and old
    /// dropped images, and trims the restore log, at once and then once a day.
    private func startSweeping() {
        guard let archive, sweeping == nil else { return }
        sweeping = Task.detached(priority: .background) {
            while !Task.isCancelled {
                let removed = TurnArchive.sweep(in: archive)
                if !removed.isEmpty { ShellIntegration.standard.log("turns swept count=\(removed.count)") }
                let images = DroppedImages.sweep()
                if !images.isEmpty { ShellIntegration.standard.log("dropped images swept count=\(images.count)") }
                ShellIntegration.standard.trimRestoreLog()
                try? await Task.sleep(for: .seconds(24 * 3600))
            }
        }
    }

    // MARK: Usage by day

    /// How long after one look at the transcripts the next one starts.
    private static let indexInterval: Duration = .seconds(300)

    /// Adds what the transcripts have gained to the index of usage, at once
    /// and then every few minutes.
    private func startIndexing() {
        guard let usage, indexing == nil else { return }
        indexing = Task.detached(priority: .background) { [weak self] in
            while !Task.isCancelled {
                await self?.noteTime(settling: true)
                usage.refresh()
                try? await Task.sleep(for: Self.indexInterval)
            }
        }
    }

    /// Adds up the time of the sessions whose state has changed, or of every
    /// session when `settling`.
    private func noteTime(settling: Bool = false) {
        guard let usage else { return }
        for span in clock.read(roster.agents, settling: settling) { usage.add(span) }
    }

    /// Marks a saved turn reviewed when no agent holds it any longer, as
    /// from a review tab opened again after its agent is gone.
    func markSaved(session: String, turn started: Date, reviewed: Bool) {
        guard let archive else { return }
        Self.archiveQueue.async {
            guard var saved = TurnArchive.load(sessionID: session, from: archive),
                let index = saved.index(ofTurnStarted: started)
            else { return }
            saved.turns[index].reviewed = reviewed
            try? saved.save(in: archive)
        }
    }

    /// Saves a turn's comments when no agent holds it any longer.
    func saveComments(_ comments: [ReviewComment], session: String, turn started: Date) {
        guard let archive else { return }
        Self.archiveQueue.async {
            guard var saved = TurnArchive.load(sessionID: session, from: archive),
                let index = saved.index(ofTurnStarted: started)
            else { return }
            saved.turns[index].comments = comments.isEmpty ? nil : comments
            try? saved.save(in: archive)
        }
    }

    /// Saves which files of a turn's repository are reverted when no agent
    /// holds the turn any longer.
    func saveReverted(_ reverted: [String], root: String, session: String, turn started: Date) {
        guard let archive else { return }
        Self.archiveQueue.async {
            guard var saved = TurnArchive.load(sessionID: session, from: archive),
                let index = saved.index(ofTurnStarted: started),
                let part = saved.turns[index].snapshots.firstIndex(where: { $0.root == root })
            else { return }
            saved.turns[index].snapshots[part].reverted = reverted.isEmpty ? nil : reverted
            try? saved.save(in: archive)
        }
    }

    /// Removes a turn from its agent and from where it is saved. A review
    /// tab open on it closes, as it watches `removedTurns`.
    func remove(turn id: Int, paneID: String) {
        var removed: Agent.Turn?
        change { removed = $0.remove(turn: id, paneID: paneID) }
        guard let removed else { return }
        forgetSaved([(paneID, removed)])
    }

    /// Removes every finished turn of the agent in `paneID`, or of every
    /// agent when it is nil, from the agents and from where they are saved.
    /// Running turns stay. Gives how many were removed.
    @discardableResult
    func removeFinishedTurns(paneID: String? = nil) -> Int {
        var removed: [(paneID: String, turn: Agent.Turn)] = []
        change { removed = $0.removeFinishedTurns(paneID: paneID) }
        forgetSaved(removed)
        return removed.count
    }

    /// Brings back the finished turns cleared last from the agent in
    /// `paneID`, and saves them with their sessions again.
    func undoClearingTurns(paneID: String) {
        var back: [Agent.Turn] = []
        change { back = $0.undoClearingTurns(paneID: paneID) }
        for turn in back {
            removedTurns.remove(RemovedTurn(pane: paneID, session: turn.sessionID, started: turn.started))
        }
    }

    /// Notes turns the user removed, and takes them out of their sessions'
    /// files. A session left with none keeps its name, branches and pull
    /// requests, so it can still be found and resumed.
    private func forgetSaved(_ removed: [(paneID: String, turn: Agent.Turn)]) {
        for (pane, turn) in removed {
            removedTurns.insert(RemovedTurn(pane: pane, session: turn.sessionID, started: turn.started))
        }
        guard let archive else { return }
        let bySession = Dictionary(grouping: removed.compactMap { item in
            item.turn.sessionID.map { (session: $0, started: item.turn.started) }
        }) { $0.session }
        guard !bySession.isEmpty else { return }
        Self.archiveQueue.async {
            for (session, turns) in bySession {
                guard var saved = TurnArchive.load(sessionID: session, from: archive),
                    saved.removeTurns(started: turns.map(\.started)) > 0
                else { continue }
                try? saved.save(in: archive)
            }
        }
    }

    /// The pane's shell is back at a prompt, so no Claude runs in it.
    func forget(pane: PaneID) {
        let name = pane.rawValue.uuidString
        if let agent = roster[name] {
            // Worth a line: an agent dropped while its Claude still runs is a bug.
            ShellIntegration.standard.log("agent dropped pane=\(name) state=\(agent.state.rawValue)")
        }
        change { $0.remove(paneID: name) }
    }

    /// Drops the agents of panes that are gone.
    func keep(only panes: Set<PaneID>) {
        let live = Set(panes.map(\.rawValue.uuidString))
        change { roster in
            for agent in roster.agents where !live.contains(agent.paneID) {
                roster.remove(paneID: agent.paneID)
            }
        }
    }
}

