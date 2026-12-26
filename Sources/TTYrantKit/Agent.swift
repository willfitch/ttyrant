import Foundation

/// What one Claude hook call said, as the pane's hook script sent it: the
/// pane's id and the JSON Claude gave the hook.
public struct AgentEvent: Equatable, Sendable {
    public var paneID: String
    /// Claude's name for the hook, such as `PreToolUse` or `Stop`.
    public var name: String
    public var sessionID: String?
    public var directory: String?
    public var permissionMode: String?
    public var toolName: String?
    /// The part of the tool's input worth a line: a command, a path, a pattern.
    public var toolDetail: String?
    /// A command or path given to the tool, whole: what tells which working
    /// trees it works in.
    public var toolInput: String?
    public var lastMessage: String?
    /// `Notification`'s kind, such as `permission_prompt` or `idle_prompt`.
    public var notificationType: String?
    /// `SessionStart`'s source or `SessionEnd`'s reason.
    public var reason: String?
    public var model: String?
    public var contextPercent: Double?
    /// Set when a subagent made the call, not the session itself.
    public var subagentID: String?
    /// The kind of subagent, such as `Explore`.
    public var subagentType: String?
    /// What the user typed, on `UserPromptSubmit`.
    public var prompt: String?
    /// Which prompt the event is work for. A subagent's events keep the id
    /// of the prompt that led to it, even once a later turn has begun.
    public var promptID: String?
    /// The session's transcript, a file of one JSON record a line.
    public var transcriptPath: String?
    /// How many tokens the model's context holds.
    public var contextWindow: Int?
    /// How many the context holds now, which a resumed session's start says.
    public var contextTokens: Int?
    /// Names a `PermissionRequest` whose hook waits for an answer. The
    /// listener gives it; Claude's JSON has nothing of the kind.
    public var requestID: String?
    /// The background work still running, as `Stop` and `SubagentStop` list
    /// it; nil when the event has no list.
    public var backgroundTasks: [Agent.BackgroundTask]?
    /// Background work a tool call started, on `PostToolUse`.
    public var startedTask: Agent.BackgroundTask?
    /// The pull requests a `gh pr create` printed, on `PostToolUse`.
    public var pullRequestURLs: [String] = []
    /// Whether a command that may change how a pull request stands has run,
    /// such as `git push`, on `PostToolUse`.
    public var changesPullRequests = false

    /// The name given to a call that is no report: a hook that stays on the
    /// line after a turn's end, for news to wake Claude with.
    public static let newsWait = "TTYrantNewsWait"

    public init(paneID: String, name: String) {
        self.paneID = paneID
        self.name = name
    }

    /// Reads a message from the hook script: the pane id on the first line,
    /// with ` wait` after it from a hook that waits for news, and the hook's
    /// JSON after that. Nil until the JSON is whole.
    public init?(message: Data) {
        guard let newline = message.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
        var pane = String(decoding: message[message.startIndex..<newline], as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        let waits = pane.hasSuffix(" wait")
        if waits { pane.removeLast(" wait".count) }
        guard !pane.isEmpty else { return nil }
        self.init(paneID: pane, payload: Data(message[message.index(after: newline)...]))
        if waits { name = Self.newsWait }
    }

    public init?(paneID: String, payload: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
            let name = json["hook_event_name"] as? String
        else { return nil }
        self.init(paneID: paneID, name: name)
        sessionID = json["session_id"] as? String
        directory = json["cwd"] as? String
        permissionMode = json["permission_mode"] as? String
        toolName = json["tool_name"] as? String
        toolDetail = (json["tool_input"] as? [String: Any]).flatMap(Self.detail)
        if let input = json["tool_input"] as? [String: Any] {
            let texts = ["command", "file_path", "notebook_path", "path"].compactMap { input[$0] as? String }
            if !texts.isEmpty { toolInput = String(texts.joined(separator: "\n").prefix(20_000)) }
        }
        lastMessage = json["last_assistant_message"] as? String
        notificationType = json["notification_type"] as? String
        reason = (json["reason"] as? String) ?? (json["source"] as? String)
        subagentID = json["agent_id"] as? String
        subagentType = json["agent_type"] as? String
        prompt = json["prompt"] as? String
        promptID = json["prompt_id"] as? String
        transcriptPath = json["transcript_path"] as? String
        if let model = json["model"] as? String {
            self.model = ModelName.display(model)
        } else if let model = json["model"] as? [String: Any] {
            self.model = (model["display_name"] as? String) ?? (model["id"] as? String)
        }
        if let window = json["context_window"] as? [String: Any] {
            contextPercent = (window["used_percentage"] as? NSNumber)?.doubleValue
            contextWindow = (window["context_window_size"] as? NSNumber)?.intValue
        }
        contextTokens = (json["context_tokens"] as? NSNumber)?.intValue
        if let tasks = json["background_tasks"] as? [[String: Any]] {
            backgroundTasks = tasks.compactMap { task in
                guard let id = task["id"] as? String, !id.isEmpty else { return nil }
                // Only what still runs counts; a list may name finished work.
                if let status = task["status"] as? String, Self.finishedStatuses.contains(status) { return nil }
                return Agent.BackgroundTask(id: id, kind: task["type"] as? String, description: task["description"] as? String)
            }
        }
        if name == "PostToolUse", let response = json["tool_response"] as? [String: Any] {
            let description = (json["tool_input"] as? [String: Any])?["description"] as? String
            if toolName == "Bash", let command = (json["tool_input"] as? [String: Any])?["command"] as? String {
                changesPullRequests = ShellText.changesPullRequest(command)
            }
            // Only what it opened: other commands print pull requests it
            // merely looked at, or name the command without running it.
            if toolName == "Bash", let command = (json["tool_input"] as? [String: Any])?["command"] as? String,
                ShellText.opensPullRequest(command), let output = response["stdout"] as? String
            {
                pullRequestURLs = PullRequest.urls(in: output)
            }
            if let id = response["backgroundTaskId"] as? String {
                startedTask = Agent.BackgroundTask(id: id, kind: "shell", description: description)
            } else if let id = response["taskId"] as? String {
                startedTask = Agent.BackgroundTask(id: id, kind: "monitor", description: description)
            } else if let id = response["agentId"] as? String, response["status"] as? String == "async_launched" {
                startedTask = Agent.BackgroundTask(id: id, kind: "subagent", description: description)
            }
        }
    }

    /// The statuses of background work that no longer runs.
    private static let finishedStatuses: Set<String> = ["completed", "failed", "killed", "stopped"]

    /// One line out of a tool's input.
    static func detail(_ input: [String: Any]) -> String? {
        // AskUserQuestion: the first question asked.
        if let questions = input["questions"] as? [[String: Any]],
            let question = questions.first?["question"] as? String, !question.isEmpty
        {
            return String(question.prefix(300))
        }
        for key in detailKeys {
            if let value = input[key] as? String, !value.isEmpty {
                let line = value.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first
                return line.map { String($0.prefix(200)) }
            }
        }
        return nil
    }

    /// What a tool's input is known by, the likeliest first.
    private static let detailKeys = ["command", "file_path", "pattern", "url", "query", "description", "prompt", "skill"]

    /// The whole of what `detail` gives a line of, to copy: the command with
    /// every line, the path, the pattern. Input known by nothing is given
    /// as JSON.
    static func text(_ input: [String: Any]) -> String? {
        for key in detailKeys {
            if let value = input[key] as? String, !value.isEmpty { return String(value.prefix(100_000)) }
        }
        guard !input.isEmpty,
            let data = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(String(decoding: data, as: UTF8.self).prefix(100_000))
    }
}

/// A Claude session running in a pane, as its hooks have described it.
public struct Agent: Equatable, Identifiable, Sendable {
    public enum State: String, Equatable, Sendable {
        /// Started, and nothing asked of it yet.
        case idle
        case working
        /// Asking for a permission.
        case blocked
        /// Finished its turn: waiting on the user.
        case done
    }

    /// Which program the agent is. Claude Code is the only one so far.
    public enum Kind: String, Equatable, Sendable {
        case claude
    }

    /// One tool call the session, or a subagent of it, made.
    public struct ToolCall: Codable, Equatable, Identifiable, Sendable {
        public let id: Int
        public var name: String
        public var detail: String?
        public var date: Date
        public var isSubagent: Bool
        /// Which subagent made it. Nil for the session's own calls, and in
        /// turns saved before it was kept.
        public var subagentID: String? = nil
        public var failed = false

        public var line: String { detail.map { "\(name): \($0)" } ?? name }
    }

    /// A tool call Claude asks to make, whose hook waits for the user's
    /// answer. Claude asks in its pane too; whichever answers first counts.
    public struct Approval: Equatable, Identifiable, Sendable {
        public let id: String
        public var toolName: String
        public var toolDetail: String?

        public var line: String { toolDetail.map { "\(toolName): \($0)" } ?? toolName }
    }

    /// The tool Claude asks the user a multiple-choice question with. It comes
    /// as a permission request, but the answer is a choice made in the pane.
    public static let questionTool = "AskUserQuestion"
    /// The tool Claude ends plan mode with. It too comes as a permission
    /// request, but the answer is one of several choices made in the pane,
    /// and Claude does not take a hook's plain yes for it.
    public static let planTool = "ExitPlanMode"

    /// A subagent the session, or another subagent, started.
    public struct Subagent: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        /// The kind of subagent, such as `Explore`.
        public var type: String?
        /// What it was started for, in a few words, and the model it runs
        /// on: from the file Claude keeps on it (see `SubagentFile`). Nil
        /// until that is read, and when it cannot be.
        public var description: String?
        public var model: String?
        public var started: Date
        public var ended: Date?
        /// Its latest tool calls, the newest last. Kept in its turn only.
        public var tools: [ToolCall] = []
        /// How many tool calls it made, `tools` holding only the latest.
        public var toolCount = 0

        public var isRunning: Bool { ended == nil }

        /// How many tool calls a subagent keeps.
        public static let toolHistory = 100

        public init(id: String, type: String?, started: Date) {
            self.id = id
            self.type = type
            self.started = started
        }

        /// What it is, for a line: its description, else its type.
        public var title: String { description ?? type ?? "Subagent" }
        /// What goes under the title: its model, after its type when the
        /// title is not that.
        public var subtitle: String? {
            let parts = [description == nil ? nil : type, model].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }

        mutating func note(_ file: SubagentFile, sessionModel: String?) {
            description = file.description ?? description
            model = (file.inheritsModel ? sessionModel : file.model) ?? model
        }
    }

    /// Work Claude runs in the background: a shell command, a Monitor or a
    /// subagent. Claude takes a turn of its own when it finishes.
    public struct BackgroundTask: Equatable, Identifiable, Sendable {
        public let id: String
        /// `shell`, `monitor` or `subagent`.
        public var kind: String?
        public var description: String?

        public init(id: String, kind: String?, description: String?) {
            self.id = id
            self.kind = kind
            self.description = description
        }

        /// What it is, for a line.
        public var line: String {
            if let description, !description.isEmpty { return description }
            switch kind {
            case "shell": return "Background command"
            case "monitor": return "Monitor"
            case "subagent": return "Background agent"
            default: return "Background task"
            }
        }
    }

    /// What Claude is told when background work ends: the prompt of the
    /// turn it then takes. One prompt can carry several.
    public struct TaskNotification: Equatable, Sendable {
        public var taskID: String
        public var status: String?
        /// Claude's one line on it, such as `Background command "…" completed (exit code 0)`.
        public var summary: String?

        /// Every notification in a prompt; empty when it is not one.
        public static func all(in prompt: String) -> [TaskNotification] {
            guard prompt.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<task-notification>") else { return [] }
            return prompt.components(separatedBy: "<task-notification>").dropFirst().compactMap { block in
                guard let id = field("task-id", in: block), !id.isEmpty else { return nil }
                return TaskNotification(taskID: id, status: field("status", in: block), summary: field("summary", in: block))
            }
        }

        private static func field(_ name: String, in block: String) -> String? {
            guard let open = block.range(of: "<\(name)>"),
                let close = block.range(of: "</\(name)>", range: open.upperBound..<block.endIndex)
            else { return nil }
            return block[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// How many tool calls are kept.
    public static let toolHistory = 40

    public var id: String { paneID }
    public let paneID: String
    /// Every event comes from Claude's hooks, so every agent is Claude.
    public var kind: Kind = .claude
    public var sessionID: String?
    public var state: State = .idle
    /// When it came into `state`.
    public var since: Date
    /// When its conversation began: the process started, a `/clear` began
    /// another, or a session was resumed. A compaction keeps it.
    public var sessionStarted: Date?
    public var directory: String?
    public var permissionMode: String?
    /// The tool it is running, or asking to run.
    public var toolName: String?
    public var toolDetail: String?
    /// What it said at the end of its last turn.
    public var lastMessage: String?
    public var model: String?
    public var contextPercent: Double?
    /// The tokens its context holds, which a `/clear` mark can go by.
    public var contextTokens: Int?
    public var transcriptPath: String?
    public var contextWindow: Int?
    /// What fills its context, by kind, from its transcript. A `/clear`
    /// starts it over.
    public var context: ContextBreakdown?
    /// How many times its session was compacted, from its transcript, so
    /// those from before a resume count too. Another session starts it over.
    public var compactions = 0
    /// The last tool call that auto mode refused, until the next prompt.
    public var denied: String?
    /// What the user last asked of it.
    public var prompt: String?
    /// Every turn since the Claude process started, oldest first: each
    /// prompt, what Claude did for it, and what it changed. Kept across a
    /// `/clear`, so earlier work can still be looked over.
    public var turns: [Turn] = []
    /// How many of its turns wait for review.
    public var toReview: Int { turns.count(where: \.needsReview) }
    private var turnCount = 0
    /// Each session's transcript, by session id: a saved session's turns are
    /// kept for as long as Claude keeps its transcript.
    public var transcripts: [String: String] = [:]
    /// The repositories its turns have worked in, the latest last: each
    /// new turn looks at all of them, so work carried on in a worktree an
    /// earlier turn moved to is still seen.
    public var roots: [String] = []
    /// How many repositories an agent remembers.
    public static let rootHistory = 8
    /// The URLs of the pull requests the session has worked on, oldest
    /// first: one it opened, or one of a branch its turns worked in. A
    /// `/clear` starts the list over, as does a new session; a compaction
    /// keeps it, and a session resumed has its own again.
    public var pullRequests: [String] {
        get { sessionPullRequests[sessionID ?? ""] ?? [] }
        set { sessionPullRequests[sessionID ?? ""] = newValue.isEmpty ? nil : newValue }
    }
    /// Those of `pullRequests` to show: without any the user has removed.
    public var listedPullRequests: [String] { listedPullRequests(of: sessionID ?? "") }
    /// Those of `listedPullRequests` the session opened itself.
    public var openedPullRequests: [String] {
        let opened = sessionDetails[sessionID ?? ""]?.openedPullRequests ?? [:]
        return listedPullRequests.filter { opened[$0] == true }
    }
    private func listedPullRequests(of session: String) -> [String] {
        let removed = sessionDetails[session]?.removedPullRequests ?? []
        return (sessionPullRequests[session] ?? []).filter { !removed.contains($0) }
    }
    /// Each session's pull requests, by session id: kept across a `/clear`
    /// with the turns, to be saved with them.
    public internal(set) var sessionPullRequests: [String: [String]] = [:]
    /// The pull requests of the agent's other sessions, those before a
    /// `/clear`, without any the current one lists too or the user has hidden
    /// or removed: the session prompted last comes last, and each session's are oldest
    /// first.
    public var earlierPullRequests: [String] {
        var found: [String] = []
        for url in earlierSessions(of: sessionPullRequests.keys).flatMap({ session in
            let hidden = sessionDetails[session]?.hiddenPullRequests ?? []
            return listedPullRequests(of: session).filter { !hidden.contains($0) }
        })
        where !found.contains(url) && !listedPullRequests.contains(url) {
            found.append(url)
        }
        return found
    }
    /// Those of some sessions that are not the current one, the one prompted last at the end.
    func earlierSessions(of sessions: some Sequence<String>) -> [String] {
        var prompted: [String: Date] = [:]
        for turn in turns {
            if let session = turn.sessionID { prompted[session] = turn.started }
        }
        return sessions.filter { $0 != sessionID ?? "" }.sorted {
            // A session whose turns are all removed goes first.
            (prompted[$0] ?? .distantPast, $0) < (prompted[$1] ?? .distantPast, $1)
        }
    }
    /// Each session's tickets, by session id, kept as its pull requests are.
    public internal(set) var sessionTickets: [String: SessionTickets] = [:]
    /// The tickets the user cleared last from those before a `/clear`, by
    /// session, to bring back. Not saved.
    var clearedTickets: [String: Set<AgentTicket.ID>] = [:]
    /// What else a session is searched by, and what of it is hidden.
    public struct SessionDetails: Equatable, Sendable {
        public var name: String?
        /// The branches its turns worked on, the default branch left out.
        public var branches: [String] = []
        /// Its pull requests' titles, by URL.
        public var pullRequestTitles: [String: String] = [:]
        /// Whether the session opened each of its pull requests, by URL, or
        /// only worked on its branch. One not here was saved before this was
        /// kept: nobody knows.
        public var openedPullRequests: [String: Bool] = [:]
        /// The URLs of its pull requests the user has cleared from those
        /// before a `/clear`. The session keeps them, and is found by them.
        /// Not saved: resuming the session takes this back.
        public var hiddenPullRequests: Set<String> = []
        /// The URLs of its pull requests the user has removed, as not the
        /// session's: neither shown nor found by search. They stay in the
        /// session's list, so that finding one again adds nothing, and a
        /// repository's move is followed.
        public var removedPullRequests: Set<String> = []
        /// The linked working trees it worked in, the latest last: where it
        /// is at work when that is not the directory it runs in.
        public var worktrees: [String] = []
        /// How many of them are kept.
        static let worktreeHistory = 8

        /// Puts the trees found after those saved, each once, at its latest place.
        static func worktrees(saved: [String], found: [String]) -> [String] {
            Array((saved.filter { !found.contains($0) } + found).suffix(worktreeHistory))
        }

        /// Adds what was found to what was saved. A session may have opened a
        /// pull request without its file saying so, and then come across it
        /// again on its branch: that is not known to be only worked on.
        static func opened(saved: [String: Bool], of urls: [String], found: [String: Bool]) -> [String: Bool] {
            var all = saved
            for (url, opened) in found where opened || !urls.contains(url) { all[url] = opened }
            return all
        }
    }
    /// Each session's details, by session id, kept as its pull requests are.
    public internal(set) var sessionDetails: [String: SessionDetails] = [:]
    /// The linked working trees the current session worked in, the latest last.
    public var worktrees: [String] { sessionDetails[sessionID ?? ""]?.worktrees ?? [] }
    /// The sessions its pane still shows: its own, and those before a
    /// `/clear` with turns left.
    public var heldSessions: Set<String> {
        Set(turns.compactMap(\.sessionID)).union([sessionID].compactMap { $0 })
    }

    /// One prompt and the work Claude did for it.
    public struct Turn: Codable, Equatable, Identifiable, Sendable {
        public enum End: String, Codable, Equatable, Sendable {
            case finished
            case interrupted
            case failed
        }

        public internal(set) var id: Int
        /// What the user asked; empty when the prompt had no text.
        public var prompt: String
        /// The session it was asked in: a `/clear` starts another.
        public var sessionID: String?
        /// Claude's id for the prompt. Nil in turns saved before it was kept.
        public var promptID: String?
        public var started: Date
        public var ended: Date?
        public var end: End?
        /// Its tool calls, the session's and its subagents', the newest last.
        public var tools: [ToolCall] = []
        /// How many tool calls it made, `tools` holding only the latest.
        public var toolCount = 0
        /// The subagents started for it, oldest first, kept once they are
        /// done. One in the background can outlast the turn, and a workflow
        /// can start one after the turn has ended.
        public var subagents: [Subagent] = []
        /// What Claude said when it ended.
        public var message: String?
        /// Every working tree snapshotted for the turn, in the order it came
        /// to them. Filled by the app, not by the hooks.
        public var snapshots: [Part] = []
        /// The working trees the turn is known to have worked in: the one it
        /// began in, one it made, went into, wrote a file in, or named in a
        /// command. Another agent's work in the rest is not this turn's.
        public var touched: Set<String> = []
        /// What the turn did in each working tree it worked in.
        public var parts: [Part] { snapshots.filter { touched.contains($0.root) } }
        /// Whether the app has looked for the repository the turn began in.
        public var looked = false
        /// The working trees there were when the turn began: one not among
        /// them by its end was made by the turn.
        public var worktrees: Set<String> = []

        /// What a turn did in one repository.
        public struct Part: Codable, Equatable, Identifiable, Sendable {
            public var id: String { root }
            public var root: String
            /// The working tree as a git tree when the turn came to it.
            public var before: String
            /// The working tree as last looked at: when the turn ended, or
            /// now and then while it ran.
            public var after: String?
            /// The files changed between `before` and `after`; nil until known.
            public var files: [GitSnapshot.File]?
            /// The files the user has put back as they were in `before`.
            /// Nil when none are, and in turns saved before they could be.
            public var reverted: [String]?

            public init(root: String, before: String) {
                self.root = root
                self.before = before
            }
        }

        public var isRunning: Bool { ended == nil }

        /// Set when the user has looked the turn's changes over.
        public var reviewed = false
        /// What the user wrote on its lines in the review, sent or not. Nil
        /// in turns saved before there were comments.
        public var comments: [ReviewComment]?

        /// The URLs of the pull requests opened in it, oldest first. Nil when
        /// none were, and in turns saved before they were kept: one found by
        /// its branch is the session's alone.
        public var openedPullRequests: [String]?

        /// Whether the turn is over, changed files, and is not yet reviewed.
        public var needsReview: Bool {
            !isRunning && !reviewed && parts.contains { $0.files?.isEmpty == false }
        }

        /// Every file it changed, in every repository: how many, and their lines.
        public var totals: (files: Int, added: Int, deleted: Int) {
            let files = parts.flatMap { $0.files ?? [] }
            return (files.count, files.reduce(0) { $0 + ($1.added ?? 0) }, files.reduce(0) { $0 + ($1.deleted ?? 0) })
        }

        /// The commands it ran that failed.
        public var failedCommands: [ToolCall] { tools.filter { $0.failed && $0.name == "Bash" } }

        /// How many tool calls a turn keeps.
        public static let toolHistory = 300

        public init(id: Int, prompt: String, sessionID: String? = nil, promptID: String? = nil, started: Date) {
            self.id = id
            self.prompt = prompt
            self.sessionID = sessionID
            self.promptID = promptID
            self.started = started
        }
    }

    /// How many turns an agent keeps.
    public static let turnHistory = 100

    mutating func begin(turn text: String, promptID: String? = nil, at date: Date) {
        turnCount += 1
        settleTyped(by: text, at: date)
        // Any turn left open ended without a word from Claude.
        if let last = turns.indices.last, turns[last].ended == nil {
            turns[last].ended = date
            turns[last].end = .interrupted
        }
        turns.append(
            Turn(
                id: turnCount, prompt: text.trimmingCharacters(in: .whitespacesAndNewlines), sessionID: sessionID,
                promptID: promptID, started: date))
        if turns.count > Self.turnHistory { turns.removeFirst(turns.count - Self.turnHistory) }
    }

    /// Comments typed into Claude's prompt are sent if the prompt the user
    /// submitted holds them, and wait to be sent again if not.
    mutating func settleTyped(by prompt: String, at date: Date) {
        for index in turns.indices {
            guard var comments = turns[index].comments, comments.contains(where: { $0.typed != nil && $0.sent == nil }) else {
                continue
            }
            for item in comments.indices where comments[item].typed != nil && comments[item].sent == nil {
                if comments[item].isIn(prompt: prompt) { comments[item].sent = date }
                comments[item].typed = nil
            }
            turns[index].comments = comments
        }
    }

    mutating func restore(_ archive: TurnArchive) {
        if let transcript = archive.transcriptPath, transcripts[archive.sessionID] == nil {
            transcripts[archive.sessionID] = transcript
        }
        // The session's pull requests come back with it, even when a
        // `/clear` has ended it since: those it found since, after them.
        if let saved = archive.pullRequests, !saved.isEmpty {
            let found = sessionPullRequests[archive.sessionID] ?? []
            sessionPullRequests[archive.sessionID] = saved + found.filter { !saved.contains($0) }
        }
        var details = sessionDetails[archive.sessionID] ?? SessionDetails()
        details.name = details.name ?? archive.name
        let branches = archive.branches ?? []
        details.branches = branches + details.branches.filter { !branches.contains($0) }
        details.pullRequestTitles.merge(archive.pullRequestTitles ?? [:]) { found, _ in found }
        details.openedPullRequests = SessionDetails.opened(
            saved: archive.openedPullRequests ?? [:], of: archive.pullRequests ?? [], found: details.openedPullRequests)
        details.removedPullRequests.formUnion(archive.removedPullRequests ?? [])
        details.worktrees = SessionDetails.worktrees(saved: archive.worktrees ?? [], found: details.worktrees)
        if details != SessionDetails() { sessionDetails[archive.sessionID] = details }
        let saved = SessionTickets(all: archive.tickets ?? [], questions: archive.ticketQuestions ?? [])
        if saved != SessionTickets() {
            sessionTickets[archive.sessionID] = .merged(saved: saved, found: sessionTickets[archive.sessionID] ?? .init())
        }
        // One may have been removed before its turns were back.
        defer { dropRemovedPullRequests(of: archive.sessionID) }
        // Its subagents ended with the Claude that ran them.
        putBack(archive.turns, running: [])
    }

    /// Puts turns back among those there are, by when they began, leaving
    /// any it already has. `running` are the subagents still at work.
    private mutating func putBack(_ old: [Turn], running: Set<String>) {
        let have = Set(turns.map { TurnKey(session: $0.sessionID, started: $0.started) })
        var taken = Set(turns.map(\.id))
        var restored: [Turn] = []
        for var turn in old where !have.contains(TurnKey(session: turn.sessionID, started: turn.started)) {
            // Saved while it ran: it ended with the Claude that ran it.
            if turn.ended == nil {
                turn.ended = turn.started
                turn.end = .interrupted
            }
            // The others were last heard of at their latest call.
            for index in turn.subagents.indices
            where turn.subagents[index].isRunning && !running.contains(turn.subagents[index].id) {
                turn.subagents[index].ended = turn.subagents[index].tools.last?.date ?? turn.subagents[index].started
            }
            if !taken.insert(turn.id).inserted {
                turnCount = max(turnCount, taken.max() ?? 0) + 1
                turn.id = turnCount
                taken.insert(turn.id)
            }
            restored.append(turn)
        }
        guard !restored.isEmpty else { return }
        turnCount = max(turnCount, taken.max() ?? 0)
        turns = (restored + turns).sorted { $0.started < $1.started }
        if turns.count > Self.turnHistory { turns.removeFirst(turns.count - Self.turnHistory) }
        for root in restored.flatMap({ $0.parts.map(\.root) }) where !roots.contains(root) {
            roots.insert(root, at: 0)
        }
        if roots.count > Self.rootHistory { roots.removeFirst(roots.count - Self.rootHistory) }
    }

    private struct TurnKey: Hashable {
        var session: String?
        var started: Date
    }

    /// The finished turns the user cleared last, to bring back. Not saved.
    public internal(set) var clearedTurns: [Turn] = []
    /// The turns that ran while those were cleared, by number.
    private var ranThroughClearing: Set<Int> = []
    /// Whether to offer the cleared turns back: until there is a finished
    /// turn that came after the clearing.
    public var canUndoClearingTurns: Bool {
        !clearedTurns.isEmpty && !turns.contains { !$0.isRunning && !ranThroughClearing.contains($0.id) }
    }

    /// Drops the finished turns, and keeps them to be brought back. Gives them.
    mutating func clearFinishedTurns() -> [Turn] {
        let finished = turns.filter { !$0.isRunning }
        guard !finished.isEmpty else { return [] }
        turns.removeAll { !$0.isRunning }
        clearedTurns = finished
        ranThroughClearing = Set(turns.map(\.id))
        return finished
    }

    /// Brings back the turns cleared last. Gives them.
    mutating func undoClearingTurns() -> [Turn] {
        let cleared = clearedTurns
        clearedTurns = []
        ranThroughClearing = []
        putBack(cleared, running: Set(subagents.map(\.id)))
        // One may have been removed while they were gone.
        for session in Set(cleared.map { $0.sessionID ?? "" }) { dropRemovedPullRequests(of: session) }
        return cleared
    }

    /// The pull requests the user cleared last, by session, to bring back. Not saved.
    var clearedPullRequests: [String: Set<String>] = [:]
    /// When the user last asked something. What is done since is still news.
    /// Not saved.
    public internal(set) var prompted: Date?

    /// Whether the user has cleared a pull request from a list. Only the
    /// lists leave it out: its session keeps it, and is found by it.
    public func hides(pullRequest url: String) -> Bool {
        sessionDetails.values.contains { $0.hiddenPullRequests.contains(url) }
    }

    /// What was cleared last and can be brought back: nothing once the user
    /// has asked for something new.
    public var clearedDone: (pullRequests: Set<String>, tickets: Set<AgentTicket.ID>) {
        var pulls: Set<String> = []
        for (session, urls) in clearedPullRequests {
            // Resuming the session brought its own back, and one may have been removed.
            pulls.formUnion(urls.intersection(sessionDetails[session]?.hiddenPullRequests ?? []).intersection(listedPullRequests(of: session)))
        }
        var tickets: Set<AgentTicket.ID> = []
        for (session, ids) in clearedTickets {
            guard let held = sessionTickets[session] else { continue }
            tickets.formUnion(ids.intersection(held.hidden).intersection(held.linked.map(\.id)))
        }
        return (pulls, tickets)
    }

    /// Takes what is done off the lists, in this session and those before a
    /// `/clear`, and keeps which they were. The titles are kept, as GitHub may
    /// no longer be asked for them.
    mutating func clearDone(pullRequests: Set<String>, tickets: Set<AgentTicket.ID>, titles: [String: String]) {
        guard !pullRequests.isEmpty || !tickets.isEmpty else { return }
        clearedPullRequests = [:]
        clearedTickets = [:]
        for (session, urls) in sessionPullRequests {
            var details = sessionDetails[session] ?? SessionDetails()
            let shown = pullRequests.intersection(urls).subtracting(details.hiddenPullRequests)
            guard !shown.isEmpty else { continue }
            clearedPullRequests[session] = shown
            details.hiddenPullRequests.formUnion(shown)
            for url in shown {
                if let title = titles[url], !title.isEmpty { details.pullRequestTitles[url] = title }
            }
            sessionDetails[session] = details
        }
        for (session, held) in sessionTickets {
            let shown = tickets.intersection(held.linked.map(\.id)).subtracting(held.hidden)
            guard !shown.isEmpty else { continue }
            clearedTickets[session] = shown
            sessionTickets[session]?.hidden.formUnion(shown)
        }
    }

    mutating func undoClearingDone() {
        for (session, urls) in clearedPullRequests { sessionDetails[session]?.hiddenPullRequests.subtract(urls) }
        for (session, ids) in clearedTickets { sessionTickets[session]?.hidden.subtract(ids) }
        clearedPullRequests = [:]
        clearedTickets = [:]
    }

    /// Takes a pull request off the current session, or off those before a
    /// `/clear` that show it: one that others have too stays theirs.
    mutating func remove(pullRequest url: String, earlier: Bool) {
        let current = sessionID ?? ""
        for session in sessionPullRequests.keys where (session != current) == earlier {
            guard listedPullRequests(of: session).contains(url),
                !earlier || sessionDetails[session]?.hiddenPullRequests.contains(url) != true
            else { continue }
            sessionDetails[session, default: .init()].removedPullRequests.insert(url)
            dropRemovedPullRequests(of: session)
        }
    }

    /// A session's turns no longer say they opened what is removed from it.
    private mutating func dropRemovedPullRequests(of session: String) {
        guard let removed = sessionDetails[session]?.removedPullRequests, !removed.isEmpty else { return }
        for index in turns.indices where (turns[index].sessionID ?? "") == session {
            guard let opened = turns[index].openedPullRequests else { continue }
            let left = opened.filter { !removed.contains($0) }
            if left != opened { turns[index].openedPullRequests = left.isEmpty ? nil : left }
        }
    }

    mutating func note(pullRequests urls: [String], opened: Bool) {
        for url in urls {
            let isNew = !pullRequests.contains(url)
            if isNew { pullRequests.append(url) }
            if isNew || opened, let sessionID { sessionDetails[sessionID, default: .init()].openedPullRequests[url] = opened }
        }
    }

    /// Keeps the pull requests a call opened with its turn: a subagent's own,
    /// which need not be the latest, else the one its prompt began.
    mutating func note(opened urls: [String], by event: AgentEvent) {
        guard !urls.isEmpty else { return }
        let owner = event.subagentID.flatMap { id in turns.lastIndex { $0.subagents.contains { $0.id == id } } }
            ?? event.promptID.flatMap { prompt in turns.lastIndex { $0.promptID == prompt } } ?? turns.indices.last
        guard let owner else { return }
        let known = turns[owner].openedPullRequests ?? []
        turns[owner].openedPullRequests = known + urls.filter { !known.contains($0) }
        dropRemovedPullRequests(of: turns[owner].sessionID ?? "")
    }

    /// The working trees whose branches are the current session's work: the
    /// ones it was in, wrote a file in with a tool, or committed in or pushed
    /// from. Fewer than its turns touched, as naming a tree in a command
    /// touches it, and the command may only read. Not saved: the pull
    /// requests found by them are.
    public var sessionRoots: [String] { rootsBySession[sessionID ?? ""] ?? [] }
    var rootsBySession: [String: [String]] = [:]

    mutating func end(turn end: Turn.End, message: String?, at date: Date) {
        guard let last = turns.indices.last, turns[last].ended == nil else { return }
        turns[last].ended = date
        turns[last].end = end
        turns[last].message = message
    }

    /// Its latest tool calls, the newest last.
    public var recentTools: [ToolCall] = []
    /// The subagents running now, without their tool calls. Each turn keeps
    /// its own, done or not, in `Turn.subagents`.
    public var subagents: [Subagent] = []
    /// The background work still running. A turn that ends with some is not
    /// waiting on the user: Claude goes on by itself when the work is done.
    public var tasks: [BackgroundTask] = []

    /// Its turn is over, and it waits on its background work, not on the user.
    public var isWaitingOnTasks: Bool { state == .done && !tasks.isEmpty }
    /// The permission requests that can still be answered from outside the pane.
    public var approvals: [Approval] = []
    /// What Claude asks the user to choose, while it waits for the answer in
    /// its pane. Not a permission: nothing to allow or deny.
    public var question: String?
    /// Its plan waits for the user's review in its pane: `question` says so.
    public var reviewsPlan = false
    private var toolCount = 0

    mutating func note(tool event: AgentEvent, at date: Date) {
        guard let name = event.toolName else { return }
        toolCount += 1
        let call = ToolCall(
            id: toolCount, name: name, detail: event.toolDetail, date: date, isSubagent: event.subagentID != nil,
            subagentID: event.subagentID)
        recentTools.append(call)
        if recentTools.count > Self.toolHistory { recentTools.removeFirst(recentTools.count - Self.toolHistory) }
        if let last = turns.indices.last, turns[last].isRunning {
            turns[last].tools.append(call)
            turns[last].toolCount += 1
            if turns[last].tools.count > Turn.toolHistory {
                turns[last].tools.removeFirst(turns[last].tools.count - Turn.toolHistory)
            }
        }
        // The subagent's turn need not be the one running now.
        changeSubagent(event.subagentID) { subagent in
            subagent.tools.append(call)
            subagent.toolCount += 1
            if subagent.tools.count > Subagent.toolHistory {
                subagent.tools.removeFirst(subagent.tools.count - Subagent.toolHistory)
            }
        }
    }

    /// Changes a subagent where its turn keeps it: the latest turn that has
    /// it, as one sent more work in a later turn is in both.
    private mutating func changeSubagent(_ id: String?, _ body: (inout Subagent) -> Void) {
        guard let id, let turn = turns.lastIndex(where: { $0.subagents.contains { $0.id == id } }),
            let index = turns[turn].subagents.firstIndex(where: { $0.id == id })
        else { return }
        body(&turns[turn].subagents[index])
    }

    /// A subagent by its id, from the latest turn that has it.
    public func subagent(_ id: String) -> Subagent? {
        turns.last { $0.subagents.contains { $0.id == id } }?.subagents.first { $0.id == id }
    }

    /// The transcript of the session a subagent was started in, which its
    /// own sits beside: a `/clear` since then began another.
    public func sessionTranscript(ofSubagent id: String) -> String? {
        let session = turns.last { $0.subagents.contains { $0.id == id } }?.sessionID
        return session.flatMap { transcripts[$0] } ?? transcriptPath
    }

    mutating func start(subagent event: AgentEvent, at date: Date) {
        guard let id = event.subagentID else { return }
        let subagent = Subagent(id: id, type: event.subagentType, started: date)
        if !subagents.contains(where: { $0.id == id }) { subagents.append(subagent) }
        // The turn whose prompt led to it. An event that names no prompt is
        // taken for the latest turn's; one whose turn is gone, for none's.
        let owner = event.promptID.map { prompt in turns.lastIndex { $0.promptID == prompt } } ?? turns.indices.last
        guard let owner else { return }
        if let known = turns[owner].subagents.firstIndex(where: { $0.id == id }) {
            // Sent more work after it was done.
            turns[owner].subagents[known].ended = nil
        } else {
            turns[owner].subagents.append(subagent)
        }
    }

    /// Claude's own helpers stop without ever having started: they are not
    /// the turn's, and nothing is kept of them.
    mutating func stop(subagent id: String?, at date: Date) {
        subagents.removeAll { $0.id == id }
        changeSubagent(id) { $0.ended = $0.ended ?? date }
    }

    /// Every subagent is over, whatever its hooks said: another session begins.
    mutating func endSubagents(at date: Date) {
        for turn in turns.indices {
            for index in turns[turn].subagents.indices where turns[turn].subagents[index].isRunning {
                turns[turn].subagents[index].ended = date
            }
        }
    }

    /// What Claude's file on a subagent says of it.
    mutating func note(_ file: SubagentFile, subagent id: String) {
        let sessionModel = model
        changeSubagent(id) { $0.note(file, sessionModel: sessionModel) }
        for index in subagents.indices where subagents[index].id == id {
            subagents[index].note(file, sessionModel: sessionModel)
        }
    }

    /// Marks a tool call as failed, in the recent calls, in its turn and in
    /// its subagent.
    mutating func fail(tool name: String?, subagentID: String?) {
        changeSubagent(subagentID) { subagent in
            guard let call = subagent.tools.lastIndex(where: { $0.name == name }) else { return }
            subagent.tools[call].failed = true
        }
        guard let index = recentTools.lastIndex(where: { $0.name == name && $0.subagentID == subagentID }) else { return }
        recentTools[index].failed = true
        let id = recentTools[index].id
        if let last = turns.indices.last, let call = turns[last].tools.lastIndex(where: { $0.id == id }) {
            turns[last].tools[call].failed = true
        }
    }

    /// Set when it comes to need the user (done, or blocked) and cleared when
    /// the user has looked at its pane or it is working again.
    public var needsAttention = false

    /// How it calls for the user: blocked for as long as it waits on an
    /// answer, seen or not; else unread while a finished turn is unseen.
    public var attention: Attention? {
        if state == .blocked { return .blocked }
        return needsAttention ? .unread : nil
    }

    public init(paneID: String, since: Date) {
        self.paneID = paneID
        self.since = since
    }

    /// The session's name, from its transcript (see `TranscriptUsage`).
    public var sessionName: String?

    /// The session's name, else the directory's, for a title.
    public var title: String {
        if let sessionName { return sessionName }
        guard let directory, !directory.isEmpty else { return "Claude" }
        return (directory as NSString).lastPathComponent
    }

    /// The tool and its detail on one line.
    public var toolLine: String? {
        guard let toolName else { return nil }
        guard let toolDetail else { return toolName }
        return "\(toolName): \(toolDetail)"
    }

    /// What a row shows under the agent's state, so it is never empty while
    /// there is anything to say.
    public enum Preview: Equatable, Sendable {
        /// At work: the call it makes, if any, and what the user asked.
        case working(tool: String?, prompt: String?)
        /// Its last message.
        case message(String)
        /// The user's last prompt, when it left no message.
        case prompt(String)
        /// Its latest tool calls, when there is neither.
        case tools(String)
        case nothing
    }

    /// How many of the latest tool calls a preview names.
    static let previewTools = 3

    public var preview: Preview {
        func text(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        let prompt = text(prompt)
        if state == .working || state == .blocked, toolLine != nil || prompt != nil {
            return .working(tool: toolLine, prompt: prompt)
        }
        if let message = text(lastMessage) { return .message(message) }
        if let prompt { return .prompt(prompt) }
        let tools = recentTools.filter { !$0.isSubagent }.suffix(Self.previewTools)
        if !tools.isEmpty { return .tools(tools.map(\.line).joined(separator: " · ")) }
        return .nothing
    }
}

/// Why an agent calls for the user, the more urgent last: a blocked agent
/// outranks a finished turn not yet looked at.
public enum Attention: Comparable, Sendable {
    case unread
    case blocked
}

/// Every pane's agent, kept up to date by the hook events.
public struct AgentRoster: Equatable, Sendable {
    public internal(set) var agents: [Agent] = []
    /// The context window each model was last seen with, by the model's
    /// name. A resumed session's start names neither; its transcript names
    /// the model, and this then gives the window.
    public var knownWindows: [String: Int] = [:]
    /// Every pane in the order the windows show them: workspaces, tabs left
    /// to right, then the panes of a split. The agents keep this order, so
    /// moving a tab moves its agent; one whose pane is not in it goes last.
    public var paneOrder: [String] = [] {
        didSet {
            guard paneOrder != oldValue else { return }
            let ranks = ranks()
            agents = agents.enumerated()
                .sorted { (ranks[$0.element.paneID] ?? Int.max, $0.offset) < (ranks[$1.element.paneID] ?? Int.max, $1.offset) }
                .map(\.element)
        }
    }

    private func ranks() -> [String: Int] {
        Dictionary(paneOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public init() {}

    public subscript(paneID: String) -> Agent? { agents.first { $0.paneID == paneID } }

    /// The panes whose agent needs the user and has not been looked at.
    public var needingAttention: Set<String> { Set(agents.filter(\.needsAttention).map(\.paneID)) }

    /// Every pane whose agent calls for the user, and why.
    public var attention: [String: Attention] {
        Dictionary(agents.compactMap { agent in agent.attention.map { (agent.paneID, $0) } }, uniquingKeysWith: max)
    }

    /// The agent `offset` places from a pane's in the list, around the ends.
    /// From a pane with no agent, forward lands on the first and back on the last.
    public func neighbor(of paneID: String?, offset: Int) -> Agent? {
        guard !agents.isEmpty, offset != 0 else { return nil }
        guard let index = agents.firstIndex(where: { $0.paneID == paneID }) else {
            return offset > 0 ? agents.first : agents.last
        }
        let count = agents.count
        let next = agents[((index + offset) % count + count) % count]
        return next.paneID == paneID ? nil : next
    }

    /// The next agent after a pane's that needs the user: one calling for
    /// them, or failing that one blocked on an answer. Never the pane's own.
    public func nextWaiting(after paneID: String?) -> Agent? {
        let start = agents.firstIndex { $0.paneID == paneID }.map { $0 + 1 } ?? 0
        let others = (agents[start...] + agents[..<start]).filter { $0.paneID != paneID }
        return others.first(where: \.needsAttention) ?? others.first { $0.state == .blocked }
    }

    /// What a pane's transcript says of its session: the model, and how
    /// full the context is.
    public mutating func note(_ usage: TranscriptUsage, paneID: String) {
        guard let index = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        if let model = usage.model { agents[index].model = ModelName.display(model) }
        if let name = usage.sessionName {
            agents[index].sessionName = name
            if let session = agents[index].sessionID { agents[index].sessionDetails[session, default: .init()].name = name }
        }
        guard usage.tokens > 0 else { return }
        let window = agents[index].contextWindow ?? agents[index].model.flatMap { knownWindows[$0] }
        agents[index].contextPercent = usage.percent(ofWindow: window)
        agents[index].contextTokens = usage.tokens
    }

    /// What fills a pane's context, from its transcript.
    public mutating func note(context: ContextBreakdown?, paneID: String) {
        guard let index = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[index].context = context
    }

    /// How many times a pane's session was compacted, as its transcript says.
    public mutating func note(compactions: Int, paneID: String) {
        guard let index = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[index].compactions = compactions
    }

    /// What Claude's file on a subagent of a pane's session says of it.
    public mutating func note(_ file: SubagentFile, subagent id: String, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].note(file, subagent: id)
    }

    /// The session has worked on the branches of these pull requests.
    public mutating func note(pullRequests urls: [String], paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].note(pullRequests: urls, opened: false)
    }

    /// The user has cleared pull requests and tickets that are done; titles
    /// are those known now, by URL.
    public mutating func clearDone(
        pullRequests: Set<String>, tickets: Set<AgentTicket.ID>, titles: [String: String] = [:], paneID: String
    ) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].clearDone(pullRequests: pullRequests, tickets: tickets, titles: titles)
    }

    /// The user takes that back.
    public mutating func undoClearingDone(paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].undoClearingDone()
    }

    /// The user says a pull request is not the session's, or not that of the
    /// sessions before a `/clear`.
    public mutating func remove(pullRequest url: String, earlier: Bool, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].remove(pullRequest: url, earlier: earlier)
    }

    /// GitHub has these pull requests at other URLs now, by their old ones,
    /// as when their repository was moved: the new take the old ones' place
    /// in every session, those before a `/clear` too.
    public mutating func follow(movedPullRequests moves: [String: String]) {
        guard !moves.isEmpty else { return }
        for agent in agents.indices {
            for turn in agents[agent].turns.indices { agents[agent].turns[turn].follow(movedPullRequests: moves) }
            for turn in agents[agent].clearedTurns.indices {
                agents[agent].clearedTurns[turn].follow(movedPullRequests: moves)
            }
            for (session, urls) in agents[agent].clearedPullRequests {
                agents[agent].clearedPullRequests[session] = Set(urls.map { moves[$0] ?? $0 })
            }
            for (session, listed) in agents[agent].sessionPullRequests {
                var urls = listed
                let was = agents[agent].sessionDetails[session] ?? Agent.SessionDetails()
                var details = was
                PullRequest.follow(
                    moves, in: &urls, titles: &details.pullRequestTitles, opened: &details.openedPullRequests,
                    hidden: &details.hiddenPullRequests, removed: &details.removedPullRequests)
                agents[agent].sessionPullRequests[session] = urls
                if details != was { agents[agent].sessionDetails[session] = details }
            }
        }
    }

    /// The branches the current session has worked on, and what its pull
    /// requests are called.
    public mutating func note(branches: [String], pullRequestTitles: [String: String], paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }), let session = agents[agent].sessionID else { return }
        var details = agents[agent].sessionDetails[session] ?? Agent.SessionDetails()
        details.branches += branches.filter { !details.branches.contains($0) }
        details.pullRequestTitles.merge(pullRequestTitles) { $1 }
        if details != Agent.SessionDetails() { agents[agent].sessionDetails[session] = details }
    }

    /// Changes a turn, also one just cleared: what git says of it can come
    /// after, and is there when the turn is brought back. Says whether there
    /// is such a turn.
    private mutating func change(turn: Int, of agent: Int, _ body: (inout Agent.Turn) -> Void) -> Bool {
        if let index = agents[agent].turns.firstIndex(where: { $0.id == turn }) {
            body(&agents[agent].turns[index])
        } else if let index = agents[agent].clearedTurns.firstIndex(where: { $0.id == turn }) {
            body(&agents[agent].clearedTurns[index])
        } else {
            return false
        }
        return true
    }

    /// The turn has been seen working in a working tree.
    public mutating func touch(root: String, turn: Int, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }),
            change(turn: turn, of: agent, { $0.touched.insert(root) })
        else { return }
        agents[agent].roots.removeAll { $0 == root }
        agents[agent].roots.append(root)
        if agents[agent].roots.count > Agent.rootHistory {
            agents[agent].roots.removeFirst(agents[agent].roots.count - Agent.rootHistory)
        }
    }

    /// The turn's session has made a working tree's branch its work.
    public mutating func work(in root: String, turn: Int, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }),
            let session = agents[agent].turns.first(where: { $0.id == turn }).map({ $0.sessionID ?? "" }),
            agents[agent].rootsBySession[session]?.contains(root) != true
        else { return }
        agents[agent].rootsBySession[session, default: []].append(root)
    }

    /// A session has worked in a linked working tree: its latest now, unless
    /// `isLatest` is false and it is known already.
    public mutating func note(worktree: String, isLatest: Bool = true, session: String?, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        let known = agents[agent].sessionDetails[session ?? ""]?.worktrees ?? []
        guard isLatest ? known.last != worktree : !known.contains(worktree) else { return }
        agents[agent].sessionDetails[session ?? "", default: .init()].worktrees =
            Agent.SessionDetails.worktrees(saved: known, found: [worktree])
    }

    /// A working tree as it stood when a turn began, or when the turn came
    /// to it. Nothing changes when the turn already has it.
    public mutating func note(root: String, before: String, turn: Int, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        _ = change(turn: turn, of: agent) { turn in
            guard !turn.snapshots.contains(where: { $0.root == root }) else { return }
            turn.snapshots.append(Agent.Turn.Part(root: root, before: before))
        }
    }

    /// Puts back the turns saved for a session, older ones first, leaving
    /// any the agent already has. A turn whose number is taken gets a new one.
    public mutating func restore(_ archive: TurnArchive, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[agent].restore(archive)
    }

    /// The user has looked a turn over, or takes that back.
    public mutating func mark(turn: Int, reviewed: Bool, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }),
            let index = agents[agent].turns.firstIndex(where: { $0.id == turn })
        else { return }
        agents[agent].turns[index].reviewed = reviewed
    }

    /// The user's comments on a turn's lines, as they are now.
    public mutating func set(comments: [ReviewComment], turn: Int, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }),
            let index = agents[agent].turns.firstIndex(where: { $0.id == turn })
        else { return }
        agents[agent].turns[index].comments = comments.isEmpty ? nil : comments
    }

    /// The user has looked over every turn of an agent's that waits for review.
    public mutating func markAllReviewed(paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        for index in agents[agent].turns.indices where agents[agent].turns[index].needsReview {
            agents[agent].turns[index].reviewed = true
        }
    }

    /// Drops a turn the user no longer wants. A running turn stays: the
    /// hooks are still writing to it. Gives the turn removed, if any.
    @discardableResult
    public mutating func remove(turn: Int, paneID: String) -> Agent.Turn? {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }),
            let index = agents[agent].turns.firstIndex(where: { $0.id == turn }),
            !agents[agent].turns[index].isRunning
        else { return nil }
        return agents[agent].turns.remove(at: index)
    }

    /// How many finished turns the agent in `paneID` has, or every agent
    /// when it is nil.
    public func finishedTurnCount(paneID: String? = nil) -> Int {
        agents.filter { paneID == nil || $0.paneID == paneID }
            .reduce(0) { $0 + $1.turns.count { !$0.isRunning } }
    }

    /// Drops every finished turn of the agent in `paneID`, or of every
    /// agent when it is nil. Running turns stay, as for one turn. Gives
    /// the turns removed with the pane each was in.
    @discardableResult
    public mutating func removeFinishedTurns(paneID: String? = nil) -> [(paneID: String, turn: Agent.Turn)] {
        var removed: [(paneID: String, turn: Agent.Turn)] = []
        for agent in agents.indices where paneID == nil || agents[agent].paneID == paneID {
            let pane = agents[agent].paneID
            removed += agents[agent].clearFinishedTurns().map { (pane, $0) }
        }
        return removed
    }

    /// Brings back the finished turns cleared last from the agent in
    /// `paneID`. Gives them.
    @discardableResult
    public mutating func undoClearingTurns(paneID: String) -> [Agent.Turn] {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return [] }
        return agents[agent].undoClearingTurns()
    }

    /// The files of a turn's repository the user has reverted, as they are now.
    public mutating func set(reverted: [String], root: String, turn: Int, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }),
            let index = agents[agent].turns.firstIndex(where: { $0.id == turn }),
            let part = agents[agent].turns[index].snapshots.firstIndex(where: { $0.root == root })
        else { return }
        agents[agent].turns[index].snapshots[part].reverted = reverted.isEmpty ? nil : reverted
    }

    /// The app has looked for the repositories a turn began in.
    public mutating func noteLooked(turn: Int, worktrees: Set<String> = [], paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }),
            let index = agents[agent].turns.firstIndex(where: { $0.id == turn })
        else { return }
        agents[agent].turns[index].looked = true
        agents[agent].turns[index].worktrees = worktrees
    }

    /// The working tree of one of a turn's repositories as the turn has left
    /// it so far, and the files it changed there.
    public mutating func note(after: String, files: [GitSnapshot.File], root: String, turn: Int, paneID: String) {
        guard let agent = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        _ = change(turn: turn, of: agent) { turn in
            guard let part = turn.snapshots.firstIndex(where: { $0.root == root }) else { return }
            turn.snapshots[part].after = after
            turn.snapshots[part].files = files
        }
    }

    /// Every request that still waits for an answer, by its id.
    public var approvals: Set<String> { Set(agents.flatMap { $0.approvals.map(\.id) }) }

    /// The user answered a request from outside the pane. With none left the
    /// agent is at work again, until its hooks say otherwise.
    public mutating func resolve(approval id: String, at date: Date = Date()) {
        guard let index = agents.firstIndex(where: { $0.approvals.contains { $0.id == id } }) else { return }
        agents[index].approvals.removeAll { $0.id == id }
        guard agents[index].approvals.isEmpty, agents[index].question == nil, agents[index].state == .blocked else { return }
        agents[index].state = .working
        agents[index].since = date
        agents[index].needsAttention = false
    }

    /// The user has looked at a pane: its agent no longer calls for them.
    public mutating func markSeen(paneID: String) {
        guard let index = agents.firstIndex(where: { $0.paneID == paneID }) else { return }
        agents[index].needsAttention = false
    }

    /// Drops a pane's agent: the pane closed, or its shell is back at a prompt.
    public mutating func remove(paneID: String) {
        agents.removeAll { $0.paneID == paneID }
    }

    public mutating func apply(_ event: AgentEvent, at date: Date = Date()) {
        if event.name == "SessionEnd" {
            // `/clear` ends one session and starts the next; the agent stays.
            if event.reason != "clear" {
                remove(paneID: event.paneID)
            } else if let index = agents.firstIndex(where: { $0.paneID == event.paneID }) {
                agents[index].tasks = []
                // The next session starts with an empty context, and its own
                // transcript, which its start names.
                agents[index].contextPercent = 0
                agents[index].contextTokens = 0
                agents[index].context = nil
                agents[index].compactions = 0
                agents[index].transcriptPath = nil
            }
            return
        }
        let index: Int
        if let known = agents.firstIndex(where: { $0.paneID == event.paneID }) {
            index = known
        } else {
            let ranks = ranks()
            let rank = ranks[event.paneID] ?? Int.max
            index = agents.firstIndex { (ranks[$0.paneID] ?? Int.max) > rank } ?? agents.count
            agents.insert(Agent(paneID: event.paneID, since: date), at: index)
        }
        var agent = agents[index]
        defer { agents[index] = agent }

        let worktrees = agent.worktrees
        agent.sessionID = event.sessionID ?? agent.sessionID
        agent.directory = event.directory ?? agent.directory
        agent.permissionMode = event.permissionMode ?? agent.permissionMode
        agent.model = event.model ?? agent.model
        agent.contextPercent = event.contextPercent ?? agent.contextPercent
        agent.transcriptPath = event.transcriptPath ?? agent.transcriptPath
        if let session = event.sessionID, let transcript = event.transcriptPath { agent.transcripts[session] = transcript }
        agent.contextWindow = event.contextWindow ?? agent.contextWindow
        if let model = event.model, let window = event.contextWindow { knownWindows[model] = window }
        let window = agent.contextWindow ?? agent.model.flatMap { knownWindows[$0] }
        if let tokens = event.contextTokens {
            agent.contextTokens = tokens
            if event.contextPercent == nil {
                agent.contextPercent = TranscriptUsage(model: nil, tokens: tokens).percent(ofWindow: window)
            }
        } else if let percent = event.contextPercent, let window, window > 0 {
            // The status line gives the share; the window makes it a count.
            agent.contextTokens = Int((percent / 100 * Double(window)).rounded())
        }

        func enter(_ state: Agent.State) {
            if agent.state != state {
                agent.state = state
                agent.since = date
                // A turn that left work running is not done with the user's part.
                agent.needsAttention = (state == .done && agent.tasks.isEmpty) || state == .blocked
            }
        }

        switch event.name {
        case "SessionStart":
            if event.reason == "clear" || event.reason == "startup" {
                agent.lastMessage = nil
                agent.contextPercent = event.contextPercent
                agent.prompt = nil
                agent.recentTools = []
                agent.sessionName = nil
            }
            if event.reason == "clear" {
                agent.pullRequests = []
                // Often cleared partway through a task: it is still at work there.
                if !worktrees.isEmpty, agent.worktrees.isEmpty {
                    agent.sessionDetails[agent.sessionID ?? "", default: .init()].worktrees = worktrees
                }
            }
            // The user is back at it: the next `/clear` lists its own again.
            if event.reason == "resume", let session = agent.sessionID {
                agent.sessionDetails[session]?.hiddenPullRequests = []
                agent.sessionTickets[session]?.hidden = []
            }
            if ["startup", "clear", "resume"].contains(event.reason) {
                agent.sessionStarted = date
                agent.compactions = 0
            }
            // A new Claude process starts the list over; a `/clear` keeps it.
            if event.reason == "startup" {
                agent.turns = []
                agent.clearedTurns = []
                agent.clearedPullRequests = [:]
                agent.sessionPullRequests = [:]
                agent.sessionTickets = [:]
                agent.clearedTickets = [:]
                agent.sessionDetails = [:]
                agent.rootsBySession = [:]
                agent.roots = []
            }
            // A compaction can come in the middle of a turn; any other start
            // means the last turn is over.
            if event.reason != "compact" {
                agent.end(turn: .interrupted, message: nil, at: date)
                agent.endSubagents(at: date)
            }
            agent.subagents = []
            agent.approvals = []
            agent.question = nil
            agent.reviewsPlan = false
            agent.toolName = nil
            agent.toolDetail = nil
            enter(.idle)
        case "UserPromptSubmit":
            let notifications = Agent.TaskNotification.all(in: event.prompt ?? "")
            if let news = PullRequestNews.lines(in: event.prompt ?? "") {
                // We woke it: the user asked nothing.
                agent.begin(turn: news.joined(separator: "\n"), promptID: event.promptID, at: date)
            } else if notifications.isEmpty {
                // The user has moved on: Undo is for right after.
                agent.prompted = date
                agent.clearedPullRequests = [:]
                agent.clearedTickets = [:]
                agent.prompt = event.prompt ?? agent.prompt
                agent.begin(turn: event.prompt ?? "", promptID: event.promptID, at: date)
            } else {
                // Background work ended and Claude takes a turn over it: the
                // user asked nothing.
                let ended = Set(notifications.map(\.taskID))
                agent.tasks.removeAll { ended.contains($0.id) }
                let label = notifications.map { $0.summary ?? "Background task \($0.status ?? "ended")" }
                agent.begin(turn: label.joined(separator: "\n"), promptID: event.promptID, at: date)
            }
            agent.denied = nil
            agent.approvals = []
            agent.question = nil
            agent.reviewsPlan = false
            agent.toolName = nil
            agent.toolDetail = nil
            enter(.working)
        case "SubagentStart":
            agent.start(subagent: event, at: date)
        case "SubagentStop":
            agent.stop(subagent: event.subagentID, at: date)
            if let tasks = event.backgroundTasks { agent.tasks = tasks }
        case "PreToolUse":
            agent.note(tool: event, at: date)
            // A subagent's tools do not replace what the session is doing.
            if event.subagentID == nil {
                agent.toolName = event.toolName
                agent.toolDetail = event.toolDetail
            }
            enter(.working)
        case "PostToolUse", "PostToolUseFailure":
            if event.name == "PostToolUseFailure" {
                agent.fail(tool: event.toolName, subagentID: event.subagentID)
            }
            // One a subagent opened is the session's as well.
            agent.note(pullRequests: event.pullRequestURLs, opened: true)
            agent.note(opened: event.pullRequestURLs, by: event)
            if event.subagentID == nil {
                agent.toolName = nil
                agent.toolDetail = nil
                // A subagent's own background work is its own to wait on.
                if let task = event.startedTask, !agent.tasks.contains(where: { $0.id == task.id }) {
                    agent.tasks.append(task)
                }
            }
            if event.toolName == Agent.questionTool || event.toolName == Agent.planTool {
                agent.question = nil
                agent.reviewsPlan = false
            }
            // The call ran, so its request was answered in the pane.
            if let asked = agent.approvals.firstIndex(where: {
                $0.toolName == event.toolName && $0.toolDetail == event.toolDetail
            }) {
                agent.approvals.remove(at: asked)
            }
            // Another call may still wait for its answer.
            enter(agent.approvals.isEmpty && agent.question == nil ? .working : .blocked)
        case "PermissionRequest":
            agent.toolName = event.toolName
            agent.toolDetail = event.toolDetail
            if event.toolName == Agent.questionTool {
                agent.question = event.toolDetail ?? "Claude has a question."
            } else if event.toolName == Agent.planTool {
                agent.question = "Review the plan in the pane."
                agent.reviewsPlan = true
            } else if let id = event.requestID, let name = event.toolName {
                agent.approvals.append(Agent.Approval(id: id, toolName: name, toolDetail: event.toolDetail))
            }
            enter(.blocked)
        case "PermissionDenied":
            agent.denied = [event.toolName, event.toolDetail].compactMap { $0 }.joined(separator: ": ")
        case "Notification":
            switch event.notificationType {
            case "permission_prompt": enter(.blocked)
            // It comes a minute after a turn ends, even one that left
            // background work running: that work is still not the user's turn.
            // It also comes for a session that ran no turn, such as one just
            // started or cleared: nothing finished there, so it stays idle.
            case "idle_prompt": if agent.state == .working, agent.tasks.isEmpty { enter(.done) }
            default: break
            }
        case "Stop", "StopFailure", "Interrupt":
            // A subagent stopping is not the session stopping.
            guard event.subagentID == nil else { break }
            // `Stop` says what still runs; `Interrupt` says nothing, and Esc
            // does not stop background work.
            if event.name == "Stop" { agent.tasks = event.backgroundTasks ?? [] }
            agent.approvals = []
            agent.question = nil
            agent.reviewsPlan = false
            agent.toolName = nil
            agent.toolDetail = nil
            agent.lastMessage = event.lastMessage ?? agent.lastMessage
            agent.end(
                turn: event.name == "Stop" ? .finished : event.name == "Interrupt" ? .interrupted : .failed,
                message: event.lastMessage, at: date)
            enter(.done)
        default:
            break
        }
    }
}
