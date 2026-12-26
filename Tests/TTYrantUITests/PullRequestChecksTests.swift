import AppKit
import FakeGitHubAPI
import Foundation
import GitHubAPI
import os
import SwiftUI
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

/// How fresh an agent's detail says its pull requests are. Serialized, as the
/// panels built are kept for the whole process.
@MainActor
@Suite(.serialized) struct PullRequestChecksTests {
    private let url = "https://github.com/o/r/pull/7"
    private let then = Date(timeIntervalSince1970: 1_000_000)

    private func pull(_ number: Int = 7, _ state: PullRequest.State = .open) -> PullRequest {
        PullRequest(number: number, title: "T", url: "https://github.com/o/r/pull/\(number)", state: state)
    }

    // MARK: What is known

    private func answer(
        _ pull: PullRequest?, _ error: GitHubError? = nil, asked: TimeInterval, checked: TimeInterval? = nil
    ) -> PullRequestMonitor.Answer {
        .init(pull: pull, error: error, asked: then + asked, checked: checked.map { then + $0 })
    }


    @Test func theLastTimeGitHubToldCounts() {
        func check(_ answers: [PullRequestPlace: PullRequestMonitor.Answer]) -> PullRequestChecks.Check? {
            PullRequestChecks.checks(from: answers)[url]
        }
        #expect(check([.url(url): answer(pull(), asked: 9, checked: 9)]) == .init(checked: then + 9))
        #expect(
            check([.url(url): answer(pull(), .unreachable, asked: 9, checked: 5)]) == .init(checked: then + 5, error: .unreachable))
        // Under its old URL, since the repository moved.
        let old = PullRequestPlace.url("https://github.com/old/r/pull/7")
        #expect(check([old: answer(pull(), asked: 4, checked: 4)]) == .init(checked: then + 4))
        // Another place told later than this one failed, and the other way round.
        #expect(
            check([.url(url): answer(pull(), .unreachable, asked: 5, checked: 1), old: answer(pull(), asked: 8, checked: 8)])
                == .init(checked: then + 8))
        #expect(
            check([.url(url): answer(nil, .unreachable, asked: 9), old: answer(pull(), asked: 8, checked: 8)])
                == .init(checked: then + 8, error: .unreachable))
        // Its branch could not be asked, which says nothing of it: it was asked by its URL.
        let branch = PullRequestPlace.branch(.init(base: .init(owner: "o", name: "r"), head: .branch("b", owner: nil)))
        #expect(
            check([.url(url): answer(pull(), asked: 5, checked: 5), branch: answer(pull(), .unreachable, asked: 9, checked: 1)])
                == .init(checked: then + 5))
        #expect(check([branch: answer(pull(), .unreachable, asked: 9, checked: 1)]) == .init(checked: then + 1, error: .unreachable))
        // There is none: that says nothing of how one stands.
        #expect(check([.url(url): answer(nil, asked: 9, checked: 9)]) == nil)
    }

    // MARK: What is said

    private func standing(
        _ pulls: [PullRequest], _ answers: [PullRequestMonitor.Answer], limited: Date? = nil, checking: Bool = false,
        at now: TimeInterval = 100
    ) -> PullRequestStanding {
        let checks = PullRequestChecks()
        checks.take(Dictionary(uniqueKeysWithValues: zip(pulls.map { .url($0.url) }, answers)))
        if checking { checks.start(pane: "p", at: then) }
        if let limited { checks.limit(until: limited) }
        let listed = AgentPulls(
            session: pulls.map(\.url), earlier: [], branch: nil, known: Dictionary(uniqueKeysWithValues: pulls.map { ($0.url, $0) }))
        return PullRequestStanding(of: listed, pane: "p", in: checks, at: then + now)
    }

    @Test func theHeadingGoesByTheOldestOpenOneThatDidNotFail() {
        let two = [pull(1), pull(2)]
        #expect(standing(two, [answer(two[0], asked: 90, checked: 90), answer(two[1], asked: 70, checked: 70)]) == .checked(then + 70))
        #expect(
            standing(two, [answer(two[0], asked: 90, checked: 90), answer(two[1], .unreachable, asked: 90, checked: 10)])
                == .checked(then + 90))
        // Merged long ago and not looked at since, which is as it should be.
        let mixed = [pull(1), pull(2, .merged)]
        #expect(standing(mixed, [answer(mixed[0], asked: 90, checked: 90), answer(mixed[1], asked: 1, checked: 1)]) == .checked(then + 90))
        #expect(standing([mixed[1]], [answer(mixed[1], asked: 1, checked: 1)]) == .checked(then + 1))
    }

    @Test func aFailureIsSaidOnce() {
        let open = pull(1)
        let failed = answer(open, .unreachable, asked: 90, checked: 10)
        // Its line says so.
        #expect(standing([open], [failed]) == .silent)

        let refusal = GitHubRefusal(.approval, organization: "o")
        #expect(PullRequestTrouble().leavesUnsaid(.unreachable))
        #expect(PullRequestTrouble().leavesUnsaid(.signedOut))
        #expect(!PullRequestTrouble(isSignedOut: true).leavesUnsaid(.signedOut))
        #expect(PullRequestTrouble(isSignedOut: true).leavesUnsaid(.refused(refusal)))
        #expect(!PullRequestTrouble(refusals: [refusal]).leavesUnsaid(.refused(refusal)))
        #expect(!PullRequestTrouble().leavesUnsaid(.limited))
    }

    @Test func aRateLimitIsSaidUntilItEnds() {
        let open = pull()
        let limited = [answer(open, .limited, asked: 90, checked: 80)]
        let now = standing([open], limited, limited: then + 200, checking: true)
        #expect(now == .limited(until: then + 200, checked: then + 80))
        #expect(!now.canCheck)
        #expect(standing([open], limited, limited: then + 200, at: 201) == .checked(then + 80))
        #expect(!standing([open], [answer(open, asked: 90, checked: 90)], checking: true).canCheck)
        #expect(standing([open], [answer(open, asked: 90, checked: 90)]).canCheck)
    }

    /// Whatever they say, nothing under them moves.
    @Test func theHeadingAndTheLinesStayAsHigh() {
        func height(_ view: some View) -> CGFloat { NSHostingView(rootView: view.frame(width: 300)).fittingSize.height }
        let open = pull()
        let listed = AgentPulls(session: [url], earlier: [], branch: nil, known: [url: open])
        func heading(_ pulls: AgentPulls, _ change: (PullRequestChecks) -> Void) -> CGFloat {
            let checks = PullRequestChecks()
            change(checks)
            return height(DetailBlock("Pull Requests", accessory: {
                PullRequestChecksHeading(pulls: pulls, pane: "p", checks: checks, check: {})
            }) { Text("PR 7") })
        }
        let usual = heading(listed) { $0.take([.url(url): answer(open, asked: 1, checked: 1)]) }
        #expect(usual > 0)
        #expect(heading(.init()) { _ in } == usual)
        #expect(heading(listed) { _ in } == usual)
        #expect(heading(listed) { $0.start(pane: "p", at: then) } == usual)
        #expect(heading(listed) { $0.limit(until: Date() + 3000) } == usual)

        func line(_ error: GitHubError?) -> CGFloat {
            let checks = PullRequestChecks()
            checks.take([.url(url): answer(open, error, asked: 9, checked: 1)])
            return height(PullRequestRow(pull: open, mark: PullRequestMark(url: url, checks: checks, trouble: .init()), remove: {}))
        }
        #expect(line(nil) == line(.unreachable))
    }

    // MARK: With GitHub

    /// Settled ones are looked at all the time, or only on request.
    private func store(
        _ gitHub: FakeGitHub, budget: GitHubBudget? = nil, settled: TimeInterval = 3600, retry: TimeInterval = 3600
    ) throws -> AgentStore {
        var pace = PullRequestMonitor.Pace()
        pace.settled = settled
        pace.retry = retry
        pace.rare = 3600
        // None by itself, however long a test is held up.
        pace.afterPush = []
        let store = AgentStore(client: gitHub.client(budget: budget), pace: pace)
        for json in [
            #"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#,
            #"{"hook_event_name":"UserPromptSubmit","prompt":"go","session_id":"s"}"#,
            #"{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s","tool_input":{"command":"gh pr create"},"tool_response":{"stdout":"\#(url)"}}"#,
        ] { store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))) }
        return store
    }

    private nonisolated static func found(_ state: String = "OPEN") -> FakeGitHub.Reply {
        .init(body: "{\"data\":{\"p0\":{\"pullRequest\":\(FakeGitHub.pull(7, state))}}}")
    }

    private func gitHub(_ reply: OSAllocatedUnfairLock<FakeGitHub.Reply>) -> FakeGitHub {
        FakeGitHub { _ in reply.withLock { $0 } }
    }

    private func check(_ store: AgentStore) async throws {
        store.checkPulls(pane: "p")
        #expect(store.checks.checking["p"] != nil)
        try #require(await waitUntil { store.checks.checking.isEmpty })
    }

    /// Also one that has ended, which GitHub is not asked about otherwise.
    @Test(arguments: ["OPEN", "MERGED"]) func theButtonChecksNow(state: String) async throws {
        let gitHub = gitHub(.init(initialState: Self.found(state)))
        let store = try store(gitHub)
        try #require(await waitUntil { store.checks.checks[url]?.checked != nil })
        let before = Date()
        try await check(store)
        let checked = try #require(store.checks.checks[url]?.checked)
        #expect(checked >= before)
    }

    @Test func aFailedCheckKeepsTheLastKnownStatus() async throws {
        let reply = OSAllocatedUnfairLock(initialState: Self.found())
        let store = try store(gitHub(reply))
        try #require(await waitUntil { store.pulls[url] != nil })
        reply.withLock { $0 = .init(isOffline: true) }
        let offline = Date()
        try await check(store)
        let failed = try #require(store.checks.checks[url])
        #expect(failed.error == .unreachable)
        #expect(try #require(failed.checked) <= offline)
        #expect(store.pulls[url]?.state == .open)

        reply.withLock { $0 = Self.found("MERGED") }
        try await check(store)
        #expect(store.checks.checks[url]?.error == nil)
        #expect(store.pulls[url]?.state == .merged)
    }

    @Test func atTheRateLimitTheButtonSendsNothing() async throws {
        let reply = OSAllocatedUnfairLock(initialState: Self.found())
        let gitHub = gitHub(reply)
        let store = try store(gitHub, budget: GitHubBudget())
        try #require(await waitUntil { store.pulls[url] != nil })
        try await check(store)

        reply.withLock { $0 = .init(status: 403, headers: ["Retry-After": "3600"], body: #"{"message":"rate limit"}"#) }
        // What was asked for ends with the limit, and does not wait for its end.
        try await check(store)
        let until = try #require(store.checks.limitedUntil)
        #expect(until > Date())
        #expect(store.pulls[url]?.state == .open)
        store.checkPulls(pane: "p")
        #expect(store.checks.checking.isEmpty)

        // Another user has limits of their own.
        reply.withLock { $0 = Self.found("MERGED") }
        store.signInChanged()
        try #require(await waitUntil { store.pulls[url]?.state == .merged })
        #expect(store.checks.limitedUntil == nil)
    }

    /// Deleted, or no longer for the user to see: GitHub does not say which.
    @Test func oneGitHubNoLongerShowsIsHiddenAndNotForgotten() async throws {
        let reply = OSAllocatedUnfairLock(initialState: Self.found())
        let store = try store(gitHub(reply))
        try #require(await waitUntil { store.pulls[url] != nil })
        reply.withLock {
            $0 = .init(body: #"{"data":{"p0":null},"errors":[{"path":["p0"],"type":"NOT_FOUND","message":"Could not resolve"}]}"#)
        }
        try await check(store)
        #expect(store.pulls[url] == nil)
        #expect(store.roster["p"]?.listedPullRequests == [url])

        reply.withLock { $0 = Self.found() }
        try await check(store)
        #expect(store.pulls[url]?.state == .open)
    }

    /// A newer check that says the same reaches the heading, and does not draw
    /// the panel again.
    @Test func aCheckThatSaysTheSameDrawsNoPanelAgain() async throws {
        let store = try store(gitHub(.init(initialState: Self.found())), settled: 0.05)
        let model = AgentsPanelModel(store: store)
        model.activePane = "p"
        let view = AgentDetailView.hosted(model)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        try #require(await waitUntil { store.pulls[url] != nil && !AgentDetailBody.built.isEmpty })

        // Another suite may change the theme meanwhile, which draws every
        // panel again: one round of checks that draws none will do.
        var drewNone = false
        for _ in 0..<8 where !drewNone {
            // What came before is drawn by now.
            try await Task.sleep(for: .milliseconds(200))
            AgentDetailBody.built = []
            for _ in 0..<5 {
                let last = store.checks.checks[url]?.checked
                try #require(await waitUntil { store.checks.checks[url]?.checked != last })
                view.layoutSubtreeIfNeeded()
            }
            drewNone = !AgentDetailBody.built.contains("p")
        }
        #expect(drewNone)
    }
}
