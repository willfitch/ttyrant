import AppKit
import Observation
import PluginHost
import PluginKit
import SettingFields
import TTYrantKit

/// The plugins there are, whether each is on, and how it is doing.
@MainActor
@Observable
final class PluginStore {
    /// A plugin's row in Settings.
    @MainActor
    @Observable
    final class Entry: Identifiable {
        /// The name of its folder, which a plugin with a broken manifest has too.
        nonisolated let id: String
        /// Nil when its manifest cannot be used; `problem` says why.
        let supervisor: PluginSupervisor?
        let problem: String?
        /// Whether the user installed it from a file, and so can remove it.
        fileprivate(set) var isInstalled = false
        /// Whether it came with the app, which is as it was signed.
        fileprivate(set) var isOurs = false
        /// Who signed its program, when Apple vouches for that.
        fileprivate(set) var developer: PluginDeveloper?
        fileprivate(set) var isOn = true
        fileprivate(set) var status = PluginSupervisor.Status.idle
        @ObservationIgnored fileprivate var file: WatchedFile?
        /// The settings file as it was read, so that saving one value keeps the rest.
        @ObservationIgnored fileprivate var settings: [String: JSON] = [:]

        /// The values of its fields, by id, without the secret ones.
        fileprivate(set) var values: [String: String] = [:]
        /// The secret ones, once they were read.
        fileprivate(set) var secrets: [String: String] = [:]
        /// Whether they were, so that one that is missing is known to be.
        fileprivate(set) var hasReadSecrets = false
        /// The secret fields macOS did not let the app read.
        fileprivate(set) var unreadable: Set<String> = []
        /// Whether those are being read again at the user's word.
        fileprivate(set) var isReadingAgain = false
        /// Bumped by every change, so that values gathered before it are not taken for the latest.
        @ObservationIgnored fileprivate var revision = 0

        /// What its status rows say; nil until it has answered.
        fileprivate(set) var standing: Result<[String: PluginSettings.Answer], StandingProblem>?
        fileprivate(set) var isAsking = false
        @ObservationIgnored fileprivate var asks = 0
        /// The button whose work is under way.
        fileprivate(set) var pressed: String?
        /// What came of the last button, when it failed.
        fileprivate(set) var pressProblem: PressProblem?

        /// Nil until it was read, and when its manifest cannot be used.
        fileprivate(set) var logo: NSImage?
        /// Stands for it at the size of text, in the color of that; nil for one that has none.
        fileprivate(set) var mark: NSImage?
        /// Finds its tickets in a text; nil until its patterns have been tried.
        fileprivate(set) var tickets: TicketMatcher?
        /// What the plugin last filled the blanks of its patterns with.
        @ObservationIgnored fileprivate var blanks: [String: [String]] = [:]
        @ObservationIgnored fileprivate var filledAt: Date?
        /// Has the plugin fill them again from time to time, while it runs.
        @ObservationIgnored fileprivate var filling: Task<Void, Never>?

        fileprivate init(id: String, supervisor: PluginSupervisor?, problem: String?) {
            self.id = id
            self.supervisor = supervisor
            self.problem = problem
        }

        var name: String { supervisor?.plugin.manifest.name ?? id }
        var version: String? { supervisor?.plugin.manifest.version }
        var maker: String? { supervisor?.plugin.manifest.maker }
        var summary: String? { supervisor?.plugin.manifest.description }
    }

    private(set) var entries: [Entry] = []

    /// A folder with a plugin in it, and what stands against starting it.
    struct Source: Sendable {
        var folder: URL
        var programFolder: URL?
        /// Whether the user installed it from a file.
        var isInstalled = false
        /// Whether it came with the app, which is what gets it the app's accounts.
        var isBundled = false
        var objection: @Sendable () -> String? = { nil }
    }

    /// The tokens of an account of the app's; nil when the user is not signed in.
    @ObservationIgnored var tokens: (PluginAccount) async -> AccountStore.Tokens? = { _ in nil }
    /// A plugin says that an account was kept out of something.
    @ObservationIgnored var onRefused: (PluginAccount, JSON) -> Void = { _, _ in }
    /// Called when there may be tickets to find that could not be before: a
    /// plugin is ready or was turned on, or an account has changed.
    @ObservationIgnored var onTicketsReady: () -> Void = {}
    @ObservationIgnored private let sources: () -> [Source]
    @ObservationIgnored private let folders: PluginFolders
    /// What is wrong with plugins that have no log of their own, as they cannot be started.
    @ObservationIgnored let problems: PluginLog
    @ObservationIgnored private let settingsFolder: URL
    @ObservationIgnored private let patience: PluginSupervisor.Patience
    @ObservationIgnored private let secrets: SecretCache

    /// Does nothing until `start`.
    init(
        sources: @escaping () -> [Source] = { bundled + added },
        folders: PluginFolders = PluginFolders(root: ShellIntegration.standard.root.appendingPathComponent("plugins")),
        settingsFolder: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ttyrant/plugins"),
        patience: PluginSupervisor.Patience = .init(),
        secrets: SecretStore = KeychainSecrets(service: KeychainSecrets.pluginService)
    ) {
        self.sources = sources
        self.folders = folders
        problems = folders.problems
        self.settingsFolder = settingsFolder
        self.patience = patience
        self.secrets = SecretCache(secrets)
    }

    /// The plugins that come with the app. Goes by their ids, so another put
    /// in the same folder is not looked at.
    static var bundled: [Source] {
        let app = Bundle.main.bundleURL
        #if DEBUG
        if app.pathExtension != "app" {
            // `swift run`: the manifests are in the sources and the programs beside this one.
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            return BundledPlugins.ids.map {
                Source(
                    folder: root.appendingPathComponent("Plugins/\($0)"),
                    programFolder: Bundle.main.executableURL?.deletingLastPathComponent(), isBundled: true)
            }
        }
        #endif
        return bundled(in: app)
    }

    static func bundled(in app: URL) -> [Source] {
        BundledPlugins.ids.map {
            Source(
                folder: BundledPlugins.folder(in: app).appendingPathComponent($0), isBundled: true,
                objection: { BundledPlugins.problem(in: app) })
        }
    }

    /// A debug build also takes the plugins in the folder `TTYRANT_PLUGINS_DIR`
    /// names. None can take the place of a bundled one: that comes first.
    private static var added: [Source] {
        #if DEBUG
        if let folder = ProcessInfo.processInfo.environment["TTYRANT_PLUGINS_DIR"] {
            return plugins(in: URL(fileURLWithPath: folder))
        }
        #endif
        return []
    }

    func start() {
        let folders = folders
        PluginInstaller(folders: folders).clearIncoming()
        DispatchQueue.global(qos: .utility).async { folders.endLeftovers() }
        for source in sources() + installed { add(source) }
        sort()
    }

    private func sort() {
        entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func add(_ source: Source) {
        let entry = makeEntry(source)
        // The first of two with one id is the one there is.
        guard !entries.contains(where: { $0.id == entry.id }) else { return }
        entry.isInstalled = source.isInstalled
        if source.isInstalled { entry.developer = PluginInstaller.developer(of: source.folder) }
        entries.append(entry)
        if let supervisor = entry.supervisor {
            let plugin = supervisor.plugin
            if source.isBundled {
                Task { [weak entry] in
                    let isIntact = await BundledPlugins.ask(source.objection) == nil
                    entry?.isOurs = isIntact
                }
            }
            Task { [weak entry] in
                let (logo, mark) = await Task.detached(priority: .utility) { (plugin.logo(), plugin.mark()) }.value
                entry?.logo = logo.flatMap(NSImage.init(data:))
                entry?.mark = mark.flatMap(NSImage.init(data:)).flatMap { $0.isValid ? $0 : nil }
            }
            if !plugin.manifest.ticketPatterns.isEmpty { Task { await prepareMatcher(of: entry) } }
            let file = WatchedFile(
                url: settingsFolder.appendingPathComponent("\(entry.id)/settings.json"), format: .pluginSettings
            ) { [weak self, weak entry] data in
                guard let entry, entry.read(data) else { return }
                self?.changed(entry)
            }
            entry.file = file
            file.start()
            keepFilled(entry)
        }
    }

    /// Tries the patterns with what fills their blanks now.
    private func prepareMatcher(of entry: Entry) async {
        guard let supervisor = entry.supervisor else { return }
        let patterns = supervisor.plugin.manifest.ticketPatterns
        let blanks = entry.blanks
        let matcher = await Task.detached(priority: .utility) { TicketMatcher(patterns, blanks: blanks) }.value
        // Filled anew since: that one is the one to use.
        guard blanks == entry.blanks else { return }
        for (index, refusal) in matcher.refusals.sorted(by: { $0.key < $1.key })
        where entry.tickets?.refusals[index] != refusal {
            supervisor.log.note("TTYrant was given the pattern \"\(patterns[index].label)\", which is not used: \(refusal.sentence)")
        }
        entry.tickets = matcher
        onTicketsReady()
    }

    /// How long what fills the blanks is used before the plugin is asked again.
    private static let fillTime: TimeInterval = 60 * 60

    /// Fills the blanks of its patterns with what was saved, if that is of the
    /// settings it has now.
    private func keepFilled(_ entry: Entry) {
        entry.filling?.cancel()
        entry.filling = nil
        let saved = entry.isOn && entry.mayBeSignedIn ? folders.savedBlanks(of: entry.id) : nil
        let usable = saved.flatMap { $0.settings == entry.values ? $0 : nil }
        entry.filledAt = usable?.at
        fill(entry, with: usable?.blanks ?? [:])
        refill(entry)
    }

    /// Has the plugin fill the blanks when that was a while ago, and every
    /// hour. Only while it runs: it is not started for this, as that has its
    /// secrets read, which a launch must not do.
    private func refill(_ entry: Entry) {
        guard entry.filling == nil, entry.isOn, entry.mayBeSignedIn, let supervisor = entry.supervisor,
            supervisor.status == .running, let source = TicketSource(supervisor),
            supervisor.plugin.manifest.ticketPatterns.contains(where: { !$0.blanks.isEmpty })
        else { return }
        entry.filling = Task { [weak self, weak entry] in
            // Slower each time: a sign-in that is refused is not to be tried every minute.
            var retry: TimeInterval = 60
            while !Task.isCancelled {
                // A time ahead of the clock's says nothing.
                let age = entry?.filledAt.map { -$0.timeIntervalSinceNow } ?? .infinity
                var delay = age < 0 ? 0 : Self.fillTime - age
                if delay <= 0 {
                    guard supervisor.status == .running else { break }
                    do {
                        let blanks = try await source.blanks()
                        guard !Task.isCancelled, let self, let entry else { return }
                        entry.filledAt = Date()
                        folders.save(SavedBlanks(blanks: blanks, settings: entry.values, at: Date()), of: entry.id)
                        fill(entry, with: blanks)
                        retry = 60
                        delay = Self.fillTime
                    } catch {
                        // Starting it had the secrets read, and there may be none.
                        guard entry?.mayBeSignedIn == true else { break }
                        delay = retry
                        retry = min(retry * 2, Self.fillTime)
                    }
                }
                try? await Task.sleep(for: .seconds(delay))
            }
            // One that was canceled has been replaced.
            if !Task.isCancelled { entry?.filling = nil }
        }
    }

    private func fill(_ entry: Entry, with blanks: [String: [String]]) {
        guard blanks != entry.blanks else { return }
        entry.blanks = blanks
        Task { await prepareMatcher(of: entry) }
    }

    /// The plugins in a folder, each in one of its own.
    static func plugins(in folder: URL) -> [Source] {
        let found = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return (found ?? []).filter(\.hasDirectoryPath).sorted { $0.path < $1.path }.map { Source(folder: $0) }
    }

    private var installed: [Source] {
        Self.plugins(in: folders.installed).map { Source(folder: $0.folder, isInstalled: true) }
    }

    // MARK: Installing

    /// Unpacks an archive and checks the plugin in it, for the user to agree to.
    func examine(_ archive: URL) async throws -> PluginPackage {
        let taken = Set(entries.filter { !$0.isInstalled }.map(\.id))
        let installer = PluginInstaller(folders: folders, isPicture: { NSImage(data: $0)?.isValid == true })
        do {
            return try await Task.detached { try installer.examine(archive, taken: taken) }.value
        } catch {
            note(error, of: archive.lastPathComponent)
            throw error
        }
    }

    /// Installs what the user agreed to. An update keeps the settings.
    func install(_ package: PluginPackage) async throws {
        let installer = PluginInstaller(folders: folders)
        try await change(package.plugin.manifest.id) { try installer.install(package) }
    }

    private func note(_ error: any Error, of name: String) {
        guard let detail = (error as? PluginManifest.Problem)?.detail else { return }
        problems.note("\(name): \(detail)")
    }

    func discard(_ package: PluginPackage) {
        let installer = PluginInstaller(folders: folders)
        Task.detached { installer.discard(package) }
    }

    /// Removes a plugin the user installed, with its settings, secrets and data.
    func remove(_ entry: Entry) async throws {
        guard entry.isInstalled else { return }
        let installer = PluginInstaller(folders: folders)
        let id = entry.id
        try await change(id) { try installer.remove(id) }
        for field in entry.form?.fields ?? [] where field.kind == .secret {
            secrets.set(nil, for: Self.account(entry, field))
        }
        try? FileManager.default.removeItem(at: settingsFolder.appendingPathComponent(id))
    }

    /// Stops an installed plugin, changes its files and shows what is there then, also when the change failed.
    private func change(_ id: String, _ work: @escaping @Sendable () throws -> Void) async throws {
        let old = entries.first { $0.id == id }
        old?.file?.flush()
        old?.filling?.cancel()
        // Else a change of its settings turns it on again.
        old?.file?.stop()
        old?.file = nil
        let supervisor = old?.supervisor
        let result = await Task.detached {
            if let supervisor {
                PluginSupervisor.stopForQuit([supervisor], within: 2)
                // What it still had to write to its log is written before that goes.
                await supervisor.log.prepareToShow()
            }
            return Result { try work() }
        }.value
        entries.removeAll { $0.id == id }
        if let source = installed.first(where: { $0.folder.lastPathComponent == id }) { add(source) }
        sort()
        try result.get()
    }

    private func makeEntry(_ source: Source) -> Entry {
        do {
            let plugin = try Plugin(folder: source.folder, programFolder: source.programFolder)
            if !source.isBundled, let problem = plugin.manifest.accountProblem {
                return Entry(id: plugin.manifest.id, supervisor: nil, problem: "\(problem)")
            }
            // Told of changes on any thread; what the status is by then is read on this one.
            let owner = Owner()
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            let supervisor = PluginSupervisor(
                plugin, isOn: true, folders: folders, appVersion: version, patience: patience,
                objection: source.objection, settings: { await owner.settings() },
                accounts: { await owner.accounts() },
                onRefused: { account, refusal in Task { @MainActor in owner.store?.onRefused(account, refusal) } },
                onChange: { Task { @MainActor in owner.showStatus() } })
            let entry = Entry(id: plugin.manifest.id, supervisor: supervisor, problem: nil)
            owner.entry = entry
            owner.store = self
            return entry
        } catch {
            let id = source.folder.lastPathComponent
            note(error, of: id)
            return Entry(id: id, supervisor: nil, problem: "\(error)")
        }
    }

    /// Who a supervisor belongs to, made before either.
    @MainActor private final class Owner {
        weak var entry: Entry?
        weak var store: PluginStore?

        func showStatus() {
            guard let entry else { return }
            entry.showStatus()
            store?.refill(entry)
        }

        func settings() async -> [String: JSON] {
            guard let entry, let store else { return [:] }
            return await store.handed(to: entry)
        }

        func accounts() async -> [String: JSON] {
            guard let entry, let store else { return [:] }
            var accounts: [String: JSON] = [:]
            for account in entry.supervisor?.plugin.manifest.accounts ?? [] {
                guard let tokens = await store.tokens(account) else { continue }
                var fields = ["token": JSON.string(tokens.token)]
                fields["fallbackToken"] = tokens.fallback.map(JSON.string)
                accounts[account.rawValue] = .object(fields)
            }
            return accounts
        }
    }

    func turn(_ entry: Entry, on: Bool) {
        guard on != entry.isOn else { return }
        entry.settings["enabled"] = .bool(on)
        entry.save()
        entry.show(isOn: on)
        keepFilled(entry)
        if on { onTicketsReady() }
    }

    /// Whether a plugin that has tickets is on, from the start and not only once it can be asked.
    var hasTickets: Bool {
        entries.contains { $0.isOn && $0.supervisor?.plugin.manifest.declares(nil, for: PluginRole.tickets.rawValue) == true }
    }

    /// Whether a plugin is on and its ticket patterns are still being prepared.
    func isStartingTickets(_ id: String) -> Bool {
        entries.contains {
            $0.id == id && $0.isOn && $0.tickets == nil && $0.supervisor?.plugin.manifest.ticketPatterns.isEmpty == false
        }
    }

    /// Those that are on and find tickets.
    var ticketPlugins: [TicketPlugin] {
        entries.compactMap { entry -> TicketPlugin? in
            guard entry.isOn, let matcher = entry.tickets, let supervisor = entry.supervisor,
                let source = TicketSource(supervisor)
            else { return nil }
            var plugin = TicketPlugin(
                id: entry.id, name: entry.name, matcher: matcher,
                resolve: { try await source.resolve($0, from: $1, remote: $2) }, ticket: { try await source.ticket($0) },
                note: { supervisor.log.note($0) })
            if source.readsComments { plugin.comments = { try await source.comments(on: $0) } }
            if source.changesStatus {
                plugin.moves = { try await source.moves(of: $0) }
                plugin.move = { try await source.move($0, by: $1) }
            }
            if source.addsComments { plugin.addComment = { try await source.addComment($1, to: $0, under: $2) } }
            plugin.replies = source.replies
            plugin.describe = { Self.describe($0, entry) }
            return plugin
        }
    }

    /// A token was renewed, or the user signed in or out: tells the plugins that run.
    func accountsChanged() {
        let supervisors = entries.compactMap(\.supervisor)
        Task {
            await withTaskGroup { group in
                for supervisor in supervisors { group.addTask { await supervisor.updateAccounts() } }
            }
            onTicketsReady()
        }
    }

    // MARK: Settings

    private static func account(_ entry: Entry, _ field: SettingField) -> String { "\(entry.id)/\(field.id)" }

    /// Takes a value the user set; empty for none. A running plugin hears of it at once.
    func set(_ value: String, for field: SettingField, of entry: Entry) {
        if field.kind == .secret {
            entry.unreadable.remove(field.id)
            entry.secrets[field.id] = value
            // Written also when it is the same, which makes the entry this app's own.
            guard secrets.set(value, for: Self.account(entry, field)) else { return }
        } else {
            guard value != entry.values[field.id] ?? "" else { return }
            entry.store(value, for: field)
        }
        changed(entry)
    }

    /// Reads the secrets for the form to show, which may wait for macOS's
    /// prompt. The plugin hears of those that could not be read before.
    func loadSecrets(of entry: Entry) async {
        let wasUnreadable = !entry.unreadable.isEmpty
        await readSecrets(of: entry)
        guard wasUnreadable, entry.unreadable.isEmpty else { return }
        if let supervisor = entry.supervisor, supervisor.isUp { supervisor.update(await handed(to: entry)) }
        keepFilled(entry)
        // What was waiting for them can be asked now.
        onTicketsReady()
        if entry.isSignedIn || entry.standing != nil { await ask(entry) }
    }

    /// Why a plugin, by its id, was not given a secret of its own that may well be there.
    func signInTrouble(of id: String) -> SignInTrouble? {
        guard let entry = entries.first(where: { $0.id == id }), entry.isOn, !entry.unreadable.isEmpty else { return nil }
        return SignInTrouble(
            message: "The \(entry.ownAccount?.name ?? entry.name) sign-in could not be read from the Keychain.",
            isBusy: entry.isReadingAgain, tryAgain: { Task { await self.readAgain(entry) } })
    }

    private func readAgain(_ entry: Entry) async {
        guard !entry.isReadingAgain else { return }
        entry.isReadingAgain = true
        await loadSecrets(of: entry)
        entry.isReadingAgain = false
    }

    private func readSecrets(of entry: Entry) async {
        for field in entry.form?.fields ?? [] where field.kind == .secret {
            do {
                let value = try await secrets.secret(Self.account(entry, field)) ?? ""
                entry.unreadable.remove(field.id)
                if entry.secrets[field.id] != value { entry.secrets[field.id] = value }
            } catch {
                entry.unreadable.insert(field.id)
                entry.supervisor?.log.note("TTYrant could not read \"\(field.label)\" from the Keychain.")
            }
        }
        if !entry.hasReadSecrets { entry.hasReadSecrets = true }
    }

    // MARK: Its account

    /// Takes what the user signs in with, all at once, so that a secret never
    /// goes with half of what was typed. Whether it is right, the plugin says.
    func signIn(to entry: Entry, with values: [String: String]) async {
        for field in entry.form?.account?.fields ?? [] {
            // A pasted secret often has a line break after it.
            let value = (values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if field.kind == .secret {
                entry.unreadable.remove(field.id)
                entry.secrets[field.id] = value
                _ = secrets.set(value, for: Self.account(entry, field))
            } else {
                entry.store(value, for: field)
            }
        }
        await accountChanged(entry)
    }

    /// Forgets the secrets. The rest stays, for the next sign-in.
    func signOut(of entry: Entry) async {
        for field in entry.form?.account?.fields ?? [] where field.kind == .secret {
            entry.unreadable.remove(field.id)
            entry.secrets[field.id] = ""
            _ = secrets.set(nil, for: Self.account(entry, field))
        }
        await accountChanged(entry)
    }

    private func accountChanged(_ entry: Entry) async {
        entry.revision += 1
        entry.standing = nil
        // Another user of the same site can see other projects.
        folders.save(nil, of: entry.id)
        if let supervisor = entry.supervisor, supervisor.isUp { supervisor.update(await handed(to: entry)) }
        keepFilled(entry)
        if entry.isSignedIn { await ask(entry) }
        // What was waiting for it can be asked now.
        onTicketsReady()
    }

    /// The values the plugin is given: its own only, each checked.
    private func handed(to entry: Entry) async -> [String: JSON] {
        guard let form = entry.form else { return [:] }
        while true {
            let revision = entry.revision
            await readSecrets(of: entry)
            // Changed while the Keychain was read: gather them again.
            guard revision == entry.revision else { continue }
            return form.handed(entry.allValues)
        }
    }

    private func changed(_ entry: Entry) {
        entry.revision += 1
        defer { keepFilled(entry) }
        guard let supervisor = entry.supervisor, supervisor.isUp else { return }
        Task {
            supervisor.update(await handed(to: entry))
            if entry.standing != nil { await ask(entry) }
        }
    }

    /// Has the plugin say what its status rows show, starting it if need be.
    func ask(_ entry: Entry) async {
        guard let form = entry.form, form.hasStatus, entry.isOn, !entry.canRestart, let supervisor = entry.supervisor
        else { return }
        entry.asks += 1
        let ask = entry.asks
        entry.isAsking = true
        let standing: Result<[String: PluginSettings.Answer], StandingProblem>
        do {
            standing = .success(form.answers(try await supervisor.call(PluginSettings.status)))
        } catch {
            standing = .failure(.init(text: Self.describe(error, entry)))
        }
        // Asked again since: that answer is the one to show.
        guard ask == entry.asks else { return }
        entry.isAsking = false
        // Left the page, which asks again when it is back.
        if !Task.isCancelled { entry.standing = standing }
    }

    func press(_ button: PluginSettings.Request, of entry: Entry) {
        guard entry.pressed == nil, let supervisor = entry.supervisor else { return }
        entry.pressed = button.id
        entry.pressProblem = nil
        Task {
            do {
                _ = try await supervisor.call(PluginSettings.press, ["button": .string(button.id)])
            } catch {
                entry.pressProblem = PressProblem(button: button.id, text: Self.describe(error, entry))
            }
            entry.pressed = nil
            await ask(entry)
        }
    }

    struct PressProblem: Equatable {
        /// The id of the button, for the message to show beside it.
        var button: String
        var text: String
    }

    struct StandingProblem: Error, Equatable {
        var text: String
    }

    /// Why the plugin did not answer, for the user.
    private static func describe(_ error: any Error, _ entry: Entry) -> String {
        if let error = error as? TicketSource.BadAnswer {
            let what = "TTYrant could not read what \(entry.name) answered."
            return error.mayHaveChanged ? "\(what) It is not known whether it went through." : what
        }
        guard let error = error as? PluginError else { return error.localizedDescription }
        let (what, outcome): (String, PluginError.Outcome) =
            switch error {
            case .notDeclared: ("\(entry.name) cannot do this.", .notSent)
            case .off: ("\(entry.name) is off.", .notSent)
            case .refused(_, let message): (message, .nothingChanged)
            case .timedOut(let outcome): ("\(entry.name) took too long.", outcome)
            case .canceled(let outcome): ("Canceled.", outcome)
            case .ended(.unfit(let reason), let outcome): (reason, outcome)
            case .ended(_, let outcome): ("\(entry.name) stopped working.", outcome)
            case .busy: ("\(entry.name) is busy.", .notSent)
            case .tooFarBehind(let outcome): ("\(entry.name) sent too much at once.", outcome)
            }
        return outcome == .unknown ? "\(what) It is not known whether it went through." : what
    }

    /// Stops them as the app quits. Waits for them, half a second at most.
    func stopForQuit() {
        for entry in entries {
            entry.filling?.cancel()
            entry.file?.flush()
        }
        secrets.flush()
        PluginSupervisor.stopForQuit(entries.compactMap(\.supervisor))
    }
}

extension PluginStore.Entry {
    /// Whether a value of a field is not what it was.
    fileprivate func read(_ data: Data?) -> Bool {
        settings = data.flatMap { try? JSONDecoder().decode([String: JSON].self, from: $0) } ?? [:]
        show(isOn: settings["enabled"] != false)
        let read = form?.values(from: settings["settings"]) ?? [:]
        guard read != values else { return false }
        values = read
        return true
    }

    fileprivate func save() {
        if let data = try? JSONEncoder().encode(settings) { file?.write(data) }
    }

    /// Keeps what the file has besides the plugin's fields, but never a secret.
    fileprivate func store(_ value: String, for field: SettingField) {
        values[field.id] = value.isEmpty ? nil : value
        var stored: [String: JSON] = [:]
        if case .object(let old) = settings["settings"] { stored = old }
        stored[field.id] = form?.stored(value, for: field)
        for field in form?.fields ?? [] where field.kind == .secret { stored[field.id] = nil }
        settings["settings"] = .object(stored)
        save()
    }

    /// The settings it declares.
    var form: PluginSettings? { supervisor?.plugin.manifest.settings }

    var allValues: [String: String] { values.merging(secrets) { _, secret in secret } }

    /// The app's accounts it uses. One that is off uses none.
    var accounts: [PluginAccount] { isOn ? supervisor?.plugin.manifest.accounts ?? [] : [] }

    /// Whether there are settings to show. One that is off keeps them out of sight.
    var hasSettings: Bool { isOn && form?.groups.contains { !$0.items.isEmpty } == true }

    /// The account it adds to the Accounts page.
    var ownAccount: PluginSettings.Account? { isOn ? form?.account : nil }

    /// Whether there is all it takes to sign in to its account. Known once the secrets were read.
    var isSignedIn: Bool { form?.isSignedIn(allValues) ?? false }

    /// What can be said of that without reading a secret. True of a plugin without an account.
    fileprivate var mayBeSignedIn: Bool {
        form?.account?.fields.allSatisfy { field in
            if field.kind == .secret { return !hasReadSecrets || !field.isRequired || secrets[field.id]?.isEmpty == false }
            return !field.isRequired || values[field.id]?.isEmpty == false
        } ?? true
    }

    /// Whether the user should look at it.
    var needsAttention: Bool { problem != nil || canRestart }

    fileprivate func show(isOn: Bool) {
        self.isOn = isOn
        supervisor?.turn(on: isOn)
        showStatus()
    }

    fileprivate func showStatus() {
        if let supervisor, status != supervisor.status { status = supervisor.status }
    }

    var abilities: [String] { supervisor?.plugin.manifest.abilities(refusals: tickets?.refusals ?? [:]) ?? [] }

    /// How it is doing, in words.
    var statusText: String {
        if let problem { return problem }
        return switch status {
        case .off: "Off"
        case .idle: supervisor?.plugin.manifest.program == nil ? "On" : "Starts when it is needed"
        case .starting: "Starting…"
        case .running: "Running"
        case .stopped(.unfit(let reason)): reason
        case .stopped(let ending): "\(name) stopped working. \(ending.sentence)"
        }
    }

    var canRestart: Bool {
        if case .stopped = status { true } else { false }
    }
}

extension PluginManifest {
    /// What its program can do, in a few words each; empty without one. `refusals` has the patterns the app
    /// does not use, by their index.
    func abilities(refusals: [Int: TicketMatcher.Refusal] = [:]) -> [String] {
        guard program != nil else { return [] }
        // True of every program, whatever the plugin declares: nothing holds it back.
        var abilities = ["Read and change your files, and use the network"]
        guard declares(nil, for: "tickets") else { return abilities }
        let places = ticketPatterns.enumerated().filter { refusals[$0.offset] == nil }
            .reduce(into: Set<TicketPattern.Place>()) { $0.formUnion($1.element.places) }
        // What the user pastes to add a ticket is theirs to know of.
        let names = TicketPattern.Place.allCases.filter(places.contains).compactMap(\.name)
        abilities.append(
            names.isEmpty
                ? "Look up tickets"
                : "Find tickets in \(names.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))")
        for (capability, ability) in [
            ("search", "Search tickets"), ("comments.read", "Read comments on tickets"),
            ("comments.add", "Add comments to tickets"), ("comments.reply", "Reply to comments on tickets"),
            ("status.change", "Change the status of tickets"),
        ] where declares(capability, for: "tickets") {
            abilities.append(ability)
        }
        return abilities
    }
}

extension TicketPattern.Place {
    fileprivate var name: String? {
        switch self {
        case .prompt: "your messages to Claude"
        case .branch: "branch names"
        case .title: "pull request titles"
        case .pasted: nil
        }
    }
}

extension TicketMatcher.Refusal {
    fileprivate var sentence: String {
        switch self {
        case .matchesTooMuch: "it matches too much ordinary text."
        case .tooSlow: "it takes too long."
        case .invalid: "it is not a valid regular expression."
        }
    }
}
