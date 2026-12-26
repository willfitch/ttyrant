import Foundation
import os

/// Asks GitHub's GraphQL API, as the user whose token it is given.
public struct GitHubClient: Sendable {
    private let api: URL
    private let session: URLSession
    private let token: @Sendable () async -> String?
    private let fallback: @Sendable () async -> String?
    private let onRefused: @Sendable (GitHubRefusal) -> Void
    /// What GitHub lets be asked; nil when nobody keeps count.
    public let budget: GitHubBudget?
    private let pairs = TokenPairs()

    /// `token` is asked at each request, as a renewed one ends the one before.
    /// `fallback` gives that of another sign-in, tried when an organization
    /// refuses the first, and only if both are the same user's. While `budget`
    /// is used up nothing is sent, and `GitHubError.limited` is thrown.
    /// `onRefused` hears of each refusal of the first, also when the other got the answer.
    public init(
        api: URL = URL(string: "https://api.github.com")!, session: URLSession = GitHubClient.session,
        token: @escaping @Sendable () async -> String?, fallback: @escaping @Sendable () async -> String? = { nil },
        budget: GitHubBudget? = nil, onRefused: @escaping @Sendable (GitHubRefusal) -> Void = { _ in }
    ) {
        self.api = api
        self.session = session
        self.token = token
        self.fallback = fallback
        self.budget = budget
        self.onRefused = onRefused
    }

    public static let session = URLSession(configuration: configuration)

    /// Keeps nothing on disk: answers have private code and issues in them.
    package static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        return configuration
    }

    /// The `data` of the answer. Throws a `GitHubError`, or a
    /// `CancellationError`. With `takesPart`, what GitHub did give is taken
    /// when it held back the rest, such as from a search over many repositories.
    public func query<Answer: Decodable>(
        _ query: String, _ variables: [String: String] = [:], numbers: [String: Int] = [:], takesPart: Bool = false,
        as type: Answer.Type = Answer.self
    ) async throws -> Answer {
        let body = try JSONEncoder().encode(Question(query: query, texts: variables, numbers: numbers))
        let (reply, used): (Reply<Answer>, String) = try await ask(body)
        guard let error = reply.error else { return try reply.whole() }
        if case .refused(let refusal) = error {
            onRefused(refusal.from(variables["owner"]))
            if let other = try await second(body, insteadOf: used, as: type) { return try other.whole() }
        }
        if takesPart, let answer = reply.answer { return answer }
        throw error
    }

    /// One of several things asked for in one query: a field of the query with
    /// what is wanted of it, and the variables it names, each a `String!` or an `Int!`.
    public struct Part: Sendable {
        var field: String
        var texts: [String: String]
        var numbers: [String: Int]

        public init(_ field: String, _ texts: [String: String] = [:], numbers: [String: Int] = [:]) {
            self.field = field
            self.texts = texts
            self.numbers = numbers
        }
    }

    /// Asks for all the parts in one query, and gives each one's answer in the
    /// same order: trouble with one is not the others'. `fragments` are what
    /// the parts share, left out when none of these uses them. Throws as `query`
    /// does when there is no answer at all, but a refusal only when the parts
    /// have several owners: one owner's is that of each part.
    public func batch<Answer: Decodable>(
        _ parts: [Part], fragments: String = "", as type: Answer.Type = Answer.self
    ) async throws -> [Result<Answer, GitHubError>] {
        guard !parts.isEmpty else { return [] }
        let (reply, used): (Reply<Parts<Answer>>, String) = try await ask(try Self.body(parts, fragments))
        var found: [Result<Answer, GitHubError>]
        let refused: [Int]
        if reply.answer == nil, case .refused(let refusal) = reply.error {
            let hasOneOwner = Set(parts.map { $0.texts["owner"]?.lowercased() }).count == 1
            // Of several owners, it is not known here whose refusal it is.
            if refusal.organization != nil || hasOneOwner { onRefused(refusal.from(parts[0].texts["owner"])) }
            guard hasOneOwner else { throw GitHubError.refused(refusal) }
            found = parts.map { _ in .failure(.refused(refusal)) }
            refused = Array(parts.indices)
        } else {
            found = try Self.results(of: reply, count: parts.count)
            refused = found.indices.filter { index in
                guard case .failure(.refused(let refusal)) = found[index] else { return false }
                onRefused(refusal.from(parts[index].texts["owner"]))
                return true
            }
        }
        guard !refused.isEmpty, let other = try await other(than: used) else { return found }
        do {
            let again: Reply<Parts<Answer>> = try await send(try Self.body(refused.map { parts[$0] }, fragments), other)
            for (index, result) in zip(refused, try Self.results(of: again, count: refused.count)) {
                // With access, that something is not there is an answer.
                switch result {
                case .success, .failure(.notFound): found[index] = result
                case .failure: break
                }
            }
        } catch is GitHubError {}
        return found
    }

    /// The parts by the names `p0`, `p1` and so on, their variables numbered too.
    private static func body(_ parts: [Part], _ fragments: String) throws -> Data {
        var question = Question(query: "", texts: [:], numbers: [:])
        var fields = "", variables: [String] = []
        for (index, part) in parts.enumerated() {
            fields += "p\(index): \(part.field.replacing(/\$([A-Za-z]+)/) { "$\($0.output.1)\(index)" })\n"
            for (name, text) in part.texts {
                question.texts["\(name)\(index)"] = text
                variables.append("$\(name)\(index): String!")
            }
            for (name, number) in part.numbers {
                question.numbers["\(name)\(index)"] = number
                variables.append("$\(name)\(index): Int!")
            }
        }
        // GitHub refuses a query with a fragment that nothing in it uses. `... on` is none.
        let isShared = parts.contains { $0.field.contains(/\.\.\.[A-Za-z]/) }
        question.query = "query(\(variables.sorted().joined(separator: ", "))) {\n\(fields)}\n\(isShared ? fragments : "")"
        return try JSONEncoder().encode(question)
    }

    private static func results<Answer>(of reply: Reply<Parts<Answer>>, count: Int) throws -> [Result<Answer, GitHubError>] {
        // Trouble with none of the parts is trouble with them all.
        guard let answer = reply.answer else { throw reply.error ?? .notUnderstood }
        return (0..<count).map { index in
            if let error = reply.parts["p\(index)"] { return .failure(error) }
            if let part = answer.parts["p\(index)"] { return .success(part) }
            return .failure(reply.common ?? .notUnderstood)
        }
    }

    /// The answers there are, by the parts' names.
    private struct Parts<Answer: Decodable>: Decodable {
        struct Part: Decodable {
            var answer: Answer?
            init(from decoder: any Decoder) { answer = try? Answer(from: decoder) }
        }
        var parts: [String: Answer]

        init(from decoder: any Decoder) throws {
            parts = try [String: Part?](from: decoder).compactMapValues { $0?.answer }
        }
    }

    /// What GitHub answered: all that was asked for, a part of it with an error, or only the error.
    private struct Reply<Answer> {
        var answer: Answer?
        var error: GitHubError?
        /// The first error of each part of a batch, by its name.
        var parts: [String: GitHubError] = [:]
        /// The first error that names no part.
        var common: GitHubError?

        func whole() throws -> Answer {
            guard error == nil, let answer else { throw error ?? .notUnderstood }
            return answer
        }
    }

    /// The reply, and the token it was given to.
    private func ask<Answer: Decodable>(_ body: Data) async throws -> (Reply<Answer>, String) {
        guard let first = await token() else { throw GitHubError.signedOut }
        let reply: Reply<Answer> = try await send(body, first)
        // It may have been renewed while this was on its way.
        guard reply.error == .signedOut, let second = await token(), second != first else { return (reply, first) }
        return (try await send(body, second), second)
    }

    /// What the other sign-in gets; nil when there is none, when it is not
    /// known to be the same user's, and when it does no better.
    private func second<Answer: Decodable>(
        _ body: Data, insteadOf refused: String, as type: Answer.Type
    ) async throws -> Reply<Answer>? {
        guard let other = try await other(than: refused) else { return nil }
        let reply: Reply<Answer>
        do {
            reply = try await send(body, other)
        } catch is GitHubError {
            return nil
        }
        // With access, that something is not there is an answer.
        return reply.error == nil || reply.error == .notFound ? reply : nil
    }

    /// The other sign-in's token, when it is the same user's.
    private func other(than refused: String) async throws -> String? {
        guard let other = await fallback(), other != refused else { return nil }
        if let isSame = pairs.isSameUser(refused, other) { return isSame ? other : nil }
        async let ours = user(of: refused)
        async let theirs = user(of: other)
        guard let one = try await ours, let two = try await theirs else { return nil }
        pairs.note(refused, other, isSameUser: one == two)
        return one == two ? other : nil
    }

    /// Whether the two tokens last compared are one user's, so that it is not
    /// asked at each refusal.
    private final class TokenPairs: Sendable {
        private let last = OSAllocatedUnfairLock<(tokens: [String], isSame: Bool)?>(initialState: nil)

        func isSameUser(_ one: String, _ two: String) -> Bool? {
            last.withLock { $0?.tokens == [one, two] ? $0?.isSame : nil }
        }

        func note(_ one: String, _ two: String, isSameUser: Bool) { last.withLock { $0 = ([one, two], isSameUser) } }
    }

    /// Whose token it is; nil when that cannot be found out.
    private func user(of token: String) async throws -> String? {
        struct Answer: Decodable {
            struct Viewer: Decodable { var id: String }
            var viewer: Viewer
        }
        let body = try JSONEncoder().encode(Question(query: "{ viewer { id } }", texts: [:], numbers: [:]))
        do {
            let reply: Reply<Answer> = try await send(body, token)
            return reply.answer?.viewer.id
        } catch is GitHubError {
            return nil
        }
    }

    private struct Question: Encodable {
        var query: String
        var texts: [String: String]
        var numbers: [String: Int]

        enum Key: String, CodingKey { case query, variables }

        struct Name: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(query, forKey: .query)
            var variables = fields.nestedContainer(keyedBy: Name.self, forKey: .variables)
            for (name, text) in texts { try variables.encode(text, forKey: Name(stringValue: name)) }
            for (name, number) in numbers { try variables.encode(number, forKey: Name(stringValue: name)) }
        }
    }

    private struct Problem: Decodable {
        var type: String?
        var message: String?
        /// The field it is about: names, and numbers in lists.
        var path: [Step]?

        struct Step: Decodable {
            var name: String?
            init(from decoder: any Decoder) throws { name = try? decoder.singleValueContainer().decode(String.self) }
        }
    }

    private struct Problems: Decodable {
        var errors: [Problem]?
        /// What GitHub says without an answer to the query.
        var message: String?
    }

    private struct Envelope<Answer: Decodable>: Decodable { var data: Answer }

    private func send<Answer: Decodable>(_ body: Data, _ token: String) async throws -> Reply<Answer> {
        if budget?.pause() != nil { throw GitHubError.limited }
        var request = URLRequest(url: api.appending(path: "graphql"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await load(request)

        let app = response.value(forHTTPHeaderField: "X-OAuth-Client-Id")
        let problems = try? JSONDecoder().decode(Problems.self, from: data)
        guard response.statusCode == 200 else {
            let error = Self.error(status: response.statusCode, response, message: problems?.message ?? "", app: app)
            budget?.note(response, isLimited: error == .limited)
            return Reply(error: error)
        }
        let answer = try? JSONDecoder().decode(Envelope<Answer>.self, from: data).data
        let error = problems?.errors?.first.map { Self.error($0, app: app) }
        var parts: [String: GitHubError] = [:]
        for problem in problems?.errors ?? [] {
            if let name = problem.path?.first?.name, parts[name] == nil { parts[name] = Self.error(problem, app: app) }
        }
        let common = problems?.errors?.first { $0.path?.first?.name == nil }.map { Self.error($0, app: app) }
        budget?.note(response, isLimited: error == .limited)
        return Reply(answer: answer, error: error ?? (answer == nil ? .notUnderstood : nil), parts: parts, common: common)
    }

    private static func error(status: Int, _ response: HTTPURLResponse, message: String, app: String?) -> GitHubError {
        switch status {
        case 401: return .signedOut
        case 403, 429:
            if let refusal = GitHubRefusal(message: message, app: app) { return .refused(refusal) }
            let isLimit = status == 429 || response.value(forHTTPHeaderField: "Retry-After") != nil
                || response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
                || message.localizedCaseInsensitiveContains("rate limit")
            return isLimit ? .limited : .other(message)
        case 500...: return .unreachable
        default: return .other(message)
        }
    }

    private static func error(_ problem: Problem, app: String?) -> GitHubError {
        let message = problem.message ?? ""
        if let refusal = GitHubRefusal(message: message, app: app) { return .refused(refusal) }
        switch problem.type {
        case "NOT_FOUND": return .notFound
        case let type? where type.hasPrefix("RATE_LIMIT"): return .limited
        default: return .other(message)
        }
    }

    private func load(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw GitHubError.unreachable }
            return (data, response)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GitHubError.unreachable
        }
    }
}
