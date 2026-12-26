import Foundation
import PluginKit
import Testing
@testable import PluginHost

@Suite(.endsWhenStuck) struct TicketMatcherTests {
    private func pattern(_ expression: String, _ places: Set<TicketPattern.Place> = [.prompt]) -> TicketPattern {
        TicketPattern(label: expression, expression: expression, places: places)
    }

    private func find(_ expression: String, in text: String) -> [String] {
        TicketMatcher([pattern(expression)]).find(in: text, at: .prompt).matches
    }

    @Test func looksOnlyWhereThePatternSays() {
        let matcher = TicketMatcher([pattern("T-[0-9]+", [.branch])])
        #expect(matcher.find(in: "T-1", at: .branch).matches == ["T-1"])
        #expect(matcher.find(in: "T-1", at: .prompt).matches == [])
    }

    @Test func sendsTheGroupWhenThereIsOne() {
        #expect(find("ticket (?<ticket>[0-9]+)", in: "see ticket 12 and ticket 7") == ["12", "7"])
    }

    @Test func leavesOutWhatHasSpacesOrIsTooLong() {
        #expect(find("<<[^>]*>>", in: "<<a b>> <<ab>> <<a\nb>>") == ["<<ab>>"])
        #expect(find("Q[0-9]+", in: "Q" + String(repeating: "1", count: 199)).count == 1)
        #expect(find("Q[0-9]+", in: "Q" + String(repeating: "1", count: 200)) == [])
    }

    @Test func sendsEachOnceAndTwentyAtMost() {
        #expect(find("T-[0-9]+", in: "T-2 T-1 T-2") == ["T-2", "T-1"])
        let many = (1...50).map { "T-\($0)" }
        #expect(find("T-[0-9]+", in: many.joined(separator: " ")) == Array(many.prefix(20)))
        let two = TicketMatcher([pattern("T-[0-9]+"), pattern("U-[0-9]+")])
        let mixed = (1...50).map { $0 % 2 == 0 ? "T-\($0)" : "U-\($0)" }
        #expect(two.find(in: mixed.joined(separator: " "), at: .prompt).matches == Array(mixed.prefix(20)))
    }

    @Test func takesTheLongerOfTwoThatOverlap() {
        let matcher = TicketMatcher([pattern("#[0-9]+"), pattern("[a-z]+#[0-9]+")])
        #expect(matcher.find(in: "app#4 and #5", at: .prompt).matches == ["app#4", "#5"])
    }

    @Test(arguments: [".*", "(.*)", #"\S+"#, "x*", "^.*$", #"\A[\s\S]*\z"#, #"^\S+$"#, "[a-z]+", "(?=e)"])
    func refusesAPatternThatMatchesWidely(_ expression: String) {
        let matcher = TicketMatcher([pattern(expression), pattern("T-[0-9]+")])
        #expect(matcher.refusals == [0: .matchesTooMuch])
        #expect(matcher.find(in: "hello T-1", at: .prompt).matches == ["T-1"])
    }

    @Test func stopsASlowPattern() {
        let matcher = TicketMatcher([pattern("(?:Q+)+!"), pattern("T-[0-9]+")])
        #expect(matcher.refusals == [:])
        let start = ContinuousClock.now
        let found = matcher.find(
            in: "T-1 " + String(repeating: "Q", count: 5000), at: .prompt, timeLimit: .milliseconds(50))
        #expect(found.matches == ["T-1"])
        #expect(found.tooSlow == ["(?:Q+)+!"])
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func waitingDoesNotCountAsSlow() throws {
        let expression = try NSRegularExpression(pattern: "T-[0-9]+")
        var count = 0
        // Asleep, the thread uses no processor time, as when a busy machine keeps it waiting.
        let finished = TicketMatcher.search(
            expression, in: "T-1 T-2 T-3", until: TicketMatcher.threadTime() + .milliseconds(50)
        ) { _ in
            count += 1
            Thread.sleep(forTimeInterval: 0.1)
            return true
        }
        #expect(finished)
        #expect(count == 3)
    }

    @Test func isOffUntilItsBlanksAreFilled() {
        let patterns = [pattern(#"\b{project}-[0-9]{1,6}\b"#)]
        #expect(patterns[0].blanks == ["project"])
        let text = "APP-1, WEB-22, UTF-8 and A.B-3 but not AxB-3"
        #expect(TicketMatcher(patterns).find(in: text, at: .prompt).matches == [])
        #expect(TicketMatcher(patterns, blanks: ["project": ["", "a b"]]).find(in: text, at: .prompt).matches == [])
        let filled = TicketMatcher(patterns, blanks: ["project": ["APP", "WEB", "A.B"]])
        #expect(filled.find(in: text, at: .prompt).matches == ["APP-1", "WEB-22", "A.B-3"])
    }

    @Test func aValueCannotWidenAPattern() {
        let matcher = TicketMatcher([pattern("{project}")], blanks: ["project": [".*", "a|b"]])
        #expect(matcher.refusals == [:])
        #expect(matcher.find(in: "anything at a", at: .prompt).matches == [])
        #expect(TicketMatcher([pattern("{project}")], blanks: ["project": ["e"]]).refusals == [0: .matchesTooMuch])
    }

    @Test func otherBracesAreNoBlanks() {
        #expect(pattern(#"\p{Lu}{2}\p{alpha}\x{e9}[0-9]{1,3}"#).blanks == [])
    }
}

/// What GitHub Integration looks for, by the manifest it ships with.
@Suite(.endsWhenStuck) struct GitHubIssuePatternTests {
    private let matcher: TicketMatcher

    init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let patterns = try Plugin(folder: root.appendingPathComponent("Plugins/github-issues")).manifest.ticketPatterns
        matcher = TicketMatcher(patterns)
        #expect(patterns.count == 5)
        #expect(matcher.refusals == [:])
    }

    @Test(arguments: [
        ("see https://github.com/a-b/c.d/issues/49#issuecomment-1.", ["https://github.com/a-b/c.d/issues/49"]),
        ("https://github.com/a/b/pull/49", []),
        ("fix #49, then a/b#50 (#51).", ["#49", "a/b#50", "#51"]),
        ("Issue 49. And issue 50", ["49", "50"]),
        ("issue 1.5 of the magazine", []),
        ("#1a2b3c #0 &#39; foo#12 ## 3", []),
        ("I have 49 problems", []),
    ])
    func inAPrompt(_ text: String, _ expected: [String]) {
        #expect(matcher.find(in: text, at: .prompt).matches == expected)
    }

    @Test(arguments: [
        ("feature/328-match-tickets", ["328"]), ("49-hold-a-copy", ["49"]), ("fix/49", ["49"]),
        ("issue-49", ["49"]), ("dana/gh-49_login", ["49"]), ("main", []), ("release/5", []),
        ("fix/top-10-list", []), ("2026-12-24-notes", []), ("fix/3d-view", []), ("v2", []), ("release/0.4", []),
    ])
    func inABranch(_ name: String, _ expected: [String]) {
        #expect(matcher.find(in: name, at: .branch).matches == expected)
    }

    @Test func pastedByHand() {
        for text in ["49", "#49", "a/b#49", "https://github.com/a/b/issues/49"] {
            #expect(matcher.find(in: text, at: .pasted).matches == [text])
        }
        #expect(matcher.find(in: "hello", at: .pasted).matches == [])
        #expect(matcher.find(in: "hello", at: .pasted).labels == [])
        // The number in it is found by another pattern, which does not count.
        #expect(matcher.find(in: "a/b#49", at: .pasted).labels == ["Numbers after a #, with or without the repository before it"])
        #expect(matcher.find(in: "49", at: .pasted).labels == ["Issue number in this folder's repository"])
    }
}

/// What Jira looks for, by the manifest it ships with.
@Suite(.endsWhenStuck) struct JiraPatternTests {
    private let patterns: [TicketPattern]
    private let matcher: TicketMatcher

    init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        patterns = try Plugin(folder: root.appendingPathComponent("Plugins/jira")).manifest.ticketPatterns
        matcher = TicketMatcher(patterns, blanks: ["site": ["example.atlassian.net"], "project": ["APP", "A1_B"]])
        #expect(patterns.count == 5)
        #expect(matcher.refusals == [:])
    }

    @Test(arguments: [
        ("see https://example.atlassian.net/browse/APP-49?focusedCommentId=1.", ["APP-49"]),
        // Of a project that is not in the list yet.
        ("https://example.atlassian.net/browse/NEW-49", ["NEW-49"]),
        ("https://example.atlassian.net/jira/software/c/projects/APP/issues/APP-49", ["APP-49"]),
        ("https://example.atlassian.net/jira/software/projects/APP/boards/1/backlog?a=b&selectedIssue=APP-49&c=d", ["APP-49"]),
        ("https://example.atlassian.net/jira/software/projects/APP/boards/1", []),
        ("https://other.atlassian.net/browse/APP-49", []),
        ("https://other.atlassian.net/x?selectedIssue=APP-49", []),
        ("do APP-49, then [A1_B-50] (APP-51).", ["APP-49", "A1_B-50", "APP-51"]),
        ("UTF-8, SHA-256 and WEB-1", []),
        ("app-49 XAPP-49 APP-0 APP-49-login docs/APP-49.md", []),
    ])
    func inAPrompt(_ text: String, _ expected: [String]) {
        #expect(matcher.find(in: text, at: .prompt).matches == expected)
    }

    @Test(arguments: [
        ("feature/APP-49-login", ["APP-49"]), ("app-49", ["app-49"]), ("dana_app-49_login", ["app-49"]),
        ("fix/webapp-49", []), ("release/app-1.2", []), ("main", []), ("fix/utf-8", []),
    ])
    func inABranch(_ name: String, _ expected: [String]) {
        #expect(matcher.find(in: name, at: .branch).matches == expected)
    }

    @Test func itBringsAMark() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #expect(try Plugin(folder: root.appendingPathComponent("Plugins/jira")).mark() != nil)
    }

    /// Nobody who does not use Jira hears of it.
    @Test func beforeTheSignInOnlyAKeyPastedAloneIsFound() {
        let matcher = TicketMatcher(patterns)
        #expect(matcher.find(in: "APP-49 https://example.atlassian.net/browse/APP-49", at: .prompt).matches == [])
        #expect(matcher.find(in: "APP-49", at: .branch).matches == [])
        #expect(matcher.find(in: "app-49", at: .pasted).matches == ["app-49"])
    }

    @Test func aSiteWithThousandsOfProjectsIsNotTooSlow() {
        let matcher = TicketMatcher(
            patterns, blanks: ["site": ["example.atlassian.net"], "project": (0..<5000).map { "PRJ\($0)" }])
        #expect(matcher.refusals == [:])
        let text = TicketMatcher.sample + " PRJ4999-12"
        let found = matcher.find(in: text, at: .prompt)
        #expect(found.matches == ["PRJ4999-12"] && found.tooSlow == [])
    }
}
