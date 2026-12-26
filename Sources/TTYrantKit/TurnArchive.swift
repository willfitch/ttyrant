import Foundation

/// One Claude session's turns as saved between runs: a file each in the
/// app's `turns` folder, named after the session. A file lasts as long as
/// Claude keeps the session's transcript, and never longer than `maxAge`
/// since it was last written.
public struct TurnArchive: Codable, Equatable, Sendable {
    public var sessionID: String
    /// Claude's transcript of the session: once it is gone, so is the file.
    public var transcriptPath: String?
    public var turns: [Agent.Turn]
    /// The URLs of the pull requests the session worked on, oldest first.
    /// Nil in files saved before they were kept.
    public var pullRequests: [String]?
    /// The session's name, the branches it worked on and its pull requests'
    /// titles by URL, to search by. Nil when not known, and in files saved
    /// before they were kept.
    public var name: String?
    public var branches: [String]?
    public var pullRequestTitles: [String: String]?
    /// Whether the session opened each pull request, by URL, or only worked
    /// on its branch; one not here is not known.
    public var openedPullRequests: [String: Bool]?
    /// The URLs of the pull requests the user has removed from the session,
    /// in order. They stay in `pullRequests`, but it is not found by them.
    public var removedPullRequests: [String]?
    /// The session's tickets, oldest first, those the user has removed among
    /// them, and the texts still to be looked up. Nil when there are none,
    /// and in files saved before they were kept.
    public var tickets: [AgentTicket]?
    public var ticketQuestions: [TicketQuestion]?
    /// The linked working trees the session worked in, the latest last. Nil
    /// when there are none, and in files saved before they were kept.
    public var worktrees: [String]?

    public init(
        sessionID: String, transcriptPath: String?, turns: [Agent.Turn], pullRequests: [String]? = nil,
        name: String? = nil, branches: [String]? = nil, pullRequestTitles: [String: String]? = nil,
        openedPullRequests: [String: Bool]? = nil, removedPullRequests: [String]? = nil,
        tickets: SessionTickets? = nil, worktrees: [String]? = nil
    ) {
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.turns = turns
        self.pullRequests = pullRequests
        self.name = name
        self.branches = branches
        self.pullRequestTitles = pullRequestTitles
        self.openedPullRequests = openedPullRequests
        self.removedPullRequests = removedPullRequests
        self.worktrees = worktrees
        set(tickets ?? SessionTickets())
    }

    private mutating func set(_ held: SessionTickets) {
        tickets = held.all.isEmpty ? nil : held.all
        ticketQuestions = held.questions.isEmpty ? nil : held.questions
    }

    public static let format = FileFormat(
        name: "agent turns",
        migrations: [
            // 1 to 2: a turn may hold `comments`, and the file `pullRequests`. The shape of the rest is unchanged; the
            // version goes up so a build that does not know them will not save over them.
            { _ in },
            // 2 to 3: a turn's part may hold `reverted`, and a comment `action`. Nothing else changes.
            { _ in },
            // 3 to 4: the file may hold `name`, `branches`, `pullRequestTitles` and
            // `openedPullRequests`. Nothing else changes.
            { _ in },
            // 4 to 5: a turn has `subagents`, none known in those saved before, and may hold `promptID`; a tool call
            // may hold `subagentID`.
            { body in
                guard let turns = body["turns"] as? [[String: Any]] else { return }
                body["turns"] = turns.map { $0.merging(["subagents": [Any]()]) { saved, _ in saved } }
            },
            // 5 to 6: a turn may hold `openedPullRequests`. Nothing else changes.
            { _ in },
            // 6 to 7: the file may hold `hiddenPullRequests`, no longer read. Nothing else changes.
            { _ in },
            // 7 to 8: the file may hold `removedPullRequests`. Nothing else changes.
            { _ in },
            // 8 to 9: the file may hold `tickets` and `ticketQuestions`. Nothing else changes.
            { _ in },
            // 9 to 10: the file may hold `worktrees`. Nothing else changes.
            { _ in },
        ])
    public static let standardDirectory = ShellIntegration.standard.root.appendingPathComponent("turns")
    /// How long a file is kept since it was last written, whatever its transcript.
    public static let maxAge: TimeInterval = 60 * 24 * 3600

    /// The file a session's turns are saved in; nil for an id that is not
    /// safe in a file name.
    public static func url(for sessionID: String, in directory: URL = standardDirectory) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard !sessionID.isEmpty, sessionID.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return directory.appendingPathComponent("\(sessionID).json")
    }

    /// A session's saved turns, or nil when there are none this build can
    /// read. A file at an older version is saved at the current one, its
    /// original kept beside it.
    public static func load(sessionID: String, from directory: URL = standardDirectory) -> TurnArchive? {
        guard let url = url(for: sessionID, in: directory) else { return nil }
        let read = (try? format.upgradeInPlace(at: url)) ?? format.read(try? Data(contentsOf: url))
        return decoded(read)
    }

    /// Every session's saved turns that this build can read, the one written
    /// last first. Only reads: a file at an older version stays as it is, as
    /// saving it again would start its `maxAge` over.
    public static func all(in directory: URL = standardDirectory) -> [TurnArchive] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func written(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return files.filter { $0.pathExtension == "json" }
            .map { (url: $0, written: written($0)) }
            .sorted { $0.written > $1.written }
            .compactMap { decoded(format.read(try? Data(contentsOf: $0.url))) }
    }

    private static func decoded(_ read: FileFormat.Read) -> TurnArchive? {
        switch read.status {
        case .current, .upgraded: break
        default: return nil
        }
        guard let body = read.body else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TurnArchive.self, from: body)
    }

    /// Whether there is anything to keep: turns, or what says which session
    /// it was once the user has removed them.
    public var isEmpty: Bool {
        turns.isEmpty && name == nil && (pullRequests ?? []).isEmpty && (branches ?? []).isEmpty
            && tickets == nil && ticketQuestions == nil
    }

    /// Adds what is known of the session now to what was saved, dropping
    /// nothing. The turns stay as they are.
    public mutating func merge(
        details: Agent.SessionDetails?, pullRequests urls: [String], tickets found: SessionTickets? = nil,
        transcriptPath path: String?
    ) {
        transcriptPath = path ?? transcriptPath
        if let found {
            set(.merged(saved: SessionTickets(all: tickets ?? [], questions: ticketQuestions ?? []), found: found))
        }
        let saved = pullRequests ?? []
        let pulls = saved + urls.filter { !saved.contains($0) }
        pullRequests = pulls.isEmpty ? nil : pulls
        guard let details else { return }
        name = details.name ?? name
        let known = branches ?? []
        let all = known + details.branches.filter { !known.contains($0) }
        branches = all.isEmpty ? nil : all
        let titles = (pullRequestTitles ?? [:]).merging(details.pullRequestTitles) { $1 }
        pullRequestTitles = titles.isEmpty ? nil : titles
        let opened = Agent.SessionDetails.opened(saved: openedPullRequests ?? [:], of: saved, found: details.openedPullRequests)
        openedPullRequests = opened.isEmpty ? nil : opened
        let removed = details.removedPullRequests.union(removedPullRequests ?? [])
        removedPullRequests = removed.isEmpty ? nil : removed.sorted()
        let trees = Agent.SessionDetails.worktrees(saved: worktrees ?? [], found: details.worktrees)
        worktrees = trees.isEmpty ? nil : trees
    }

    /// Puts pull requests' new URLs, by their old ones, in place of the old.
    public mutating func follow(movedPullRequests moves: [String: String]) {
        var urls = pullRequests ?? []
        var titles = pullRequestTitles ?? [:]
        var opened = openedPullRequests ?? [:]
        var hidden: Set<String> = []
        var removed = Set(removedPullRequests ?? [])
        PullRequest.follow(moves, in: &urls, titles: &titles, opened: &opened, hidden: &hidden, removed: &removed)
        for turn in turns.indices { turns[turn].follow(movedPullRequests: moves) }
        pullRequests = urls.isEmpty ? nil : urls
        pullRequestTitles = titles.isEmpty ? nil : titles
        openedPullRequests = opened.isEmpty ? nil : opened
        removedPullRequests = removed.isEmpty ? nil : removed.sorted()
    }

    /// Saves the session, or deletes its file when there is nothing to keep.
    /// A file a newer build wrote is left alone.
    public func save(in directory: URL = standardDirectory) throws {
        guard let url = Self.url(for: sessionID, in: directory) else { return }
        guard Self.format.allowsWriting(over: try? Data(contentsOf: url)) else { return }
        if isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try PrivateFiles.createFolder(at: directory)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try PrivateFiles.write(Self.format.stamped(encoder.encode(self)), to: url)
    }

    /// Where the turn that began at `started` is among the saved ones. The
    /// file keeps whole seconds, so a turn in memory matches to the second.
    public func index(ofTurnStarted started: Date) -> Int? {
        let second = started.timeIntervalSince1970.rounded(.down)
        return turns.firstIndex { $0.started.timeIntervalSince1970.rounded(.down) == second }
    }

    /// Drops the saved turns that began at any of `starts`, matched to the
    /// second as in `index(ofTurnStarted:)`. Gives how many were dropped.
    @discardableResult
    public mutating func removeTurns(started starts: [Date]) -> Int {
        let seconds = Set(starts.map { $0.timeIntervalSince1970.rounded(.down) })
        let before = turns.count
        turns.removeAll { seconds.contains($0.started.timeIntervalSince1970.rounded(.down)) }
        return before - turns.count
    }

    /// Deletes the files whose session's transcript is gone, and every file
    /// not written in `maxAge`. Gives the names of the files deleted.
    @discardableResult
    public static func sweep(in directory: URL = standardDirectory, now: Date = Date(), maxAge: TimeInterval = maxAge)
        -> [String]
    {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed: [String] = []
        for name in names where name.hasSuffix(".json") || name.hasSuffix(".bak") {
            let url = directory.appendingPathComponent(name)
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            var stale = modified.map { now.timeIntervalSince($0) > maxAge } ?? false
            if !stale, name.hasSuffix(".json"),
                let object = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
                let transcript = object["transcriptPath"] as? String
            {
                stale = !FileManager.default.fileExists(atPath: transcript)
            }
            if stale, (try? FileManager.default.removeItem(at: url)) != nil { removed.append(name) }
        }
        return removed
    }
}
