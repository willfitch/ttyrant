import Accounts
import AppKit
import GitHubAPI
import Observation
import TTYrantKit

/// A sign-in could not be read, the app's to GitHub or a plugin's own, and
/// what the user can do about it.
struct SignInTrouble {
    var message = AccountError.unreadable.localizedDescription
    /// What came of using the GitHub CLI's sign-in instead.
    var detail: String?
    /// It is being read again.
    var isBusy = false
    /// Reads it again, for which macOS may ask the user.
    var tryAgain: () -> Void = {}
    /// Uses the GitHub CLI's sign-in until the app quits; nil once that had none to give.
    var useCLI: (() -> Void)?
}

/// The accounts the user signs in to, as Settings shows them.
///
/// Nothing is read from the Keychain until it is asked for, so a launch
/// never puts up macOS's prompt.
@MainActor
@Observable
final class AccountStore {
    enum Work: Equatable {
        case signingIn, checking, signingOut
    }

    /// Where a sign-in was begun.
    enum Place { case settings, welcome }

    /// Nil until it was read.
    private(set) var gitHub: GitHubAccount.Standing?
    /// What is under way.
    private(set) var work: Work?
    /// What went wrong last, for the user.
    var problem: String? { failure?.localizedDescription }
    private(set) var failure: AccountError?
    /// There may be a sign-in in the Keychain, which did not give it.
    private(set) var isUnreadable = false
    /// The user chose the GitHub CLI's sign-in in place of one that cannot be
    /// read. Not saved: it may be another account's.
    private(set) var usesCLIInstead = false
    /// The user chose it, and there was none.
    private var cliHasNone = false
    /// The organizations that kept TTYrant out since it was opened, the last
    /// refusal of each, by name.
    private(set) var refusals: [GitHubRefusal] = []
    /// The user approved TTYrant in the browser.
    @ObservationIgnored var onSignedIn: (Place) -> Void = { _ in }

    /// `token()` may give another one now.
    @ObservationIgnored var onTokenChanged: () -> Void = {}

    @ObservationIgnored private let account: GitHubAccount
    @ObservationIgnored private let cli: GitHubCLI
    @ObservationIgnored private var isListening = false
    // Only the latest of each is taken: what began before it may end after it.
    @ObservationIgnored private var works = 0
    @ObservationIgnored private var reads = 0

    init(
        account: GitHubAccount = GitHubAccount(vault: KeychainAccountVault(account: "github")) { page in
            await MainActor.run { NSWorkspace.shared.open(page) }
        },
        cli: GitHubCLI = .standard
    ) {
        self.account = account
        self.cli = cli
    }

    var canSignIn: Bool { account.app.canSignIn }
    /// Where GitHub lists the organizations that have not approved TTYrant.
    var reviewPage: URL { account.app.reviewPage }

    /// What to call GitHub with; nil when there is nothing. The GitHub CLI's
    /// is used only by those who are not signed in here: when a sign-in has
    /// expired or cannot be read, another account must not take its place unseen.
    func token() async -> String? {
        await listen()
        do {
            let token = try await account.token()
            isUnreadable = false
            return token
        } catch AccountError.signedOut {
            isUnreadable = false
            return await cliToken()
        } catch AccountError.unreadable {
            isUnreadable = true
            return usesCLIInstead ? await cliToken() : nil
        } catch {
            return nil
        }
    }

    /// Nil while there is a sign-in to use, or none was missed.
    var trouble: SignInTrouble? {
        guard isUnreadable, !usesCLIInstead else { return nil }
        return SignInTrouble(
            detail: cliHasNone ? "The GitHub CLI is not signed in either." : nil, isBusy: work != nil,
            tryAgain: { Task { await self.checkAgain() } },
            useCLI: cliHasNone ? nil : { Task { await self.useCLIInstead() } })
    }

    /// At the user's word only.
    func useCLIInstead() async {
        guard await cliToken() != nil else {
            cliHasNone = true
            return
        }
        usesCLIInstead = true
        onTokenChanged()
    }

    struct Tokens: Equatable {
        var token: String
        /// The GitHub CLI's, when `token` is not. It may be another user's.
        var fallback: String?
    }

    /// What `token()` gives and, `withFallback`, the GitHub CLI's for an
    /// organization that has approved that and not TTYrant.
    func tokens(withFallback: Bool) async -> Tokens? {
        guard let token = await token() else { return nil }
        guard withFallback else { return Tokens(token: token) }
        let fallback = await cliToken()
        return Tokens(token: token, fallback: fallback == token ? nil : fallback)
    }

    /// Not kept: `gh` may put another in its place at any time.
    private func cliToken() async -> String? {
        await Task.detached { [cli] in cli.token() }.value
    }

    /// Asks GitHub with what `token()` gives and, while `fallsBack` says so,
    /// with the GitHub CLI's where an organization refuses that.
    func client(fallsBack: @escaping @MainActor @Sendable () -> Bool) -> GitHubClient {
        GitHubClient(
            token: { await self.token() },
            fallback: { await fallsBack() ? await self.cliToken() : nil }, budget: GitHubBudget(),
            onRefused: { refusal in Task { @MainActor in self.note(refusal) } })
    }

    /// An organization kept a sign-in out. The GitHub CLI's is not for here to tell of.
    func note(_ refusal: GitHubRefusal) {
        guard !refusal.isGitHubCLI, !refusals.contains(refusal) else { return }
        func name(_ refusal: GitHubRefusal) -> String { refusal.organization?.lowercased() ?? "" }
        refusals = (refusals.filter { name($0) != name(refusal) } + [refusal]).sorted { name($0) < name($1) }
    }

    /// Whose sign-in `token()` gives, in words, for where it is used.
    struct Use: Equatable {
        var text: String
        var isProblem = false
        var needsSignIn = false
    }

    func use(with cli: GitHubCLI.Standing?) -> Use {
        switch gitHub {
        case .signedIn(let login): Use(text: "Signed in as \(login)")
        case .expired(let login):
            Use(text: "The sign-in as \(login) has expired or was revoked.", isProblem: true, needsSignIn: true)
        case .signedOut where cli == .ready: Use(text: "Uses the GitHub CLI's sign-in", needsSignIn: true)
        case .signedOut: Use(text: "Not signed in", needsSignIn: true)
        case nil where work != nil: Use(text: "Checking…")
        case nil where isUnreadable && usesCLIInstead: Use(text: "Uses the GitHub CLI's sign-in until TTYrant quits")
        case nil where isUnreadable: Use(text: AccountError.unreadable.localizedDescription, isProblem: true)
        case nil: Use(text: "Unknown")
        }
    }

    /// Finds out how the account stands, from GitHub too when there is one.
    func check() async {
        guard work == nil else { return }
        await listen()
        await run(.checking) { _ = try await $0.check() }
    }

    /// At the user's word: an organization may have let TTYrant in since, so
    /// each has to refuse again to be told of.
    func checkAgain() async {
        guard work == nil else { return }
        refusals = []
        // The user may have signed in to it since.
        cliHasNone = false
        await check()
        onTokenChanged()
    }

    func signIn(from place: Place = .settings) async {
        await listen()
        if await run(.signingIn, { try await $0.signIn() }) { onSignedIn(place) }
    }

    func cancelSignIn() async { await account.cancelSignIn() }

    func signOut() async { await run(.signingOut) { try await $0.signOut() } }

    /// Whether it worked.
    @discardableResult
    private func run(_ work: Work, _ action: (GitHubAccount) async throws -> Void) async -> Bool {
        works += 1
        let mine = works
        self.work = work
        self.failure = nil
        var failure: AccountError?
        do {
            try await action(account)
        } catch {
            failure = error as? AccountError ?? .unreachable
        }
        await read()
        guard mine == works else { return false }
        self.work = nil
        // The user knows.
        if failure != .canceled { self.failure = failure }
        return failure == nil
    }

    private func read() async {
        reads += 1
        let mine = reads
        let known: Result<GitHubAccount.Standing, any Error>
        do { known = .success(try await account.known()) } catch { known = .failure(error) }
        guard mine == reads else { return }
        let standing = try? known.get()
        isUnreadable = standing == nil
        // What one user is kept out of says nothing of another.
        if let gitHub, gitHub != standing { refusals = [] }
        gitHub = standing
    }

    private func listen() async {
        guard !isListening else { return }
        isListening = true
        await account.onChange { [weak self] in
            Task { @MainActor in
                self?.onTokenChanged()
                await self?.read()
            }
        }
    }
}
