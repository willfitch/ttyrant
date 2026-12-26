import Foundation
import GitHubAPI

/// What a pull request is looked up by.
public enum PullRequestPlace: Hashable, Sendable {
    /// Its URL: no working tree is needed, so one gone since is still found.
    case url(String)
    case branch(PullRequestBranch)

    /// A branch's. Nil when it is not certain which repository and branch on
    /// GitHub are meant. Runs git, blocking.
    public init?(branch: String, in directory: String) {
        guard let place = PullRequestBranch(branch, in: directory) else { return nil }
        self = .branch(place)
    }
}

/// Asks GitHub about many pull requests at once.
struct PullRequestLookup {
    typealias Outcome = Result<PullRequest?, GitHubError>

    var client: GitHubClient

    /// How the pull request at each place stands. Nil when there is none, or
    /// none for the user to see. One query for them all; another for those
    /// the branches turn out to have, and more for checks that did not fit.
    /// Throws a `GitHubError` when GitHub said nothing at all.
    func look(at places: [PullRequestPlace]) async throws -> [PullRequestPlace: Outcome] {
        var outcomes: [PullRequestPlace: Outcome] = [:]
        var asked: [(place: PullRequestPlace, owner: String, part: GitHubClient.Part)] = []
        for place in places {
            if let part = part(for: place) { asked.append((place, part.owner, part.part)) } else { outcomes[place] = .success(nil) }
        }
        let answers: [Result<Answer, GitHubError>]
        do {
            answers = try await client.batch(asked.map(\.part), fragments: Found.fragment)
        } catch GitHubError.refused {
            // One organization's refusal of the whole query is not the others'.
            // It is thrown only for several owners, so this ends with each by itself.
            for (_, asked) in Dictionary(grouping: asked, by: { $0.owner.lowercased() }) {
                outcomes.merge(try await look(at: asked.map(\.place))) { $1 }
            }
            return outcomes
        }

        /// The branches of each pull request still to be asked about, by its URL.
        var later: [String: [PullRequestPlace]] = [:]
        for (asked, answer) in zip(asked, answers) {
            switch answer {
            case .failure(.notFound): outcomes[asked.place] = .success(nil)
            case .failure(let error): outcomes[asked.place] = .failure(error.from(asked.owner))
            case .success(let answer):
                if case .branch(let branch) = asked.place, case .branch(let name, let owner) = branch.head {
                    if let url = answer.pick(name, of: owner)?.url {
                        later[url, default: []].append(asked.place)
                    } else {
                        outcomes[asked.place] = .success(nil)
                    }
                } else {
                    outcomes[asked.place] = await pull(answer.pullRequest)
                }
            }
        }
        // Those asked about by their URLs too are known by now.
        for (url, branches) in later {
            guard let known = outcomes[.url(url)] else { continue }
            for branch in branches { outcomes[branch] = known }
            later[url] = nil
        }
        guard !later.isEmpty else { return outcomes }
        let found = try await look(at: later.keys.sorted().map { .url($0) })
        for (url, branches) in later {
            for branch in branches { outcomes[branch] = found[.url(url)] }
        }
        return outcomes
    }

    /// With the checks that did not fit in the answer.
    private func pull(_ found: Found?) async -> Outcome {
        do {
            return .success(try await found?.pull(with: client))
        } catch {
            return .failure(error as? GitHubError ?? .unreachable)
        }
    }

    private func part(for place: PullRequestPlace) -> (owner: String, part: GitHubClient.Part)? {
        let repository: GitHubRepository, number: Int
        switch place {
        case .url(let url):
            guard let match = url.wholeMatch(of: /https:\/\/github\.com\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)\/pull\/([0-9]+)/),
                let named = Int(match.3)
            else { return nil }
            (repository, number) = (GitHubRepository(owner: String(match.1), name: String(match.2)), named)
        case .branch(let branch):
            repository = branch.base
            switch branch.head {
            case .number(let named): number = named
            case .branch(let name, _):
                // Only which there are: with their checks, each would cost as much as thirty.
                return (repository.owner, .init(
                    """
                    repository(owner: $owner, name: $name) {
                      defaultBranchRef { name }
                      pullRequests(headRefName: $branch, first: 30, orderBy: { field: CREATED_AT, direction: DESC }) {
                        nodes { url state isCrossRepository headRepositoryOwner { login } }
                      }
                    }
                    """, ["owner": repository.owner, "name": repository.name, "branch": name]))
            }
        }
        return (repository.owner, .init(
            "repository(owner: $owner, name: $name) { pullRequest(number: $number) { ...Pull } }",
            ["owner": repository.owner, "name": repository.name], numbers: ["number": number]))
    }

    /// A repository, with what was asked of it.
    private struct Answer: Decodable {
        struct Name: Decodable { var name: String }
        var pullRequest: Found?
        var defaultBranchRef: Name?
        var pullRequests: Nodes<Candidate>?

        /// As `gh` picks it: an open one before the others, then the newest.
        func pick(_ branch: String, of owner: String?) -> Candidate? {
            // The default branch has no pull request of its own. `gh` still
            // gives an open one, which for a branch that only follows the
            // default one would be somebody else's.
            if owner == nil, defaultBranchRef?.name == branch { return nil }
            // Forks have branches of the same name.
            let own = (pullRequests?.all ?? []).filter { $0.isFrom(owner) }
            return own.first { $0.state == PullRequest.State.open.rawValue } ?? own.first
        }
    }
}

extension GitHubError {
    /// A refusal names the owner of what was asked for, where GitHub did not.
    fileprivate func from(_ owner: String) -> GitHubError {
        if case .refused(let refusal) = self { .refused(refusal.from(owner)) } else { self }
    }
}

/// One of a branch's pull requests, with what it is picked by.
private struct Candidate: Decodable {
    struct Owner: Decodable { var login: String }
    var url: String
    var state: String
    var isCrossRepository: Bool
    /// Nil when the fork is gone.
    var headRepositoryOwner: Owner?

    func isFrom(_ owner: String?) -> Bool {
        guard let owner else { return !isCrossRepository }
        return isCrossRepository && headRepositoryOwner?.login.caseInsensitiveCompare(owner) == .orderedSame
    }
}

/// A list in GitHub's answer. What it holds back is null.
private struct Nodes<Element: Decodable>: Decodable {
    struct Page: Decodable {
        var hasNextPage: Bool
        var endCursor: String?
    }
    var nodes: [Element?]?
    var pageInfo: Page?

    var all: [Element] { (nodes ?? []).compactMap(\.self) }
}

/// A pull request as GitHub's API gives it.
private struct Found: Decodable {
    struct Entry: Decodable {
        struct Commit: Decodable {
            struct Rollup: Decodable { var state: String }
            var statusCheckRollup: Rollup?
        }
        var position: Int?
        var state: String?
        var headCommit: Commit?
    }
    struct Removal: Decodable {
        var id: String?
        var reason: String?
    }

    var id: String
    var number: Int
    var title: String
    var url: String
    var state: String
    var closedAt: String?
    var isDraft: Bool
    var headRefOid: String?
    var reviewDecision: String?
    var isInMergeQueue: Bool
    var mergeQueueEntry: Entry?
    var timelineItems: Nodes<Removal>?
    var commits: Nodes<LastCommit>?

    static let fragment = """
        fragment Pull on PullRequest {
        id number title url state closedAt isDraft headRefOid reviewDecision
        isInMergeQueue mergeQueueEntry { position state headCommit { statusCheckRollup { state } } }
        timelineItems(last: 1, itemTypes: [REMOVED_FROM_MERGE_QUEUE_EVENT]) {
          nodes { ... on RemovedFromMergeQueueEvent { id reason } }
        }
        \(LastCommit.fields(after: nil))
        }
        """

    /// Asks for the checks that did not fit in the answer too.
    func pull(with client: GitHubClient) async throws -> PullRequest? {
        guard let state = PullRequest.State(rawValue: state) else { return nil }
        var pull = PullRequest(number: number, title: title, url: url, state: state)
        pull.isDraft = isDraft
        pull.commit = headRefOid
        pull.review = reviewDecision
        // GitHub gives one that is merged this time too.
        pull.ended = closedAt.flatMap { try? Date.ISO8601FormatStyle().parse($0) }
        pull.checks = PullRequest.checks(try await checks(with: client))
        // A draft cannot be in a queue.
        guard state == .open, !isDraft else { return pull }
        if isInMergeQueue {
            pull.queue = .init(
                position: mergeQueueEntry?.position, isUnmergeable: mergeQueueEntry?.state == "UNMERGEABLE",
                checks: mergeQueueEntry?.headCommit?.statusCheckRollup.map { rollup in
                    switch rollup.state {
                    case "SUCCESS": .passing
                    case "FAILURE", "ERROR": .failing
                    default: .running
                    }
                })
        }
        // Being merged counts as a removal to GitHub, and not here.
        if let last = timelineItems?.all.last, last.reason?.lowercased() != "merged" { pull.queueRemoval = last.id }
        return pull
    }

    private func checks(with client: GitHubClient) async throws -> [PullRequest.CheckRun] {
        struct Answer: Decodable {
            struct Node: Decodable { var commits: Nodes<LastCommit>? }
            var node: Node?
        }
        var checks = commits?.all.first?.checks
        var runs = checks?.all.map(\.run) ?? []
        while let page = checks?.pageInfo, page.hasNextPage, let cursor = page.endCursor {
            let answer: Answer = try await client.query(
                "query($id: ID!, $after: String!) { node(id: $id) { ... on PullRequest { \(LastCommit.fields(after: "$after")) } } }",
                ["id": id, "after": cursor])
            checks = answer.node?.commits?.all.first?.checks
            runs += checks?.all.map(\.run) ?? []
        }
        return runs
    }
}

/// The last commit of a pull request, for its checks.
private struct LastCommit: Decodable {
    struct Commit: Decodable {
        struct Rollup: Decodable { var contexts: Nodes<Check> }
        var statusCheckRollup: Rollup?
    }
    var commit: Commit

    var checks: Nodes<Check>? { commit.statusCheckRollup?.contexts }

    static func fields(after cursor: String?) -> String {
        """
        commits(last: 1) { nodes { commit { statusCheckRollup {
          contexts(first: 100\(cursor.map { ", after: \($0)" } ?? "")) {
            nodes {
              ... on CheckRun { name conclusion startedAt checkSuite { workflowRun { workflow { name } } } }
              ... on StatusContext { context state }
            }
            pageInfo { hasNextPage endCursor }
          }
        } } } }
        """
    }
}

/// A check run, or a commit status, which has a context for a name.
private struct Check: Decodable {
    struct Suite: Decodable {
        struct Run: Decodable {
            struct Workflow: Decodable { var name: String }
            var workflow: Workflow?
        }
        var workflowRun: Run?
    }
    var name: String?
    var conclusion: String?
    var startedAt: String?
    var checkSuite: Suite?
    var context: String?
    var state: String?

    var run: PullRequest.CheckRun {
        .init(
            workflow: checkSuite?.workflowRun?.workflow?.name ?? "", name: name ?? context ?? "", started: startedAt,
            outcome: conclusion ?? state)
    }
}
