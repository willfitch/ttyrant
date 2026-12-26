import Foundation
import os
import PluginKit
import TTYrantKit

/// One run of a plugin: started by the first call, over when its process is.
///
/// Calls can be made from anywhere, the main actor too, and never block.
/// The process, its pipes, the messages and the timers are all handled on a
/// queue of the connection's own.
public final class PluginConnection: @unchecked Sendable {
    public struct Limits: Sendable {
        /// How long the plugin has to answer the greeting.
        public var start: TimeInterval = 10
        /// How long after a cancel it may stay silent before it counts as hung.
        public var silence: TimeInterval = 10
        /// How long it has to end after its input is closed, and then after being asked to.
        public var stop: TimeInterval = 1
        /// The most one message may hold.
        public var line = 16 << 20
        /// The most that may wait for it to read.
        public var queued = 16 << 20
        /// The most it may send in `junkWindow` that nobody asked for.
        public var junk = 16 << 20
        public var junkWindow: TimeInterval = 60
        /// The most of one stream that may wait to be taken.
        public var unread = 4 << 20

        public init() {}
    }

    /// What its owner hears of. Called on the connection's queue, never on the main thread.
    struct Events: Sendable {
        /// What the plugin prints as errors, and what the host has to say of it.
        var log: @Sendable (Data) -> Void = { _ in }
        /// Its process has started.
        var started: @Sendable (pid_t) -> Void = { _ in }
        /// It has answered the greeting.
        var ready: @Sendable () -> Void = {}
        /// It takes no more calls. Once, and before the calls under way fail,
        /// so that one made in answer to that already goes to the next run.
        var ended: @Sendable (PluginEnding) -> Void = { _ in }
        /// An account it asks for was kept out of something: which, and how.
        var refused: @Sendable (PluginAccount, JSON) -> Void = { _, _ in }
        /// Its process is gone.
        var exited: @Sendable (pid_t) -> Void = { _ in }
    }

    public typealias Settings = @Sendable () async -> [String: JSON]
    public typealias Accounts = @Sendable () async -> [String: JSON]

    private enum State {
        case idle, starting, ready
        case ended(PluginEnding)
    }

    public let plugin: Plugin
    private let dataFolder: URL
    private let appVersion: String
    /// The plugin's settings, asked for as it starts: a secret may have to be
    /// read first, and macOS may ask the user about that.
    private let settings: Settings
    /// The accounts its manifest asks for, as they are when this is called.
    private let accounts: Accounts
    private let limits: Limits
    private let interpreters: PluginInterpreters
    private let events: Events
    /// Asked before the plugin starts: why it must not, or nil.
    private let objection: @Sendable () -> String?

    private let queue: DispatchQueue
    private let lastID = OSAllocatedUnfairLock(initialState: 0)
    private static let greetingID = 0
    private let lastAccountsAsk = OSAllocatedUnfairLock(initialState: 0)

    // On `queue`:
    private var state = State.idle
    private var process: PluginProcess?
    /// Settings changed since it began to start, for a greeting not yet sent.
    private var newerSettings: [String: JSON]?
    /// The accounts it has, or gets with the greeting.
    private var knownAccounts: [String: JSON] = [:]
    /// Which asking they came from: one begun earlier may be answered later.
    private var accountsAsk = 0
    private var splitter: LineSplitter
    private var calls: [Int: PendingCall] = [:]
    /// Calls made before the plugin was ready, in order.
    private var held: [PendingCall] = []
    /// Calls the app gave up on and the plugin has yet to answer.
    private var canceled: [Int: DispatchWorkItem] = [:]
    private var greetingTimer: DispatchWorkItem?
    private var grace: TimeInterval
    /// When it last sent something that was asked for.
    private var lastHeard = DispatchTime.now()
    private var junkSince = DispatchTime.now()
    private var junkBytes = 0
    private var junkLines = 0
    /// Who waits for the process to be gone.
    private var onceGone: [@Sendable () -> Void] = []

    init(
        _ plugin: Plugin, dataFolder: URL, appVersion: String, limits: Limits = Limits(),
        interpreters: PluginInterpreters = .standard, objection: @escaping @Sendable () -> String? = { nil },
        settings: @escaping Settings = { [:] }, accounts: @escaping Accounts = { [:] }, events: Events = Events()
    ) {
        self.plugin = plugin
        self.limits = limits
        grace = limits.stop
        self.interpreters = interpreters
        self.events = events
        self.dataFolder = dataFolder
        self.appVersion = appVersion
        self.settings = settings
        self.accounts = accounts
        self.objection = objection
        splitter = LineSplitter(limit: limits.line)
        queue = DispatchQueue(label: "ttyrant.plugin.\(plugin.manifest.id)", qos: .utility)
    }

    deinit {
        // Nobody can ask it anything any more. One that was stopped is given its time.
        if let process, !hasEnded { queue.async { process.signal(SIGKILL) } }
    }

    // MARK: Asking

    /// Asks the plugin, starting it if need be. Canceling the task cancels
    /// the call, on both sides. Throws a `PluginError`.
    public func call(_ method: PluginMethod, _ params: JSON = [:]) async throws -> JSON {
        let call = try makeCall(method, params, isStream: false)
        return try await withTaskCancellationHandler {
            await wait(for: call)
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: call.result ?? .failure(.canceled(.unknown))) }
            }
        } onCancel: {
            giveUp(call)
        }
    }

    /// Asks for a result that comes in parts.
    public func stream(_ method: PluginMethod, _ params: JSON = [:]) throws -> PluginStream {
        PluginStream(hold: .init(call: try makeCall(method, params, isStream: true), connection: self))
    }

    private func makeCall(_ method: PluginMethod, _ params: JSON, isStream: Bool) throws -> PendingCall {
        guard plugin.manifest.declares(method.capability, for: method.role) else { throw PluginError.notDeclared }
        let id = lastID.withLock { last in
            last += 1
            return last
        }
        let call = try PendingCall(id: id, method: method, params: params, isStream: isStream)
        queue.async { self.begin(call) }
        return call
    }

    private func wait(for call: PendingCall) async {
        await withCheckedContinuation { continuation in
            queue.async { call.wait(continuation) }
        }
    }

    func nextPart(of call: PendingCall) async throws -> [JSON]? {
        try await withTaskCancellationHandler {
            await wait(for: call)
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let part = call.takePart() { return continuation.resume(returning: part) }
                    continuation.resume(with: Result { try call.result.map { _ = try $0.get() } }.map { nil })
                }
            }
        } onCancel: {
            giveUp(call)
        }
    }

    /// The caller no longer wants the answer. Does nothing for a call that is over.
    func giveUp(_ call: PendingCall) {
        queue.async {
            call.isGivenUp = true
            self.abandon(call) { .canceled($0) }
        }
    }

    /// Starts the plugin without asking it anything yet.
    func start() {
        queue.async { if case .idle = self.state { self.launch() } }
    }

    /// Tells it that its settings changed. One that has not started gets them as it does.
    func update(_ settings: [String: JSON]) {
        queue.async {
            guard !self.hasEnded else { return }
            if let process = self.process {
                let message = PluginMessage.notification(PluginMessage.settings, .object(settings))
                if let line = try? message.line() { process.send(line, for: nil) }
            } else if case .starting = self.state {
                self.newerSettings = settings
            }
        }
    }

    /// Tells it of its accounts if they are not what it was last told. A call
    /// made after this gets to the plugin after them.
    func updateAccounts() async {
        guard !plugin.manifest.accounts.isEmpty else { return }
        let ask = lastAccountsAsk.withLock { last in
            last += 1
            return last
        }
        let accounts = await accounts()
        queue.async {
            guard ask > self.accountsAsk, !self.hasEnded else { return }
            self.accountsAsk = ask
            guard accounts != self.knownAccounts else { return }
            self.knownAccounts = accounts
            let message = PluginMessage.notification(PluginMessage.accounts, .object(accounts))
            if let process = self.process, let line = try? message.line() { process.send(line, for: nil) }
        }
    }

    /// Ends the plugin: closes its input, then asks it to end, then makes it.
    /// `grace` is how long each of the first two gets.
    public func stop(grace: TimeInterval? = nil, onceGone: (@Sendable () -> Void)? = nil) {
        queue.async {
            if let grace { self.grace = grace }
            self.end(.stopped)
            guard let onceGone else { return }
            if self.process == nil { onceGone() } else { self.onceGone.append(onceGone) }
        }
    }

    // MARK: On the queue

    private func begin(_ call: PendingCall) {
        if call.isGivenUp { return call.finish(.failure(.canceled(.notSent))) }
        if case .ended(let ending) = state { return call.finish(.failure(.ended(ending, .notSent))) }
        let waiting = (process?.queuedBytes ?? 0) + held.reduce(0) { $0 + $1.line.count }
        guard waiting + call.line.count <= limits.queued else { return call.finish(.failure(.busy)) }

        calls[call.id] = call
        // Until there is a process, its settings are being read, which may wait
        // for the user: `launch` starts the time of the calls held meanwhile.
        if process != nil { restartTimer(of: call) }
        if case .ready = state {
            process?.send(call.line, for: call.id)
        } else {
            held.append(call)
            if case .idle = state { launch() }
        }
    }

    private func restartTimer(of call: PendingCall) {
        call.timer?.cancel()
        call.timer = after(call.method.timeLimit) { [weak call] connection in
            guard let call else { return }
            connection.note("\(call.method.wireName) took too long.")
            connection.abandon(call) { .timedOut($0) }
        }
    }

    private func after(_ delay: TimeInterval, _ work: @escaping (PluginConnection) -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem { [weak self] in self.map(work) }
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    /// Fails a call and sees to it that the plugin stops working on it.
    private func abandon(_ call: PendingCall, because error: (PluginError.Outcome) -> PluginError) {
        guard calls.removeValue(forKey: call.id) != nil else { return }
        guard !takeBack(call) else { return call.finish(.failure(error(.notSent))) }
        call.finish(.failure(error(call.method.changes ? .unknown : .nothingChanged)))

        if let line = try? PluginMessage.notification(PluginMessage.cancel, ["id": .integer(call.id)]).line() {
            process?.send(line, for: nil)
        }
        let asked = DispatchTime.now()
        canceled[call.id] = after(limits.silence) { connection in
            guard connection.canceled.removeValue(forKey: call.id) != nil else { return }
            if connection.lastHeard < asked {
                connection.end(.hung)
            } else {
                connection.note("\(call.method.wireName) was canceled, and the plugin never said it stopped.")
            }
        }
    }

    /// Whether the plugin has not been sent any of the call, which it then never is.
    private func takeBack(_ call: PendingCall) -> Bool {
        if let index = held.firstIndex(where: { $0 === call }) {
            held.remove(at: index)
            return true
        }
        return process?.withdraw(call.id) ?? true
    }

    private func launch() {
        state = .starting
        Task { [weak self, settings, queue] in
            let settings = await settings()
            await self?.updateAccounts()
            queue.async { [weak self] in self?.launch(with: settings) }
        }
    }

    private func launch(with settings: [String: JSON]) {
        // It may have been stopped meanwhile.
        guard case .starting = state, process == nil else { return }
        // Last thing before it starts: reading the settings may have taken a while.
        if let reason = objection() { return end(.unfit(reason)) }
        do {
            let greeting = PluginGreeting(
                api: plugin.manifest.api, app: appVersion, dataFolder: dataFolder.path,
                settings: newerSettings ?? settings, accounts: knownAccounts)
            let command = try plugin.command(interpreters: interpreters)
            try PrivateFiles.createFolder(at: dataFolder)
            let process = try PluginProcess(
                command: command, environment: Self.environment(), directory: plugin.folder.path, queue: queue,
                onOutput: { [weak self] in self?.received($0) },
                onErrors: { [events] in events.log($0) },
                onExit: { [weak self, events] exit, pid in
                    self?.exited(exit)
                    events.exited(pid)
                })
            self.process = process
            for call in held { restartTimer(of: call) }
            events.started(process.pid)
            process.send(
                try PluginMessage.request(Self.greetingID, PluginMessage.initialize, JSON(encoding: greeting)).line(),
                for: nil)
        } catch let problem as PluginManifest.Problem {
            return end(.unfit(problem.description))
        } catch let failure as PluginProcess.LaunchError {
            return end(.unfit("It could not be started: \(String(cString: strerror(failure.code)))."))
        } catch {
            return end(.unfit("It could not be started: \(error.localizedDescription)"))
        }
        greetingTimer = after(limits.start) { connection in
            connection.note("It did not answer the greeting in time.")
            connection.end(.hung)
        }
    }

    /// The app's own, without what TTYrant sets for the shells in its panes.
    private static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TTYRANT_") }
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        return environment
    }

    private func received(_ bytes: Data) {
        guard !hasEnded else { return }
        do {
            for line in try splitter.add(bytes) where !hasEnded { received(line: line) }
        } catch {
            note("It sent a message of more than \(limits.line) bytes.")
            end(.flooded)
        }
    }

    private var hasEnded: Bool {
        if case .ended = state { true } else { false }
    }

    private func received(line: Data) {
        // The first byte tells most junk apart without the cost of parsing it.
        guard line.first == UInt8(ascii: "{"), let message = PluginMessage(line: line) else { return junk(line) }
        if message.method == PluginMessage.stream {
            guard let id = message.params?["id"]?.integer, let call = calls[id], call.isStream,
                case .array(let items) = message.params?["items"]
            else { return junk(line) }
            lastHeard = .now()
            guard call.unreadBytes + line.count <= limits.unread else { return abandon(call) { .tooFarBehind($0) } }
            restartTimer(of: call)
            call.add(items, bytes: line.count)
        } else if message.method == PluginMessage.refused {
            guard let account = message.params?["account"]?.text.flatMap(PluginAccount.init(rawValue:)),
                plugin.manifest.accounts.contains(account), let refusal = message.params?["refusal"]
            else { return junk(line) }
            events.refused(account, refusal)
        } else if message.method == nil, let id = message.id {
            if id == Self.greetingID, case .starting = state {
                greeted(message)
            } else if let call = calls.removeValue(forKey: id) {
                lastHeard = .now()
                call.finish(
                    message.error.map { .failure(.refused(code: $0.code, message: $0.message)) }
                        ?? .success(message.result ?? .null))
            } else if let timer = canceled.removeValue(forKey: id) {
                lastHeard = .now()
                timer.cancel()
            } else {
                junk(line)
            }
        } else {
            junk(line)
        }
    }

    private func greeted(_ message: PluginMessage) {
        greetingTimer?.cancel()
        if let error = message.error { return end(.unfit("It would not start: \(error.message)")) }
        guard let introduction = try? message.result?.decoded(as: PluginIntroduction.self) else {
            return end(.unfit("It did not say what it is."))
        }
        guard introduction.id == plugin.manifest.id else {
            return end(.unfit("Its program says it is \(introduction.id), not \(plugin.manifest.id)."))
        }
        guard introduction.api == plugin.manifest.api else {
            return end(.unfit("Its program is for version \(introduction.api) of the plugin API, not \(plugin.manifest.api)."))
        }
        state = .ready
        events.ready()
        lastHeard = .now()
        for call in held { process?.send(call.line, for: call.id) }
        held = []
    }

    /// Something nobody asked for, such as a line a library printed. A
    /// little is only logged.
    private func junk(_ line: Data) {
        if DispatchTime.now() > junkSince + limits.junkWindow {
            junkSince = .now()
            junkBytes = 0
            junkLines = 0
        }
        // Short lines cost more than their bytes, and empty ones have to add up too.
        junkBytes += max(line.count, 64)
        junkLines += 1
        if junkLines <= 20 { note("Ignored: \(String(decoding: line.prefix(200), as: UTF8.self))") }
        if junkBytes > limits.junk {
            note("It sent more than \(limits.junk) bytes that nobody asked for.")
            end(.flooded)
        }
    }

    private func note(_ text: String) {
        events.log(Data("[TTYrant] \(text)\n".utf8))
    }

    private func exited(_ exit: PluginProcess.Exit) {
        switch exit {
        case .code(let code): end(.exited(code: code))
        case .signal(let number): end(.killed(signal: number))
        }
        process = nil
        for tell in onceGone { tell() }
        onceGone = []
    }

    private func end(_ ending: PluginEnding) {
        guard !hasEnded else { return }
        state = .ended(ending)
        events.ended(ending)
        greetingTimer?.cancel()
        for timer in canceled.values { timer.cancel() }
        canceled = [:]
        for call in calls.values {
            let outcome: PluginError.Outcome =
                takeBack(call) ? .notSent : call.method.changes ? .unknown : .nothingChanged
            call.finish(.failure(.ended(ending, outcome)))
        }
        calls = [:]
        held = []
        if let process {
            if ending == .stopped {
                process.closeInput()
                // They hold the process, not the connection, which may be gone by then.
                queue.asyncAfter(deadline: .now() + grace) { process.signal(SIGTERM) }
                queue.asyncAfter(deadline: .now() + 2 * grace) { process.signal(SIGKILL) }
            } else {
                process.signal(SIGKILL)
            }
        }
    }
}
