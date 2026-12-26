import Foundation

/// A plugin's side of the conversation, for plugins written in Swift: reads
/// the app's messages, runs a handler for each call and sends the answers.
public final class PluginServer: @unchecked Sendable {
    /// Answers one call. Canceling the call cancels the task it runs in.
    public typealias Handler = @Sendable (_ params: JSON, _ call: Call) async throws -> JSON

    /// An error for the app to show.
    public struct Refusal: Error {
        public var code: Int
        public var message: String

        public init(code: Int = 1, _ message: String) {
            self.code = code
            self.message = message
        }
    }

    /// The call a handler is answering.
    public struct Call: Sendable {
        let id: Int
        let server: PluginServer
        /// The plugin's own folder, as the app named it.
        public var dataFolder: String { server.dataFolder }
        /// What the user set, as it is now, by the ids in the plugin's manifest.
        public var settings: JSON { server.settings }
        /// The token of an account the manifest asks for, as it is now: a call
        /// that takes long asks again, as a renewed one ends the one before.
        /// Nil when the user is not signed in.
        public func token(for account: String) -> String? { server.accounts[account]?["token"]?.text }

        /// The token of another sign-in, for when the first is refused. It may be another user's.
        public func fallbackToken(for account: String) -> String? { server.accounts[account]?["fallbackToken"]?.text }

        /// Tells the app that the account's first token was refused, for Settings to say so.
        public func refused(_ account: String, _ refusal: JSON) {
            server.write(.notification(PluginMessage.refused, ["account": .string(account), "refusal": refusal]))
        }

        /// Sends part of the result ahead of the answer.
        public func send(_ items: [JSON]) {
            server.write(.notification(PluginMessage.stream, ["id": .integer(id), "items": .array(items)]))
        }
    }

    private let id: String
    private let version: String?
    private let handlers: [String: Handler]
    private let lock = NSLock()
    private let output = NSLock()
    private var running: [Int: Task<Void, Never>] = [:]
    private var folder = ""
    private var values: JSON = [:]
    private var signIns: JSON = [:]

    /// Without a version it answers with the app's, as the plugins that come with the app do.
    public init(id: String, version: String? = nil, handlers: [String: Handler]) {
        self.id = id
        self.version = version
        self.handlers = handlers
    }

    var dataFolder: String { lock.withLock { folder } }
    var settings: JSON { lock.withLock { values } }
    var accounts: JSON { lock.withLock { signIns } }

    /// Answers calls until the app closes the plugin's input, then exits.
    public func run() -> Never {
        while let line = readLine(strippingNewline: true) {
            guard let message = PluginMessage(line: Data(line.utf8)), let method = message.method else { continue }
            let params = message.params ?? .null
            if let id = message.id {
                answer(id, method, params)
            } else if method == PluginMessage.cancel, let id = params["id"]?.integer {
                lock.withLock { running[id] }?.cancel()
            } else if method == PluginMessage.settings {
                lock.withLock { values = params }
            } else if method == PluginMessage.accounts {
                lock.withLock { signIns = params }
            }
        }
        exit(0)
    }

    private func answer(_ call: Int, _ method: String, _ params: JSON) {
        if method == PluginMessage.initialize {
            lock.withLock {
                folder = params["dataFolder"]?.text ?? ""
                values = params["settings"] ?? [:]
                signIns = params["accounts"] ?? [:]
            }
            let introduction = PluginIntroduction(
                api: PluginAPI.version, id: id, version: version ?? params["app"]?.text ?? "0.0.0")
            if let result = try? JSON(encoding: introduction) { write(.answer(call, result)) }
            return
        }
        guard let handler = handlers[method] else {
            write(.failure(call, .init(code: PluginMessage.methodNotFoundCode, message: "There is no method \(method).")))
            return
        }
        // Under the lock, so that the task cannot end before it is noted.
        lock.withLock {
            running[call] = Task.detached { [self] in
                let answer: PluginMessage
                do {
                    answer = .answer(call, try await handler(params, Call(id: call, server: self)))
                } catch let refusal as Refusal {
                    answer = .failure(call, .init(code: refusal.code, message: refusal.message))
                } catch is CancellationError {
                    answer = .failure(call, .init(code: PluginMessage.canceledCode, message: "Canceled"))
                } catch {
                    answer = .failure(call, .init(code: PluginMessage.internalErrorCode, message: "\(error)"))
                }
                lock.withLock { running[call] = nil }
                write(answer)
            }
        }
    }

    private func write(_ message: PluginMessage) {
        guard let line = try? message.line() else { return }
        // One at a time, so that two answers never mix.
        output.withLock { try? FileHandle.standardOutput.write(contentsOf: line) }
    }
}
