import Foundation
import os
import ShikiCore
import TTYrantKit

/// Why a grammar is not used.
public enum GrammarError: Error, Equatable, CustomStringConvertible {
    /// Not JSON, or not a grammar.
    case unreadable(String)
    /// Its rules go deeper into each other than any real grammar's.
    case tooDeep
    /// A rule lists more rules, through those it lists, than any real grammar's.
    case tooWide
    /// A rule that only lists others is in its own list, by whatever way.
    case includesItself
    case badPattern(String)

    public var description: String {
        switch self {
        case .unreadable(let reason): "it cannot be read: \(reason)"
        case .tooDeep: "its rules go too deep into each other"
        case .tooWide: "a rule of it lists too many others"
        case .includesItself: "a rule of it includes itself in a loop"
        case .badPattern(let reason): "a pattern of it is wrong: \(reason)"
        }
    }
}

/// A language read with a TextMate grammar, a line at a time. This file is
/// the only one that names the library that does it.
///
/// It is made and used on one thread: the library keeps what it has worked
/// out of a grammar, and that is not safe from two.
public final class GrammarSyntax: LineSyntax {
    /// What a line leaves open for the next one.
    public struct State: Equatable {
        fileprivate enum Kind {
            /// Nothing was read yet.
            case start
            case open(StateStackImpl)
        }

        fileprivate let kind: Kind

        public static func == (one: State, other: State) -> Bool {
            switch (one.kind, other.kind) {
            case (.start, .start): true
            case (.open(let one), .open(let other)): one.equals(other)
            default: false
            }
        }
    }

    /// A longer line is not read, as one such line can take seconds: it has
    /// no tokens, and leaves open what the line before it did.
    public static let longestLine = 20_000
    /// A line that takes longer is not read either, in milliseconds. What a
    /// line costs grows with how much is open in it, so a line of nothing
    /// but opening brackets takes seconds.
    public static let longestRead = 200
    /// Past this many things open, the lines below are not read: each would
    /// be slow, and no real text is there.
    public static let mostOpen = 256

    private static let log = Logger(subsystem: "com.ttyrant.TTYrant", category: "grammars")

    private let grammar: Grammar
    /// It has the grammar, which only points back to it.
    private let registry: TextMateRegistry
    /// How deep its rules are in each other, of `GrammarDepthLimit.most`.
    public var deepestRules: Int { grammar.deepestRulesInside }
    /// The most lists that going down one of its rules goes into, and the
    /// most patterns that gives.
    public var widest: (lists: Int, patterns: Int) { (grammar.mostListsFollowed, grammar.widestList) }
    private var kinds: [String: ScopeKind] = [:]
    private var hasLogged = false

    /// Throws a `GrammarError` for a grammar that cannot be used: every
    /// pattern is tried, and the library compiles every rule.
    public init(json: Data) throws {
        // The decoding, the patterns and the compiling all go down the rules
        // on the stack: on one of a known size, whatever thread this is.
        (grammar, registry) = try Self.onDeepStack { try Self.load(json) }.get()
    }

    private static func load(_ json: Data) throws -> (Grammar, TextMateRegistry) {
        let raw: RawGrammar
        let registry: TextMateRegistry
        do {
            // Foundation reads JSON 512 deep, and throws past that.
            raw = try RawGrammar.decodePreservingKeyOrder(from: json)
            registry = TextMateRegistry(theme: try Theme.createFromParsedTheme([]))
        } catch {
            throw GrammarError.unreadable(String(describing: error))
        }
        try tryPatterns(of: raw)
        registry.addGrammar(raw)
        guard let grammar = registry.grammarForScopeName(raw.scopeName) else {
            throw GrammarError.unreadable("no grammar for \(raw.scopeName)")
        }
        do {
            // Compiles every rule, and throws for what would end the process
            // when read with: `Vendor/shiki-swift/VENDORED.md`.
            try grammar.prepareForTokenization()
        } catch TextMateRuleError.includeLoop {
            throw GrammarError.includesItself
        } catch TextMateRuleError.rulesTooDeep, TextMateRuleError.listsTooDeep {
            throw GrammarError.tooDeep
        } catch TextMateRuleError.listsTooWide {
            throw GrammarError.tooWide
        } catch {
            throw GrammarError.unreadable(String(describing: error))
        }
        return (grammar, registry)
    }

    private final class Made<Value>: @unchecked Sendable {
        var result: Result<Value, Error>?
    }

    /// Runs `work` on a thread with the stack the limits were measured on,
    /// and waits for it.
    private static func onDeepStack<Value>(_ work: @escaping () throws -> Value) -> Result<Value, Error> {
        let made = Made<Value>()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            made.result = Result { try work() }
            done.signal()
        }
        thread.stackSize = GrammarDepthLimit.stack
        thread.start()
        done.wait()
        return made.result!
    }

    // MARK: What cannot be used

    /// Compiles every pattern once, so that a wrong one is found now and not
    /// in the middle of a text.
    private static func tryPatterns(of grammar: RawGrammar) throws {
        func attempt(_ pattern: String?, canRefer: Bool = false) throws {
            guard let pattern else { return }
            let source = RegExpSource(pattern, ruleID: -1)
            var text = source.source
            // What it names of its `begin` is put in when that has matched,
            // as plain text: any text shows whether the rest is right.
            if canRefer, source.hasBackReferences {
                text = source.resolveBackReferences(
                    lineText: "x", captureIndices: [OnigCaptureIndex](repeating: OnigCaptureIndex(start: 0, end: 1), count: 100))
            }
            do {
                _ = try OnigScanner(patterns: [text])
            } catch {
                throw GrammarError.badPattern(String(describing: error))
            }
        }
        func walk(_ rule: RawRule) throws {
            try attempt(rule.match)
            try attempt(rule.begin)
            try attempt(rule.end, canRefer: true)
            try attempt(rule.whilePattern, canRefer: true)
            for part in rule.patterns ?? [] { try walk(part) }
            for group in [rule.repository, rule.captures, rule.beginCaptures, rule.endCaptures, rule.whileCaptures] {
                for (_, part) in group ?? [:] { try walk(part) }
            }
        }
        for rule in grammar.patterns { try walk(rule) }
        for (_, rule) in grammar.repository { try walk(rule) }
        for (_, rule) in grammar.injections ?? [:] { try walk(rule) }
    }

    // MARK: Reading

    public func read(_ line: String, after state: State?) -> (tokens: [CodeToken], end: State) {
        let before = state ?? State(kind: .start)
        let length = line.utf16.count
        guard length <= Self.longestLine else { return ([], before) }
        var stack: StateStackImpl?
        if case .open(let open) = before.kind { stack = open }
        if let stack, stack.depth > Self.mostOpen { return ([], before) }
        let result: TokenizeLineResult
        do {
            result = try grammar.tokenizeLine(line, previousState: stack, timeLimit: Self.longestRead)
        } catch {
            // The library found its own state wrong: a search does not
            // throw, it finds nothing. The line stays plain, as one too long does.
            if !hasLogged {
                hasLogged = true
                Self.log.error("A grammar could not read a line, which stays plain: \(String(describing: error), privacy: .public)")
            }
            return ([], before)
        }
        // It gave up in the middle: as a line too long.
        guard !result.stoppedEarly else { return ([], before) }
        var tokens: [CodeToken] = []
        var last: (kind: CodeToken.Kind, range: NSRange)?
        for token in result.tokens where token.startIndex < length {
            let range = NSRange(location: token.startIndex, length: min(token.endIndex, length) - token.startIndex)
            guard range.length > 0, let kind = kind(of: token.scopes, at: range.location, in: line) else { continue }
            // A string comes in pieces, its quotes apart from what is between them.
            if let open = last, open.kind == kind, NSMaxRange(open.range) == range.location {
                last = (kind, NSRange(location: open.range.location, length: open.range.length + range.length))
            } else {
                if let last { tokens.append(CodeToken(kind: last.kind, range: last.range)) }
                last = (kind, range)
            }
        }
        if let last { tokens.append(CodeToken(kind: last.kind, range: last.range)) }
        return (tokens, State(kind: .open(result.ruleStack)))
    }

    // MARK: What a scope is to us

    /// What a token is, from the scopes it is in: the innermost one that says
    /// something decides, but anything in a comment is comment.
    private func kind(of scopes: [String], at location: Int, in line: String) -> CodeToken.Kind? {
        var found: CodeToken.Kind?
        var isDecided = false
        for (depth, scope) in scopes.enumerated().reversed() {
            let known: ScopeKind
            if let kept = kinds[scope] {
                known = kept
            } else {
                known = ScopeKind(scope)
                kinds[scope] = known
            }
            switch known {
            case .comment: return .comment
            case .nothing: continue
            case _ where isDecided: continue
            case .kind(let kind): found = kind
            case .operator:
                // `sizeof` and `instanceof` are words, and `+` is not colored.
                let unit = (line as NSString).character(at: location)
                found = (65...90).contains(unit) || (97...122).contains(unit) ? .keyword : nil
            case .code: break
            // The language itself, at the bottom, says nothing.
            case .language where depth == 0: continue
            case .language: break
            }
            isDecided = true
        }
        return found
    }
}

/// What a scope's name says, by how TextMate grammars name them.
private enum ScopeKind: Equatable {
    case kind(CodeToken.Kind)
    case comment
    /// A keyword if it is a word.
    case `operator`
    /// Code inside a string, which is not string.
    case code
    /// A language, which is code where it is inside another.
    case language
    case nothing

    /// The first that fits: a name, or the start of one up to a dot.
    private static let table: [(String, ScopeKind)] = [
        ("comment", .comment),
        ("string", .kind(.string)),
        ("constant.character", .kind(.string)),
        ("constant.numeric", .kind(.number)),
        ("constant.language", .kind(.keyword)),
        ("constant", .kind(.number)),
        ("variable.language", .kind(.keyword)),
        ("keyword.operator", .operator),
        // The `0x` and the `f` of a number, which are number.
        ("keyword.other.unit", .kind(.number)),
        ("keyword", .kind(.keyword)),
        ("storage.type", .kind(.typeName)),
        ("storage", .kind(.keyword)),
        ("entity.name.type", .kind(.typeName)),
        ("support.type", .kind(.typeName)),
        ("entity.name.function", .kind(.command)),
        ("support.function", .kind(.command)),
        ("meta.embedded", .code),
        ("meta.interpolation", .code),
        ("source", .language),
    ]

    init(_ scope: String) {
        self = Self.table.first { scope == $0.0 || scope.hasPrefix($0.0 + ".") }?.1 ?? .nothing
    }
}

/// What the library takes of rules inside each other, and the stack a
/// grammar is loaded on. The library compiles a rule inside a rule by calling
/// itself, and decodes the JSON so too.
public enum GrammarDepthLimit {
    /// Shiki's 260 grammars go 41 deep at most.
    public static let most = RuleFactory.mostRulesInside
    /// Rules that only list others, which the library goes down on the stack
    /// each time it reads, on any thread. Shiki's grammars have 11 at most.
    public static let mostLists = RegExpSourceList.mostLists
    /// On this the library gave out between 1,000 and 1,500 rules in a debug
    /// build, and between 4,000 and 5,000 in a release build.
    static let stack = 8 << 20
    /// The lists that going down one rule may go into. Shiki's grammars go
    /// into 139 at most.
    public static let mostListsFollowed = RegExpSourceList.mostListsFollowed
}
