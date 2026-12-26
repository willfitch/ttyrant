import Foundation
import Testing

@testable import TTYrantKit

@Suite struct KeybindingEditingTests {
    private func chord(_ text: String) -> KeyChord { KeyChord(text)! }

    /// What a save followed by a load gives back.
    private func reloaded(_ bindings: Keybindings) -> Keybindings {
        Keybindings(userJSON: bindings.encoded())
    }

    @Test func everyActionIsListedOnceInTheGroups() {
        let listed = ActionID.groups.flatMap(\.actions)
        #expect(listed.count == ActionID.allCases.count)
        #expect(Set(listed) == Set(ActionID.allCases))
    }

    @Test func settingsOpenOnCommandComma() {
        #expect(Keybindings().bindings[chord("cmd+,")] == .action(.openSettings))
    }

    @Test func untouchedBindingsEncodeAsAnEmptyObject() {
        #expect(String(decoding: Keybindings().encoded(), as: UTF8.self) == "{\n\n}\n")
    }

    @Test func aNewChordReplacesTheDefaultOne() {
        var bindings = Keybindings()
        bindings.setChord(chord("ctrl+l"), for: .clear)
        #expect(bindings.chords(for: .clear) == [chord("ctrl+l")])
        #expect(bindings.bindings[chord("cmd+k")] == nil)
        #expect(bindings.userEntries == [chord("cmd+k"): .unbind, chord("ctrl+l"): .bind(.action(.clear))])
        #expect(!bindings.isDefault(.clear))
        #expect(reloaded(bindings) == bindings)
    }

    @Test func aChordIsTakenFromTheActionThatHadIt() {
        var bindings = Keybindings()
        bindings.setChord(chord("cmd+t"), for: .newWindow)
        #expect(bindings.chord(for: .newWindow) == chord("cmd+t"))
        #expect(bindings.chord(for: .newTab) == nil)
        #expect(reloaded(bindings) == bindings)
    }

    @Test func clearingLeavesTheActionWithNoChord() {
        var bindings = Keybindings()
        bindings.setChord(nil, for: .quit)
        #expect(bindings.chords(for: .quit).isEmpty)
        #expect(bindings.userEntries == [chord("cmd+q"): .unbind])
    }

    @Test func settingTheDefaultChordAgainLeavesNothingInTheFile() {
        var bindings = Keybindings()
        bindings.setChord(chord("ctrl+l"), for: .clear)
        bindings.setChord(chord("cmd+k"), for: .clear)
        #expect(bindings.userEntries.isEmpty)
        #expect(bindings.isDefault(.clear))
    }

    @Test func resetTakesTheDefaultChordBack() {
        var bindings = Keybindings()
        bindings.setChord(chord("cmd+t"), for: .newWindow)
        bindings.reset(.newTab)
        #expect(bindings.chord(for: .newTab) == chord("cmd+t"))
        #expect(bindings.chord(for: .newWindow) == nil)
        bindings.reset(.newWindow)
        #expect(bindings == Keybindings())
    }

    @Test func anAddedChordKeepsTheOthers() {
        var bindings = Keybindings()
        bindings.addChord(chord("ctrl+l"), for: .clear)
        #expect(bindings.chords(for: .clear) == [chord("cmd+k"), chord("ctrl+l")])
        #expect(bindings.userEntries == [chord("ctrl+l"): .bind(.action(.clear))])
        #expect(!bindings.isDefault(.clear))
        #expect(reloaded(bindings) == bindings)
    }

    @Test func anAddedChordIsTakenFromTheActionThatHadIt() {
        var bindings = Keybindings()
        bindings.addChord(chord("cmd+t"), for: .newWindow)
        #expect(bindings.chords(for: .newWindow) == [chord("cmd+n"), chord("cmd+t")])
        #expect(bindings.chords(for: .newTab).isEmpty)
    }

    @Test func replacingOneChordLeavesTheOthers() {
        var bindings = Keybindings()
        bindings.addChord(chord("ctrl+l"), for: .clear)
        bindings.replaceChord(chord("cmd+k"), with: chord("ctrl+shift+k"), for: .clear)
        #expect(bindings.chords(for: .clear) == [chord("ctrl+l"), chord("ctrl+shift+k")])
        #expect(bindings.bindings[chord("cmd+k")] == nil)

        bindings.replaceChord(chord("ctrl+shift+k"), with: chord("cmd+k"), for: .clear)
        bindings.removeBinding(chord("ctrl+l"))
        #expect(bindings.userEntries.isEmpty)
    }

    @Test func aTextShortcutMovesToAnotherChord() {
        var bindings = Keybindings()
        bindings.setSendText("ls\n", for: chord("cmd+shift+l"))
        bindings.moveBinding(from: chord("cmd+shift+l"), to: chord("cmd+k"))
        #expect(bindings.bindings[chord("cmd+k")] == .sendText("ls\n"))
        #expect(bindings.bindings[chord("cmd+shift+l")] == nil)
        #expect(bindings.chords(for: .clear).isEmpty)
    }

    @Test func targetsAreNamedForConflicts() {
        #expect(BindingTarget.action(.splitRight).title == "Split Right")
        #expect(BindingTarget.sendText("ls\n").title == "typing “ls\\n”")
        #expect(BindingTarget.runCommand(ShellCommand("open .")).title == "running “open .”")
    }

    @Test func textShortcutsAreAddedListedAndRemoved() {
        var bindings = Keybindings()
        bindings.setSendText("ls -la\n", for: chord("cmd+shift+l"))
        bindings.setSendText("git status\n", for: chord("cmd+k"))
        #expect(bindings.sendBindings.map(\.text) == ["git status\n", "ls -la\n"])
        #expect(bindings.chord(for: .clear) == nil)
        #expect(reloaded(bindings) == bindings)

        bindings.removeBinding(chord("cmd+shift+l"))
        bindings.removeBinding(chord("cmd+k"))
        #expect(bindings.sendBindings.isEmpty)
        // The chord was a default one, so removing the text leaves it unbound.
        #expect(bindings.userEntries == [chord("cmd+k"): .unbind])

        bindings.resetAll()
        #expect(bindings == Keybindings())
    }

    @Test func chordsAreDrawnTheWayMenusDrawThem() {
        #expect(chord("cmd+shift+d").displayString == "⇧⌘D")
        #expect(chord("ctrl+opt+enter").displayString == "⌃⌥↩")
        #expect(chord("f5").displayString == "F5")
    }

    @Test func onlyChordsThatDoNotSwallowTypingAreSafeToBind() {
        #expect(chord("cmd+k").isSafeToBind)
        #expect(chord("f5").isSafeToBind)
        #expect(!chord("k").isSafeToBind)
        #expect(!chord("shift+k").isSafeToBind)
    }

    @Test func sendTextEscapesRoundTrip() {
        let text = "echo a\\b\tc\n\u{1b}[A"
        #expect(SendText.escaped(text) == "echo a\\\\b\\tc\\n\\e[A")
        #expect(SendText.unescaped(SendText.escaped(text)) == text)
        #expect(SendText.unescaped("a\\qb\\") == "a\\qb\\")
    }
}

@Suite struct AppearanceTests {
    @Test func noFileGivesTheDefaults() {
        let appearance = Appearance()
        #expect(appearance.terminalFont == Theme.Font(size: 13))
        #expect(appearance.theme == .standard)
        #expect(appearance.problems.isEmpty)
    }

    @Test func aFileIsReadAndEveryKeyIsOptional() {
        let json = #"{"font": {"family": "Menlo", "size": 15}, "colors": {"theme": "nord"}}"#
        let appearance = Appearance(json: Data(json.utf8))
        #expect(appearance.terminalFont == Theme.Font(family: "Menlo", size: 15))
        #expect(appearance.theme.id == "nord")
        #expect(appearance.problems.isEmpty)
    }

    @Test func badValuesAreSkippedAndReported() {
        let json = #"{"font": {"size": 500}, "app": {"font": {"size": 500}}, "colors": {"theme": "nord"}}"#
        let appearance = Appearance(json: Data(json.utf8))
        #expect(appearance.terminalFont.size == 13)
        #expect(appearance.appFontSize == 13)
        #expect(appearance.theme.id == "nord")
        #expect(appearance.problems.count == 2)
        #expect(Appearance(json: Data("[]".utf8)).problems.count == 1)
    }

    @Test func whatIsSavedIsWhatIsLoaded() {
        var appearance = Appearance()
        appearance.defaultFont = Theme.Font(family: "JetBrains Mono", size: 14, bold: true)
        appearance.use(Theme.builtIn("nord")!)
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(Appearance(json: Appearance().encoded()) == Appearance())
    }

    @Test func selectedTextIsBlackOrWhiteWhicheverReadsBetter() {
        func text(on selection: String) -> String {
            var appearance = Appearance()
            var theme = appearance.theme
            theme.dark.selection = selection
            appearance.use(theme)
            return appearance.selectionTextHex
        }
        #expect(text(on: "#000000") == "#ffffff")
        #expect(text(on: "#ffffff") == "#000000")
        #expect(text(on: "#283457") == "#ffffff")
        #expect(text(on: "#b3d7ff") == "#000000")
        // Either side of where the two contrasts meet, both darker than half.
        #expect(text(on: "#757575") == "#ffffff")
        #expect(text(on: "#767676") == "#000000")
    }

    @Test func copyingOnSelectIsOffUnlessTheFileSaysOtherwise() {
        var appearance = Appearance()
        #expect(!appearance.copyOnSelect)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("selection"))
        appearance.copyOnSelect = true
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(Appearance(json: Data(#"{"selection": {"copy": true}}"#.utf8)).copyOnSelect)
    }

    @Test func theScrollbackIsReadCheckedAndWrittenOnlyWhenChanged() {
        var appearance = Appearance()
        #expect(appearance.scrollbackLines == 5_000)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("scrollback"))
        appearance.scrollbackLines = 20_000
        #expect(Appearance(json: appearance.encoded()) == appearance)
        let bad = Appearance(json: Data(#"{"scrollback": {"lines": 5}}"#.utf8))
        #expect(bad.scrollbackLines == 5_000 && !bad.problems.isEmpty)
    }

    @Test func savingTheHistoryIsOffUntilTurnedOn() {
        var appearance = Appearance()
        #expect(!appearance.savesScrollback && !appearance.fileIsBroken)
        appearance.savesScrollback = true
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(!appearance.withDefaultTerminal.savesScrollback)
        // Off, but not by the user's choice.
        let broken = Appearance(json: Data(#"{"scrollback": {"save": true},"#.utf8))
        #expect(!broken.savesScrollback && broken.fileIsBroken)
    }

    @Test func unlimitedScrollbackKeepsTheNumberForLater() {
        var appearance = Appearance()
        #expect(appearance.scrollbackLimit == 5_000)
        appearance.scrollbackIsUnlimited = true
        #expect(appearance.scrollbackLimit == nil)
        #expect(Appearance(json: appearance.encoded()) == appearance)

        appearance.scrollbackLines = 20_000
        var read = Appearance(json: appearance.encoded())
        #expect(read == appearance && read.problems.isEmpty)
        read.scrollbackIsUnlimited = false
        #expect(read.scrollbackLimit == 20_000)
        #expect(appearance.withDefaultTerminal == Appearance())
    }

    @Test func theAppFontIsSavedOnlyWhenSet() {
        var appearance = Appearance()
        #expect(appearance.appFontFamily == nil)
        #expect(appearance.appFontSize == 13)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("app"))

        appearance.appFontFamily = "Helvetica Neue"
        appearance.appFontSize = 15
        #expect(Appearance(json: appearance.encoded()) == appearance)

        let tooBig = Appearance(json: Data(#"{"app": {"font": {"size": 40}}}"#.utf8))
        #expect(tooBig.diffFontFamily == "Monaco")
        #expect(tooBig.appFontSize == 13)
        #expect(tooBig.problems.count == 1)
    }

    @Test func theDiffFontIsMonacoUnlessSaid() {
        var appearance = Appearance()
        #expect(appearance.diffFontFamily == "Monaco")
        #expect(appearance.diffFontSize == 12)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("diff"))

        appearance.diffFontFamily = "Menlo"
        appearance.diffFontSize = 14
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(appearance.withDefaultGit.diffFontFamily == "Monaco")
        #expect(appearance.withDefaultGit.diffFontSize == 12)

        let tooSmall = Appearance(json: Data(#"{"diff": {"font": {"family": "Menlo", "size": 2}}}"#.utf8))
        #expect(tooSmall.diffFontFamily == "Menlo")
        #expect(tooSmall.diffFontSize == 12)
        #expect(tooSmall.problems.count == 1)
    }

    /// Each settings page resets what it shows, and only that.
    @Test func eachPageRestoresOnlyItsOwnDefaults() {
        var changed = Appearance()
        changed.use(Theme.builtIn("nord")!)
        changed.appFontFamily = "Helvetica Neue"
        changed.copyOnSelect = true
        changed.scrollbackLines = 20_000
        changed.agentClearPercent = 60
        changed.gitShowsUntracked = false
        changed.connectionsShowSystemSchemas = true
        changed.databaseIdleMinutes = 30
        changed.databaseHintsParameters = false

        let terminal = changed.withDefaultTerminal
        #expect(!terminal.copyOnSelect)
        #expect(terminal.scrollbackLines == Appearance.defaultScrollbackLines)
        #expect(terminal.theme.id == "nord")
        #expect(terminal.appFontFamily == "Helvetica Neue")
        #expect(terminal.agentClearPercent == 60)

        let git = changed.withDefaultGit
        #expect(git.gitShowsUntracked)
        #expect(git.agentClearPercent == 60)

        let agents = changed.withDefaultAgents
        #expect(agents.agentClearPercent == Appearance.defaultAgentClearPercent)
        #expect(!agents.gitShowsUntracked)
        #expect(agents.databaseIdleMinutes == 30)

        let databases = changed.withDefaultDatabases
        #expect(databases.databaseIdleMinutes == Appearance.defaultDatabaseIdleMinutes)
        #expect(!databases.connectionsShowSystemSchemas)
        #expect(databases.copyOnSelect)
        #expect(databases.agentClearPercent == 60)

        // Every change above is undone by one page or another, but for the Appearance page's.
        var all = changed.withDefaultTerminal.withDefaultGit
            .withDefaultAgents.withDefaultDatabases
        all.use(.standard)
        all.appFontFamily = nil
        #expect(all == Appearance())
    }

    @Test func panelSettingsAreReadSavedAndReset() {
        let plain = Appearance()
        for key in ["diff", "git", "agents", "connections"] {
            #expect(!String(decoding: plain.encoded(), as: UTF8.self).contains("\"\(key)\""))
        }

        var changed = Appearance()
        changed.diffWraps = false
        changed.diffContextLines = 8
        changed.diffIgnoresWhitespace = true
        changed.diffColorsSyntax = false
        changed.gitShowsUntracked = false
        changed.gitConfirmsDiscard = false
        changed.gitMessageGuide = true
        changed.agentActivityLines = 5
        changed.agentShowsReviewCount = false
        changed.agentSubmitsReview = true
        changed.agentTellsPullRequestNews = true
        changed.agentClearByTokens = true
        changed.agentClearTokens = 250_000
        changed.agentClearCompactions = 0
        changed.agentUsageBar = false
        changed.agentUsageBorder = true
        changed.agentUsageBorderWidth = 1.25
        changed.connectionsShowSystemSchemas = true
        changed.connectionsOpenCurrentDatabase = true
        #expect(Appearance(json: changed.encoded()) == changed)
        #expect(changed.withDefaultGit.withDefaultAgents.withDefaultDatabases == plain)

        let file = #"{"diff": {"context": 2.5}, "agents": {"activityLines": 9, "clearAt": 60, "reviewCount": false, "submitsReview": true}, "git": {"untracked": false}}"#
        let read = Appearance(json: Data(file.utf8))
        #expect(read.diffContextLines == 3)
        #expect(read.agentActivityLines == 3)
        #expect(read.agentClearPercent == 60)
        #expect(!read.agentShowsReviewCount)
        #expect(read.agentSubmitsReview)
        #expect(!read.gitShowsUntracked)
        #expect(read.problems.count == 2)
    }

    @Test func returningToTheLastTabIsOffUntilChosen() {
        let plain = Appearance()
        #expect(!plain.closingReturnsToLastTab)
        #expect(!String(decoding: plain.encoded(), as: UTF8.self).contains("\"tabs\""))
        var changed = plain
        changed.closingReturnsToLastTab = true
        #expect(Appearance(json: changed.encoded()) == changed)
    }

    @Test func theGitHubCLIIsTheFallbackUntilTurnedOff() {
        let plain = Appearance()
        #expect(plain.gitHubFallsBackToCLI)
        #expect(!String(decoding: plain.encoded(), as: UTF8.self).contains("\"accounts\""))
        var changed = plain
        changed.gitHubFallsBackToCLI = false
        #expect(Appearance(json: changed.encoded()) == changed)
    }

    /// Settings once had a switch for the line under each workspace.
    @Test func theOldWorkspacesSettingIsIgnoredAndDropped() {
        let read = Appearance(json: Data(#"{"workspaces": {"summary": false}}"#.utf8))
        #expect(read == Appearance())
        #expect(read.problems.isEmpty)
        #expect(!String(decoding: read.encoded(), as: UTF8.self).contains("workspaces"))
    }

    @Test func theGaugeIsOnTheScaleOfTheWholeWindow() {
        var agent = Agent(paneID: "p", since: Date())
        #expect(ClearMark(percent: 60).gauge(agent) == nil)
        agent.contextPercent = 16
        #expect(ClearMark(percent: 60).gauge(agent) == .init(fill: 0.16, mark: 0.6))
        #expect(ClearMark(percent: 0).gauge(agent) == nil)
        // In tokens, by the window when it is known, and else by the share.
        let mark = ClearMark(percent: 60, tokens: 100_000)
        #expect(mark.gauge(agent) == nil)
        agent.contextTokens = 50_000
        agent.contextPercent = 25
        #expect(mark.gauge(agent) == .init(fill: 0.25, mark: 0.5))
        agent.contextWindow = 1_000_000
        #expect(mark.gauge(agent) == .init(fill: 0.05, mark: 0.1))
        // Just cleared.
        (agent.contextTokens, agent.contextPercent, agent.contextWindow) = (0, 0, nil)
        #expect(mark.gauge(agent) == .init(fill: 0, mark: 0.5))
        // A mark past the end of the window has no place on the bar.
        #expect(ClearMark(percent: 60, tokens: 360_000).gauge(agent) == .init(fill: 0, mark: nil))
    }

    @Test func theGaugeIsEmptyWhileTheContextIsNotKnown() {
        var agent = Agent(paneID: "p", since: Date())
        #expect(ClearMark(percent: 60).emptyGauge(agent) == .init(fill: 0, mark: 0.6))
        #expect(ClearMark(percent: 0).emptyGauge(agent) == nil)
        let mark = ClearMark(percent: 60, tokens: 100_000)
        #expect(mark.emptyGauge(agent) == .init(fill: 0, mark: 0.5))
        agent.contextWindow = 1_000_000
        #expect(mark.emptyGauge(agent) == .init(fill: 0, mark: 0.1))
        #expect(ClearMark(percent: 60, tokens: 2_000_000).emptyGauge(agent) == .init(fill: 0, mark: nil))
    }

    @Test func compactionsMarkAnAgentHoweverLittleItHolds() {
        var agent = Agent(paneID: "p", since: Date())
        let mark = ClearMark(percent: 80, tokens: 180_000, compactions: 2)
        // Before any usage is known too.
        agent.compactions = 2
        #expect(mark.due(agent) == .init(compactions: 2))
        agent.contextTokens = 30_000
        agent.compactions = 1
        #expect(mark.due(agent) == nil)
        agent.compactions = 3
        #expect(mark.due(agent)?.reason == "the session was compacted 3 times")
        // The bar still goes by what the context holds.
        #expect(mark.progress(agent) == 30.0 / 180)
        agent.contextTokens = 180_000
        #expect(mark.due(agent)?.reason == "the context is past 180k tokens, and the session was compacted 3 times")

        agent.contextTokens = 30_000
        #expect(ClearMark(percent: 80, tokens: 180_000, compactions: 0).due(agent) == nil)
        #expect(ClearMark(percent: 0, compactions: 2).due(agent) == nil)
    }

    @Test func theCompactionsThatMarkAnAgentAreRead() {
        func read(_ value: Int) -> Appearance {
            Appearance(json: Data(#"{"agents": {"clearAtCompactions": \#(value)}}"#.utf8))
        }
        #expect(read(4).agentClearMark.compactions == 4)
        #expect(read(0).agentClearMark.compactions == 0)
        #expect(read(0).problems.isEmpty)
        for bad in [-1, 11] {
            #expect(read(bad).agentClearMark.compactions == 2)
            #expect(read(bad).problems.count == 1)
        }
    }

    @Test func clearMarkGoesByTokensWhenAsked() {
        let file = #"{"agents": {"clearBy": "tokens", "clearAtTokens": 150000}}"#
        let read = Appearance(json: Data(file.utf8))
        #expect(read.agentClearMark == ClearMark(percent: 80, tokens: 150_000, compactions: 2))
        #expect(read.problems.isEmpty)
        // A file without the keys keeps going by the share of the window.
        #expect(Appearance().agentClearMark == ClearMark(percent: 80, compactions: 2))
        let bad = Appearance(json: Data(#"{"agents": {"clearBy": "vibes", "clearAtTokens": 5}}"#.utf8))
        #expect(bad.agentClearMark == ClearMark(percent: 80, compactions: 2))
        #expect(bad.problems.count == 2)

        var agent = Agent(paneID: "p", since: Date())
        agent.contextPercent = 18
        agent.contextTokens = 180_000
        #expect(ClearMark(percent: 80, tokens: 180_000).due(agent) != nil)
        #expect(ClearMark(percent: 80, tokens: 200_000).due(agent) == nil)
        #expect(ClearMark(percent: 80).due(agent) == nil)
        #expect(ClearMark(percent: 15).due(agent) != nil)
        // Zero turns the mark off, whatever it goes by.
        #expect(ClearMark(percent: 0, tokens: 100_000).due(agent) == nil)
        #expect(ClearMark(percent: 80, tokens: 180_000).threshold == "180k tokens")
        #expect(ClearMark(percent: 80).threshold == "80% full")
        #expect(ClearMark(percent: 80, tokens: 360_000).progress(agent) == 0.5)
        #expect(ClearMark(percent: 80, tokens: 90_000).progress(agent) == 1)
        #expect(ClearMark(percent: 36).progress(agent) == 0.5)
        // Off, there is nothing to fill toward.
        #expect(ClearMark(percent: 0).progress(agent) == nil)

        let colors = UsageColors(
            start: RGB(red: 0, green: 200, blue: 0), middle: RGB(red: 200, green: 200, blue: 0),
            full: RGB(red: 200, green: 0, blue: 0))
        #expect(colors.at(0) == colors.start)
        #expect(colors.at(0.25) == RGB(red: 100, green: 200, blue: 0))
        #expect(colors.at(0.5) == colors.middle)
        #expect(colors.at(2) == colors.full)
        #expect(Appearance(json: Data(#"{"agents": {"usageBorderWidth": 1.3}}"#.utf8)).agentUsageBorderWidth == 1.25)
        let thick = Appearance(json: Data(#"{"agents": {"usageBorderWidth": 9}}"#.utf8))
        #expect(thick.agentUsageBorderWidth == 0.75)
        #expect(thick.problems.count == 1)
    }

    @Test func commitMessageGuide() {
        #expect(CommitMessageGuide.problem(in: "Fix the thing") == nil)
        #expect(CommitMessageGuide.problem(in: String(repeating: "x", count: 51))?.contains("51") == true)
        #expect(CommitMessageGuide.problem(in: "Summary\nbody right away")?.contains("line 2") == true)
        #expect(CommitMessageGuide.problem(in: "Summary\n\n" + String(repeating: "y", count: 73))?.contains("Line 3") == true)
        #expect(CommitMessageGuide.problem(in: "Summary\n\n" + String(repeating: "y", count: 72)) == nil)
    }

    @Test func hexColors() {
        #expect(RGB(hex: "#0a10ff") == RGB(red: 10, green: 16, blue: 255))
        #expect(RGB(red: 10, green: 16, blue: 255).hex == "#0a10ff")
        #expect(RGB(hex: "0a10ff") == nil)
        #expect(RGB(hex: "#0a10f") == nil)
        #expect(RGB(hex: "#+a10ff") == nil)
    }
}


@Suite struct DatabaseIdleSettingTests {
    @Test func theIdleTimeIsReadCheckedAndWrittenOnlyWhenChanged() {
        #expect(Appearance().databaseIdleMinutes == 5)
        #expect(Appearance(json: Data(#"{"database": {"idleMinutes": 0}}"#.utf8)).databaseIdleMinutes == 0)
        let bad = Appearance(json: Data(#"{"database": {"idleMinutes": 9999}}"#.utf8))
        #expect(bad.databaseIdleMinutes == 5 && !bad.problems.isEmpty)
        var changed = Appearance()
        changed.databaseIdleMinutes = 30
        #expect(Appearance(json: changed.encoded()).databaseIdleMinutes == 30)
        #expect(!String(decoding: Appearance().encoded(), as: UTF8.self).contains("idleMinutes"))
    }
}

@Suite struct QueryEditorSettingTests {
    @Test func whatTheEditorOffersIsReadWrittenOnlyWhenChangedAndReset() {
        let plain = Appearance()
        #expect(plain.databaseCompletes && plain.databaseCompletesObjects && plain.databaseHintsParameters)
        let text = String(decoding: plain.encoded(), as: UTF8.self)
        #expect(!text.contains("autocomplete") && !text.contains("parameterHints"))
        for setting in [\Appearance.databaseCompletes, \.databaseCompletesObjects, \.databaseHintsParameters] {
            var changed = Appearance()
            changed[keyPath: setting] = false
            let again = Appearance(json: changed.encoded())
            #expect(again == changed && again.problems.isEmpty)
            #expect(changed.withDefaultDatabases == plain)
        }
    }
}

@Suite struct DatabaseRowSettingTests {
    @Test func theRowLimitsAreReadCheckedAndWrittenOnlyWhenChanged() {
        #expect(Appearance().databaseRowLimit == 1_000 && Appearance().databaseMaxRows == 100_000)
        let read = Appearance(json: Data(#"{"database": {"rowLimit": 250, "maxRows": 5000}}"#.utf8))
        #expect(read.databaseRowLimit == 250 && read.databaseMaxRows == 5_000 && read.problems.isEmpty)
        let bad = Appearance(json: Data(#"{"database": {"rowLimit": 0, "maxRows": 99999999}}"#.utf8))
        #expect(bad.databaseRowLimit == 1_000 && bad.databaseMaxRows == 100_000 && bad.problems.count == 2)
        var changed = Appearance()
        changed.databaseRowLimit = 5_000
        changed.databaseMaxRows = 500_000
        let again = Appearance(json: changed.encoded())
        #expect(again.databaseRowLimit == 5_000 && again.databaseMaxRows == 500_000 && again.databaseIdleMinutes == 5)
        #expect(changed.withDefaultDatabases == Appearance())
        let plain = String(decoding: Appearance().encoded(), as: UTF8.self)
        #expect(!plain.contains("rowLimit") && !plain.contains("maxRows"))
    }
}
