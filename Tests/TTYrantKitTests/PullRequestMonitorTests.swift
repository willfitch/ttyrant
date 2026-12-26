import FakeGitHubAPI
import Foundation
import os
import Testing
@testable import GitHubAPI
@testable import TTYrantKit

/// When GitHub is asked, about what, and when it is left alone.
@MainActor
@Suite(.timeLimit(.minutes(5))) final class PullRequestMonitorTests {
    private var answers: [PullRequestPlace: PullRequestMonitor.Answer] = [:]
    /// All that was told of the first pull request, in order.
    private var history: [PullRequestMonitor.Answer] = []
    /// The fields of the pull requests, by number, that are not the usual ones.
    private let fields = OSAllocatedUnfairLock<[String: [String: String]]>(initialState: [:])
    private let trouble = OSAllocatedUnfairLock<FakeGitHub.Reply?>(initialState: nil)
    /// How many of the next queries are over the rate limit.
    private let limits = OSAllocatedUnfairLock(initialState: 0)
    private let budget = GitHubBudget()

    private lazy var gitHub = FakeGitHub { [fields, trouble, limits] request in
        let isLimited = limits.withLock { left in
            guard left > 0 else { return false }
            left -= 1
            return true
        }
        if isLimited { return .init(status: 403, headers: ["Retry-After": "1"], body: "{}") }
        return trouble.withLock { $0 } ?? FakeGitHub.batch(request) { variables in
            if variables["owner"] == "closed" { return "null" }
            let number = variables["number"] ?? "7"
            let pull = FakeGitHub.pull(Int(number) ?? 0, with: fields.withLock { $0[number] } ?? [:])
            return variables["branch"] == nil ? "{\"pullRequest\":\(pull)}" : "{\"pullRequests\":{\"nodes\":[\(pull)]}}"
        }
    }

    private func place(_ number: Int) -> PullRequestPlace { .url("https://github.com/o/r/pull/\(number)") }

    /// One that asks by itself only as often as a test says.
    private func monitor(_ change: (inout PullRequestMonitor.Pace) -> Void = { _ in }) -> PullRequestMonitor {
        var pace = PullRequestMonitor.Pace()
        (pace.active, pace.settled, pace.background, pace.rare, pace.retry) = (600, 600, 600, 600, 600)
        change(&pace)
        return PullRequestMonitor(client: gitHub.client(budget: budget), pace: pace) { [weak self] in
            guard let self else { return }
            answers.merge($0) { $1 }
            if let first = $0[place(1)] { history.append(first) }
        }
    }

    /// Long, as CI's machines stand still for many seconds now and then.
    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<6000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }

    /// The numbers each query asked about.
    private var asked: [[String]] { gitHub.requests.map { $0.parts.map { $0["number"] ?? $0["branch"] ?? "" }.sorted() } }

    @Test func allThatAreDueGoInOneQueryOfALimitedSize() async throws {
        let monitor = monitor()
        monitor.track(Set((1...5).map(place)))
        try await wait { answers.count == 5 }
        #expect(asked == [["1", "2", "3", "4", "5"]])

        monitor.track(Set((1...50).map(place)))
        try await wait { answers.count == 50 }
        #expect(asked.map(\.count) == [5, 20, 20, 5])
    }

    @Test func aBranchsPullRequestIsAskedAboutWithTheRest() async throws {
        let monitor = monitor()
        let branch = PullRequestPlace.branch(.init(base: .init(owner: "o", name: "r"), head: .branch("feature", owner: nil)))
        monitor.track([branch, place(3)])
        try await wait { answers.count == 2 }
        #expect(answers[branch]?.pull?.number == 7)
        #expect(asked == [["3", "feature"], ["7"]])
        // Known by its URL too, it takes no second query.
        let other = self.monitor()
        other.track([branch, place(7)])
        try await wait { answers[place(7)] != nil }
        #expect(asked.dropFirst(2) == [["7", "feature"]])
    }

    /// GitHub takes no query with something in it that it does not use.
    @Test func aBranchIsAskedAboutByItself() async throws {
        let monitor = monitor()
        let branch = PullRequestPlace.branch(.init(base: .init(owner: "o", name: "r"), head: .branch("feature", owner: nil)))
        monitor.track([branch])
        try await wait { answers[branch] != nil }
        #expect(answers[branch]?.error == nil)
        #expect(answers[branch]?.pull?.number == 7)
        #expect(asked == [["feature"], ["7"]])
    }

    /// What comes while GitHub is answering waits for its turn, and does not
    /// end the question that is under way.
    @Test func whatComesMeanwhileCancelsNoQuestion() async throws {
        let tell = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let gitHub = FakeGitHub { request in
            tell.withLock { $0 }?()
            // Time for it to be taken in. With too little, this finds no fault; it never finds one that is not there.
            Thread.sleep(forTimeInterval: 0.2)
            return FakeGitHub.batch(request) { "{\"pullRequest\":\(FakeGitHub.pull(Int($0["number"] ?? "") ?? 0))}" }
        }
        var pace = PullRequestMonitor.Pace()
        (pace.active, pace.settled, pace.background, pace.rare, pace.retry) = (600, 600, 600, 600, 600)
        let monitor = PullRequestMonitor(client: gitHub.client(), pace: pace) { [weak self] in
            if let first = $0[self?.place(1) ?? .url("")] { self?.history.append(first) }
        }
        let first = place(1)
        tell.withLock { $0 = { [weak monitor] in monitor?.isInFront(true) } }
        monitor.track([first])
        try await wait { !history.isEmpty }
        monitor.refresh([first])
        try await wait { history.count >= 2 }
        #expect(history.allSatisfy { $0.error == nil })
    }

    @Test func eachIsAskedAboutAsOftenAsItsStateCallsFor() async throws {
        fields.withLock {
            $0["1"] = ["commits": #"{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[{"name":"a"}]}}}}]}"#]
            $0["3"] = ["state": "\"MERGED\""]
        }
        let monitor = monitor { $0.active = 0.05 }
        monitor.track([place(1), place(2), place(3)])
        try await wait { asked.count >= 4 }
        #expect(asked.dropFirst().allSatisfy { $0 == ["1"] })
        // One that has ended is asked about only by name.
        fields.withLock { $0["1"] = nil }
        try await wait { answers[place(1)]?.pull.map { $0.checks == nil } == true }
        var count = asked.count
        monitor.refresh()
        try await wait { asked.count > count }
        #expect(asked.last == ["1", "2"])
        count = asked.count
        monitor.refresh([place(3)])
        try await wait { asked.count > count }
        #expect(asked.last == ["3"])
    }

    @Test func inTheBackgroundOnlyWhatIsAwaitedIsAskedAboutAsOften() async throws {
        let monitor = monitor { $0.settled = 0.05 }
        monitor.isInFront(false)
        monitor.track([place(1), place(2)], awaited: [place(2)])
        try await wait { asked.count >= 4 }
        #expect(asked.first == ["1", "2"])
        #expect(asked.dropFirst().allSatisfy { $0 == ["2"] })
    }

    @Test func aRequestAlreadyAnsweredIsNotAskedAgainAndAPushIsFollowed() async throws {
        let monitor = monitor { $0.afterPush = [0.2, 0.4] }
        let before = Date()
        monitor.track([place(1)])
        try await wait { answers.count == 1 }
        monitor.refresh([place(1)], since: before)
        try await Task.sleep(for: .milliseconds(300))
        #expect(asked.count == 1)
        let pushed = Date()
        monitor.refresh([place(1)], since: pushed, pushed: true)
        // On a busy machine looks that are late become one.
        try await wait { answers[place(1)].map { $0.asked >= pushed + 0.4 } == true }
        let count = asked.count
        #expect((2...4).contains(count))
        try await Task.sleep(for: .milliseconds(300))
        #expect(asked.count == count)
    }

    @Test func nothingIsSentUntilTheTimeGitHubGave() async throws {
        let monitor = monitor { $0.retry = 0.01 }
        monitor.track([place(1)])
        try await wait { history.count == 1 }
        // Only the next query is refused, and each request after it has to wait.
        limits.withLock { $0 = 1 }
        monitor.refresh()
        try await wait { history.count >= 2 }
        monitor.refresh()
        try await wait { history.count >= 3 }
        #expect(history[1].error == .limited)
        #expect(history[1].pull?.number == 1)
        #expect(history[2].error == nil)
        #expect(history[2].asked.timeIntervalSince(history[1].asked) >= 1)
        #expect(asked.count == 3)
    }

    @Test func troubleWithOneIsNotTheOthersAndTheLastKnownStays() async throws {
        let monitor = monitor { $0.retry = 0.05 }
        let gone = PullRequestPlace.url("https://github.com/closed/r/pull/1")
        monitor.track([place(1), gone])
        try await wait { answers.count == 2 }
        #expect(answers[place(1)]?.error == nil)
        #expect(answers[gone]?.error != nil)

        trouble.withLock { $0 = .init(isOffline: true) }
        monitor.refresh()
        try await wait { answers[place(1)]?.error == .unreachable }
        let failed = try #require(answers[place(1)])
        #expect(failed.pull?.number == 1)
        #expect(try #require(failed.checked) < failed.asked)
        // It tries again by itself.
        trouble.withLock { $0 = nil }
        try await wait { answers[place(1)]?.error == nil }
    }

    /// GitHub can refuse a query as a whole for what one organization keeps.
    @Test func aRefusalOfTheWholeQueryIsOnlyItsOwners() async throws {
        let gitHub = FakeGitHub { request in
            if request.parts.contains(where: { $0["owner"] == "acme" }) {
                return .init(status: 403, body: "{\"message\":\"Resource protected by organization SAML enforcement.\"}")
            }
            return FakeGitHub.batch(request) { _ in "{\"pullRequest\":\(FakeGitHub.pull(1))}" }
        }
        let theirs = PullRequestPlace.url("https://github.com/acme/r/pull/1")
        let told = OSAllocatedUnfairLock(initialState: [GitHubRefusal]())
        let client = gitHub.client(onRefused: { one in told.withLock { $0.append(one) } })
        let found = try await PullRequestLookup(client: client).look(at: [place(1), theirs])
        #expect(told.withLock { $0 } == [.init(.singleSignOn, organization: "acme")])
        #expect(try found[place(1)]?.get()?.number == 1)
        #expect(throws: GitHubError.refused(.init(.singleSignOn, organization: "acme"))) { try found[theirs]?.get() }
    }

    /// Only the refused owner's are asked about with the other sign-in, and
    /// only when it is the same user's.
    @Test(arguments: ["octocat", "hubot"]) func aRefusalOfTheWholeQueryIsAskedAgainWithTheOtherSignIn(_ other: String) async throws {
        let gitHub = FakeGitHub { request in
            if request.body.contains("viewer {") {
                return .init(body: "{\"data\":{\"viewer\":{\"id\":\"\(request.token == "gh" ? other : "octocat")\"}}}")
            }
            if request.token != "gh", request.parts.contains(where: { $0["owner"] == "acme" }) {
                return .init(status: 403, body: "{\"message\":\"Resource protected by organization SAML enforcement.\"}")
            }
            return FakeGitHub.batch(request) { "{\"pullRequest\":\(FakeGitHub.pull(Int($0["number"] ?? "") ?? 0))}" }
        }
        let theirs = [2, 3].map { PullRequestPlace.url("https://github.com/acme/r/pull/\($0)") }
        let told = OSAllocatedUnfairLock(initialState: [GitHubRefusal]())
        let client = gitHub.client(fallback: "gh", onRefused: { one in told.withLock { $0.append(one) } })
        let found = try await PullRequestLookup(client: client).look(at: [place(1)] + theirs)
        let refusal = GitHubRefusal(.singleSignOn, organization: "acme")
        #expect(told.withLock { $0 } == [refusal])
        #expect(try found[place(1)]?.get()?.number == 1)
        for (place, number) in zip(theirs, [2, 3]) {
            if other == "octocat" {
                #expect(try found[place]?.get()?.number == number)
            } else {
                #expect(throws: GitHubError.refused(refusal)) { try found[place]?.get() }
            }
        }
        let askedAgain = gitHub.requests.filter { $0.token == "gh" }.flatMap(\.parts)
        #expect(askedAgain.map { $0["owner"] } == (other == "octocat" ? ["acme", "acme"] : []))
    }

    @Test func aRefusalOfOnePartIsToldAlsoWhenTheOtherSignInGetsIt() async throws {
        let gitHub = FakeGitHub { request in
            if request.body.contains("viewer {") { return .init(body: "{\"data\":{\"viewer\":{\"id\":\"octocat\"}}}") }
            if request.token == "gh" { return FakeGitHub.batch(request) { _ in "{\"pullRequest\":\(FakeGitHub.pull(1))}" } }
            let problem = "{\"type\":\"FORBIDDEN\",\"path\":[\"p1\"],\"message\":\"Resource protected by organization SAML enforcement.\"}"
            return FakeGitHub.batch(request, errors: ",\"errors\":[\(problem)]") {
                $0["owner"] == "acme" ? "null" : "{\"pullRequest\":\(FakeGitHub.pull(1))}"
            }
        }
        let told = OSAllocatedUnfairLock(initialState: [GitHubRefusal]())
        let client = gitHub.client(fallback: "gh", onRefused: { one in told.withLock { $0.append(one) } })
        let theirs = PullRequestPlace.url("https://github.com/acme/r/pull/1")
        let found = try await PullRequestLookup(client: client).look(at: [place(1), theirs])
        #expect(try found[theirs]?.get()?.number == 1)
        #expect(told.withLock { $0 } == [.init(.singleSignOn, organization: "acme")])
    }

    // MARK: The budget

    private func note(_ headers: [String: String], isLimited: Bool = false, at now: Date) throws {
        let url = try #require(URL(string: "https://api.github.com"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers))
        budget.note(response, isLimited: isLimited, at: now)
    }

    @Test func theFewerPointsAreLeftTheLongerTheWait() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func spacing(_ remaining: Int) throws -> TimeInterval {
            try note(["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "\(remaining)", "X-RateLimit-Reset": "1003600"], at: now)
            return budget.spacing(at: now)
        }
        #expect(budget.spacing(at: now) == 0)
        #expect(try spacing(5000) == 0.8)
        #expect(try spacing(1000) == 7.2)
        #expect(try spacing(500) == 72)
        #expect(budget.pause(at: now) == nil)
        _ = try spacing(0)
        #expect(budget.pause(at: now) == now + 3600)
        #expect(budget.pause(at: now + 3600) == nil)
        budget.forget()
        #expect(budget.pause(at: now) == nil)
    }

    @Test func aLimitWithoutATimeIsWaitedOutLongerEachTime() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        for wait in [60, 120, 240, 480, 900, 900] as [TimeInterval] {
            try note([:], isLimited: true, at: now)
            #expect(budget.pause(at: now) == now + wait)
        }
        try note([:], at: now)
        try note([:], isLimited: true, at: now)
        #expect(budget.pause(at: now) == now + 60)
    }
}
