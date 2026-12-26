import Foundation
import GrammarSyntax
import TestGrammars
import Testing
import TTYrantKit

/// A grammar as a syntax.
@MainActor
@Suite struct GrammarSyntaxTests {
    private func grammar(_ json: String) throws -> GrammarSyntax { try GrammarSyntax(json: Data(json.utf8)) }

    /// What each token of a text is, by line.
    private func read(_ text: String, with syntax: GrammarSyntax) -> [[String]] {
        var state: GrammarSyntax.State?
        return text.components(separatedBy: "\n").map { line in
            let read = syntax.read(line, after: state)
            state = read.end
            return read.tokens.map { "\($0.kind):\((line as NSString).substring(with: $0.range))" }
        }
    }

    // MARK: C

    @Test func cIsReadAsOurKindsOfTokens() throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        let lines = read(
            """
            #include <stdio.h>
            static int count = 0x1F; // how many
            int main(void) {
                char *name = "a\\tb";
                if (sizeof(name) + 1 > 2) return puts(name);
            }
            """, with: c)
        #expect(lines[0] == ["keyword:#include", "string:<stdio.h>"])
        #expect(lines[1] == ["keyword:static", "typeName:int", "number:0x1F", "comment: // how many"])
        #expect(lines[2] == ["typeName:int", "command:main", "typeName:void"])
        #expect(lines[3] == ["typeName:char", "string:\"a\\tb\""])
        #expect(lines[4] == ["keyword:if", "keyword:sizeof", "number:1", "number:2", "keyword:return", "command:puts"])
        #expect(lines[5] == [])
    }

    @Test func aCommentGoesOnOverLinesAndEnds() throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        let lines = read("int a; /* one\n int two\n three */ int b;", with: c)
        // The grammar takes the space before a comment into it.
        #expect(lines[0] == ["typeName:int", "comment: /* one"])
        #expect(lines[1] == ["comment: int two"])
        #expect(lines[2] == ["comment: three */", "typeName:int"])
    }

    @Test func aLineLeavesOpenWhatItIsIn() throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        let code = c.read("int a;", after: nil).end
        let comment = c.read("/* open", after: code).end
        #expect(code != comment)
        #expect(c.read("int b;", after: code).end == code)
        #expect(c.read("still", after: comment).end == comment)
        #expect(c.read("done */", after: comment).end == code)
    }

    @Test func tokensAreInUTF16UnitsOfTheLine() throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        let line = "char *s = \"😀é\"; int x;"
        let tokens = c.read(line, after: nil).tokens
        #expect(tokens.map { (line as NSString).substring(with: $0.range) } == ["char", "\"😀é\"", "int"])
    }

    @Test func aVeryLongLineIsNotRead() throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        let comment = c.read("/* open", after: nil).end
        let long = String(repeating: "int x; ", count: GrammarSyntax.longestLine / 7 + 1)
        let read = c.read(long, after: comment)
        #expect(read.tokens.isEmpty)
        #expect(read.end == comment)
        // As the first line too, and what follows is read from the start.
        let first = c.read(long, after: nil)
        #expect(first.tokens.isEmpty)
        #expect(c.read("int a;", after: first.end).tokens.count == 1)
        #expect(!c.read(String(long.prefix(GrammarSyntax.longestLine)), after: nil).tokens.isEmpty)
    }

    /// What a line costs grows with how much is open in it: a line of
    /// 20,000 opening brackets took twelve seconds. `GrammarSyntax` gives a
    /// line its time, which the library keeps to.
    @Test func aLineThatTakesTooLongIsNotRead() throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        let comment = c.read("/* open", after: nil).end
        let clock = ContinuousClock()
        let start = clock.now
        let read = c.read(String(repeating: "(", count: GrammarSyntax.longestLine), after: nil)
        #expect(read.tokens.isEmpty)
        #expect(c.read("x */ int a;", after: read.end).tokens.count == 1)
        #expect(c.read("*/ " + String(repeating: "(", count: GrammarSyntax.longestLine - 3), after: comment).end == comment)
        #expect(clock.now - start < .seconds(5))
    }

    /// Lines that are each quick, but leave more and more open. It is
    /// `GrammarSyntax` that does not read below them.
    @Test func belowTooMuchThatIsOpenNothingIsRead() throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        let clock = ContinuousClock()
        let start = clock.now
        var state: GrammarSyntax.State?
        var states: [GrammarSyntax.State] = []
        for _ in 0..<40 {
            state = c.read(String(repeating: "(", count: 500) + " int", after: state).end
            states.append(state!)
        }
        // The first is read, and leaves 500 open: none after it is.
        #expect(states.dropFirst().allSatisfy { $0 == states[0] })
        #expect(c.read("int a;", after: state).tokens.isEmpty)
        #expect(clock.now - start < .seconds(5))
        // Up to there it is read as ever.
        let some = c.read(String(repeating: "(", count: GrammarSyntax.mostOpen - 10), after: nil).end
        #expect(c.read("int a;", after: some).tokens.count == 1)
    }

    /// What a pattern found is read again with patterns of its own, and
    /// those may find the same again: the library went on until the stack
    /// was used up. It stops itself now, and the grammar is taken.
    @Test(arguments: [
        ##"{"match":"(x)","name":"keyword","captures":{"1":{"patterns":[{"include":"$self"}]}}}"##,
        ##"{"match":"\\w+","name":"keyword","captures":{"0":{"patterns":[{"include":"$self"}]}}}"##,
        // Twice at each, which is 2 to the power of how deep, but for the time a line has.
        ##"{"match":"(?=(x+))(x+)","name":"keyword","captures":{"1":{"patterns":[{"include":"$self"}]},"2":{"patterns":[{"include":"$self"}]}}}"##,
        // A line long: a letter less each time.
        ##"{"match":"x(.*)","name":"keyword","captures":{"1":{"patterns":[{"include":"$self"}]}}}"##,
    ])
    func aCaptureThatFindsItselfAgainEnds(_ rule: String) throws {
        let json = ##"{"scopeName":"source.t","patterns":[\##(rule)],"repository":{}}"##
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var found: [[String]] = []
        let clock = ContinuousClock()
        let start = clock.now
        // Where the stack is small, as on any thread but the main one.
        let thread = Thread {
            if let syntax = try? GrammarSyntax(json: Data(json.utf8)) {
                var state: GrammarSyntax.State?
                for line in ["x", String(repeating: "x", count: 5000), "a x"] {
                    let read = syntax.read(line, after: state)
                    state = read.end
                    found.append(read.tokens.map { "\($0.kind)" })
                }
            }
            done.signal()
        }
        thread.stackSize = 512 << 10
        thread.start()
        done.wait()
        #expect(found.count == 3 && found[0] == ["keyword"] && found[2].last == "keyword")
        #expect(clock.now - start < .seconds(5))
    }

    /// Rules written inside each other, and not by name, are as deep in the
    /// JSON, which is read on the stack before any rule is. Foundation
    /// refuses JSON over 512 deep, and `GrammarSyntax` loads on a deep stack.
    @Test(arguments: [100, 200, 250, 300, 600, 5000])
    func rulesWrittenInsideEachOtherAreTakenOrRefusedOnALittleStack(_ count: Int) {
        var rule = ##"{"match":"x","name":"keyword"}"##
        for _ in 0..<count { rule = ##"{"begin":"\\(","end":"\\)","patterns":[\##(rule)]}"## }
        let json = ##"{"scopeName":"source.t","patterns":[\##(rule)],"repository":{}}"##
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome = ""
        let thread = Thread {
            do {
                let syntax = try GrammarSyntax(json: Data(json.utf8))
                outcome = "\(syntax.read(String(repeating: "(", count: count) + "x", after: nil).tokens.count)"
            } catch {
                outcome = "refused"
            }
            done.signal()
        }
        thread.stackSize = 512 << 10
        thread.start()
        done.wait()
        // Foundation reads JSON 512 deep, and a rule inside a rule is two.
        #expect(outcome == (count <= 250 ? "1" : "refused"), "\(count): \(outcome)")
    }

    // MARK: Grammars that cannot be used

    /// Each of these ended the process when the library read with it. The
    /// library refuses them now, when it compiles the rules.
    @Test(arguments: [
        ##"{"patterns":[{"include":"#a"}],"repository":{"a":{"patterns":[{"include":"#a"}]}}}"##,
        ##"{"patterns":[{"include":"#a"}],"repository":{"a":{"patterns":[{"include":"#b"}]},"b":{"patterns":[{"match":"x"},{"include":"#a"}]}}}"##,
        ##"{"patterns":[{"include":"$self"}],"repository":{}}"##,
        ##"{"patterns":[{"include":"$base"}],"repository":{}}"##,
        ##"{"patterns":[{"begin":"\\(","end":"\\)","patterns":[{"include":"#a"}]}],"repository":{"a":{"patterns":[{"include":"#a"}]}}}"##,
        ##"{"patterns":[{"include":"#a"}],"repository":{"a":{"include":"#b"},"b":{"include":"#a"}}}"##,
        ##"{"patterns":[{"include":"#a"}],"repository":{"a":{"repository":{"b":{"patterns":[{"include":"#a"}]}},"patterns":[{"include":"#b"}]}}}"##,
        // By its own name, which is `$self`.
        ##"{"patterns":[{"include":"source.t"},{"name":"string","match":"\\(a|b\\)"}],"repository":{}}"##,
        ##"{"patterns":[{"match":"(x)","captures":{"1":{"patterns":[{"include":"#a"}]}}}],"repository":{"a":{"patterns":[{"include":"#a"}]}}}"##,
    ])
    func aGrammarThatIncludesItselfInALoopIsRefused(_ rules: String) {
        #expect(throws: GrammarError.includesItself) { try grammar(##"{"scopeName":"source.t","## + rules.dropFirst()) }
    }

    /// A rule with a pattern of its own may include itself: brackets in brackets.
    @Test(arguments: [
        ##"{"patterns":[{"include":"#p"}],"repository":{"p":{"name":"string","begin":"\\(","end":"\\)","patterns":[{"include":"#p"},{"include":"$self"}]}}}"##,
        ##"{"patterns":[{"include":"#a"}],"repository":{"a":{"patterns":[{"include":"#b"}]},"b":{"name":"string","begin":"\\(","end":"\\)","patterns":[{"include":"#a"}]}}}"##,
    ])
    func aRuleWithAPatternMayIncludeItself(_ rules: String) throws {
        let syntax = try grammar(##"{"scopeName":"source.t","## + rules.dropFirst())
        #expect(read("(a (b) c)\n(a", with: syntax).allSatisfy { !$0.isEmpty })
    }

    private func chain(_ count: Int, begins: Bool) -> String {
        let rules = (0..<count).map { index in
            let inside = index + 1 < count ? ##"{"include":"#a\##(index + 1)"}"## : ##"{"match":"x","name":"keyword"}"##
            return ##""a\##(index)":{\##(begins ? ##""begin":"\\(","end":"\\)","## : "")"patterns":[\##(inside)]}"##
        }
        return ##"{"scopeName":"source.t","patterns":[{"include":"#a0"}],"repository":{\##(rules.joined(separator: ","))}}"##
    }

    /// Without a loop too, the library goes down them on the stack: it
    /// counts how deep, and refuses past its limit.
    @Test(arguments: [false, true])
    func rulesTooDeepInEachOtherAreRefused(begins: Bool) throws {
        let most = begins ? GrammarDepthLimit.most : GrammarDepthLimit.mostLists
        #expect(throws: GrammarError.tooDeep) { try grammar(chain(5000, begins: begins)) }
        #expect(throws: GrammarError.tooDeep) { try grammar(chain(most + 10, begins: begins)) }
        let deep = try grammar(chain(most - 10, begins: begins))
        #expect(read(begins ? String(repeating: "(", count: most) + "x" : "x", with: deep) == [["keyword:x"]])
    }

    /// Rules that each list the next one twice: no loop, and not deep, but
    /// going down them goes into 2 to the power of how many there are. With
    /// 22 the library took ten seconds over the first line. It counts the
    /// lists it goes into now, and refuses past its limit.
    @Test func rulesThatListTooManyThroughEachOtherAreRefused() throws {
        func fan(_ count: Int) -> String {
            let rules = (0..<count).map { index in
                let next = index + 1 < count ? ##"{"include":"#a\##(index + 1)"}"## : ##"{"match":"x","name":"keyword"}"##
                return ##""a\##(index)":{"patterns":[\##(next),\##(next)]}"##
            }
            return ##"{"scopeName":"source.t","patterns":[{"include":"#a0"}],"repository":{\##(rules.joined(separator: ","))}}"##
        }
        let clock = ContinuousClock()
        let start = clock.now
        for count in [14, 22, 40, GrammarDepthLimit.mostLists - 2] {
            #expect(throws: GrammarError.tooWide) { try grammar(fan(count)) }
        }
        #expect(clock.now - start < .seconds(5))
        // 2 to the power of 10 is under the limit, and reads.
        let narrow = try grammar(fan(10))
        #expect(narrow.widest.lists < GrammarDepthLimit.mostListsFollowed)
        #expect(read("x", with: narrow) == [["keyword:x"]])
    }

    /// The deepest grammars that are taken, made and read where the stack is
    /// a sixteenth of the main thread's, as that of any other thread is.
    @Test func aGrammarIsMadeAndReadOnAThreadWithALittleStack() {
        let lists = chain(GrammarDepthLimit.mostLists - 2, begins: false)
        let begins = chain(GrammarDepthLimit.most - 10, begins: true)
        let c = TestGrammars.c
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var read: [Int] = []
        let thread = Thread {
            // As many brackets as the deepest rule is in, and no more than are read below.
            for (json, brackets) in [(Data(lists.utf8), 200), (Data(begins.utf8), GrammarDepthLimit.most), (c, 200)] {
                guard let syntax = try? GrammarSyntax(json: json) else { continue }
                var state: GrammarSyntax.State?
                var count = 0
                for line in ["x", String(repeating: "(", count: brackets) + "x", "int main(void) { return 0; } /* x"] {
                    let found = syntax.read(line, after: state)
                    state = found.end
                    count += found.tokens.count
                }
                read.append(count)
            }
            done.signal()
        }
        thread.stackSize = 512 << 10
        thread.start()
        done.wait()
        #expect(read.count == 3 && read.allSatisfy { $0 > 0 })
    }

    @Test func whatIsNotAGrammarIsRefused() {
        for json in [##"{"scopeName":"source.t","patterns":[{"include":"##, "", "[]", ##"{"patterns":[]}"##, ##"{"scopeName":"source.t","patterns":7}"##] {
            #expect { try grammar(json) } throws: { error in
                if case GrammarError.unreadable = error { true } else { false }
            }
        }
    }

    @Test(arguments: [
        ##"{"match":"(x","name":"keyword"}"##,
        // One that is only looked at inside brackets.
        ##"{"begin":"\\(","end":"\\)","patterns":[{"match":"[b","name":"keyword"}]}"##,
        ##"{"begin":"\\(","end":"\\)","endCaptures":{"0":{"patterns":[{"match":"a)"}]}}}"##,
        ##"{"begin":"\\(","while":"(?<n"}"##,
    ])
    func aBadPatternIsRefused(_ rule: String) {
        #expect { try grammar(##"{"scopeName":"source.t","patterns":[\##(rule)],"repository":{}}"##) } throws: { error in
            if case GrammarError.badPattern = error { true } else { false }
        }
    }

    /// An `end` that names what `begin` found is tried with something in its place.
    @Test func anEndThatNamesWhatBeginFoundIsTried() throws {
        let quoted = try grammar(
            ##"{"scopeName":"source.t","patterns":[{"begin":"(['\"])","end":"\\1{2}","name":"string"}],"repository":{}}"##)
        #expect(read("a 'b'' c", with: quoted) == [["string:'b''"]])
        #expect { try grammar(##"{"scopeName":"source.t","patterns":[{"begin":"(\\()","end":"(\\1"}],"repository":{}}"##) } throws: { error in
            if case GrammarError.badPattern = error { true } else { false }
        }
    }

    // MARK: Reading bit by bit

    private struct SeededNumbers: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    private static let source = """
        #include <stdio.h>
        #define MAX(a, b) \\
            ((a) > (b) ? (a) : (b))
        /* A block
           comment. */
        struct point { int x; int y; };
        #if 0
        int unused(void) { return 1; }
        #endif
        static const char *names[] = { "one", "t\\"wo", 'c' };
        int main(int argc, char **argv) {
            for (int i = 0; i < argc; i++) { // each
                printf("%d: %s\\n", i, argv[i]);
            }
            return MAX(argc, 0x10) + sizeof(struct point);
        }
        """

    /// After random edits, read in short slices in between, the document has
    /// what reading the same text afresh gives.
    @Test(arguments: 1...12)
    func afterRandomEditsTheTokensAreThoseOfAFreshRead(seed: Int) throws {
        let c = try GrammarSyntax(json: TestGrammars.c)
        var numbers = SeededNumbers(state: UInt64(seed))
        let pieces = ["/*", "*/", "\"", "\n", "x", "{", "}", "#define A \\\n", "'", "//", "", "\n\n", "é😀", "#if 0\n", "#endif\n", "\r\n", "("]
        for _ in 0..<25 {
            let lines = Self.source.components(separatedBy: "\n")
            let text = (0..<60).map { _ in lines.randomElement(using: &numbers)! }.joined(separator: "\n")
            let document = CodeDocument(text, syntax: .byLine(c))
            var mirror = text as NSString
            for _ in 0..<12 {
                let at = Int.random(in: 0...mirror.length, using: &numbers)
                var range = NSRange(location: at, length: min(Int.random(in: 0...40, using: &numbers), mirror.length - at))
                if mirror.length > 0 { range = mirror.rangeOfComposedCharacterSequences(for: range) }
                if Bool.random(using: &numbers) { range.length = 0 }
                let new = pieces.randomElement(using: &numbers)!
                mirror = mirror.replacingCharacters(in: range, with: new) as NSString
                document.edit(range, with: new)
                if Bool.random(using: &numbers) { _ = document.update(within: .microseconds(50)) }
            }
            while !document.isUpToDate { _ = document.update(within: .milliseconds(5)) }
            let fresh = CodeDocument(mirror as String, syntax: .byLine(c))
            while !fresh.isUpToDate { _ = fresh.update(within: .seconds(1)) }
            #expect(document.text == mirror as String)
            try #require(document.count == fresh.count)
            for line in 0..<document.count where document.tokens(of: line) != fresh.tokens(of: line) {
                Issue.record("Seed \(seed), line \(line): \(document.text(of: line).debugDescription)")
                return
            }
        }
    }

    // MARK: Other grammars

    /// Every grammar in a folder is taken, and reads: set `GRAMMARS` to one,
    /// such as Shiki's, when the library or the checks change.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GRAMMARS"] != nil))
    func everyGrammarInAFolderIsTaken() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["GRAMMARS"]!)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
        var deepest: [(Int, String)] = []
        var widest: [(Int, Int, String)] = []
        for file in files {
            let json = try Data(contentsOf: file)
            do {
                let syntax = try GrammarSyntax(json: json)
                deepest.append((syntax.deepestRules, file.lastPathComponent))
                widest.append((syntax.widest.lists, syntax.widest.patterns, file.lastPathComponent))
                _ = read(Self.source, with: syntax)
            } catch {
                Issue.record("\(file.lastPathComponent): \(error)")
            }
        }
        print("\(files.count) grammars; the deepest:", deepest.sorted { $0.0 > $1.0 }.prefix(5))
        print("the widest, by lists gone into:", widest.sorted { $0.0 > $1.0 }.prefix(5))
        print("the widest, by patterns:", widest.sorted { $0.1 > $1.1 }.prefix(5))
    }
}
