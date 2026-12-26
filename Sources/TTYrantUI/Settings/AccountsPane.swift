import Accounts
import SwiftUI
import TTYrantKit

/// Every account TTYrant supports, and the only place to sign in to one.
struct AccountsPane: View {
    let store: AccountStore
    let agents: AgentStore
    let appearance: AppearanceStore
    let plugins: PluginStore
    /// The fallback was turned on here, so its switch stays for a change of mind.
    @State private var hasTurnedOnFallback = false

    var body: some View {
        SettingsPage(section: .accounts) {
            gitHub
            gitHubCLI
            ForEach(plugins.entries) { entry in
                if let account = entry.ownAccount {
                    PluginAccountSection(store: plugins, entry: entry, account: account)
                }
            }
        }
        .task { await store.check() }
        .onChange(of: appearance.appearance.gitHubFallsBackToCLI) { if $1 { hasTurnedOnFallback = true } }
    }

    // MARK: GitHub

    private var gitHub: some View {
        Section {
            HStack(spacing: 10) {
                IconView(.gitHub, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("GitHub").fontWeight(.medium)
                    standing.font(.callout)
                }
                Spacer()
                if store.work != nil { ProgressView().controlSize(.small) }
                buttons
            }
            .padding(.vertical, 2)
            // The standing says that already.
            if let problem = store.problem, store.failure != .unreadable || !store.isUnreadable { ProblemText(problem).textSelection(.enabled) }
            // Signing out here does not sign out of the GitHub CLI.
            if store.gitHub == .signedOut, store.work == nil, agents.gitHub == .ready {
                Text("TTYrant uses the GitHub CLI's sign-in while you are not signed in here. To end that too, run gh auth logout.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if case .signedIn = store.gitHub {
                ForEach(store.refusals, id: \.organization) { refusal in
                    LabeledContent {
                        Link("Open GitHub…", destination: refusal.page ?? store.reviewPage)
                    } label: {
                        let name = refusal.organization ?? "An organization"
                        switch refusal.reason {
                        case .approval:
                            Text("\(name) has not approved TTYrant")
                            Text("An owner has to approve it before it can reach private repositories there.")
                        case .singleSignOn:
                            Text("\(name) uses single sign-on")
                            Text("Give TTYrant access to it on GitHub.")
                        }
                    }
                }
                if showsFallback {
                    Toggle(isOn: appearance.setting(\.gitHubFallsBackToCLI)) {
                        Text("Use the GitHub CLI where TTYrant is not approved")
                        Text("Issues and pull requests an organization keeps from TTYrant are read with the GitHub CLI's sign-in, if it is the same user's. This goes around the organization's decision, so turn it off if its rules do not allow it.")
                    }
                }
            }
        }
    }

    private var showsFallback: Bool {
        hasTurnedOnFallback
            || Self.showsFallback(
                isOn: appearance.appearance.gitHubFallsBackToCLI, isRefused: !store.refusals.isEmpty, cli: agents.gitHub)
    }

    /// Only where it matters: an organization keeps TTYrant out and the GitHub
    /// CLI may get in. Turned off, it can always be turned on again.
    static func showsFallback(isOn: Bool, isRefused: Bool, cli: GitHubCLI.Standing?) -> Bool {
        !isOn || (isRefused && cli == .ready)
    }

    @ViewBuilder private var standing: some View {
        if store.work == .signingIn {
            Text("Approve TTYrant in the browser…").foregroundStyle(.secondary)
        } else {
            switch store.gitHub {
            case nil:
                let use = store.use(with: agents.gitHub)
                Text([use.text, store.trouble?.detail].compactMap(\.self).joined(separator: " "))
                    .foregroundStyle(use.isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            case .signedOut:
                Text(store.canSignIn ? "Not signed in" : "This build of TTYrant cannot sign in to GitHub.")
                    .foregroundStyle(.secondary)
            case .signedIn(let login): Text("Signed in as \(login)").foregroundStyle(.secondary).textSelection(.enabled)
            case .expired(let login):
                Text("The sign-in as \(login) has expired or was revoked.").foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if store.work == .signingIn {
            Button("Cancel") { Task { await store.cancelSignIn() } }
        } else {
            switch store.gitHub {
            case .signedIn:
                Button("Check Again") { Task { await store.checkAgain() } }.disabled(store.work != nil)
                Button("Sign Out") { Task { await store.signOut() } }.disabled(store.work == .signingOut)
            case .expired:
                Button("Sign Out") { Task { await store.signOut() } }.disabled(store.work == .signingOut)
                signIn("Sign In Again")
            case .signedOut: signIn("Sign In with GitHub")
            case nil:
                if let useCLI = store.trouble?.useCLI {
                    Button("Use GitHub CLI", action: useCLI)
                        .help("Use the account the GitHub CLI is signed in to until TTYrant quits")
                        .disabled(store.work != nil)
                }
                Button("Check Again") { Task { await store.checkAgain() } }.disabled(store.work != nil)
            }
        }
    }

    private func signIn(_ title: String) -> some View {
        Button(title) { Task { await store.signIn() } }
            .buttonStyle(.borderedProminent)
            .disabled(!store.canSignIn || store.work == .signingOut)
    }

    // MARK: The GitHub CLI

    private var gitHubCLIStanding: String {
        switch agents.gitHub {
        case nil: "Checking…"
        case .missing: "Not found"
        case .signedOut: "Found, not signed in"
        case .ready: "Found and signed in"
        case .unreachable: "Found, but GitHub could not be reached"
        }
    }

    private var gitHubCLI: some View {
        Section {
            LabeledContent("GitHub CLI") {
                HStack(spacing: 10) {
                    Text(agents.isCheckingGitHub ? "Checking…" : gitHubCLIStanding)
                    Button("Check Again") { agents.checkGitHub() }
                        .disabled(agents.isCheckingGitHub)
                }
            }
            if let command = agents.gitHub?.remedy {
                LabeledContent(agents.gitHub == .missing ? "To install it, run" : "To sign in, run") {
                    CopyableCommand(command: command)
                }
            }
        } footer: {
            Text("Until you sign in to GitHub above, TTYrant uses the GitHub CLI's sign-in to github.com to show pull requests and issues. After that, it is only of use for organizations that keep TTYrant out.")
        }
    }
}
