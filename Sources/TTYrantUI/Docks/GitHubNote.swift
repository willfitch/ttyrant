import AppKit
import SwiftUI
import TTYrantKit

/// Stands where pull requests would, or under those last known, when there is
/// no sign-in to GitHub to look them up with: how to get one.
struct GitHubNote: View {
    /// How `gh` stands, the second choice.
    let standing: GitHubCLI.Standing
    /// Nil in a build that cannot sign in.
    var signIn: (() -> Void)?
    /// Whether some are listed, as they last were.
    var hasPulls = false
    var isChecking = false
    var check: () -> Void = {}
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.text(standing, canSignIn: signIn != nil, hasPulls: hasPulls))
                    .foregroundStyle(Color.part(.secondaryText))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                PanelHeaderButton(icon: .dismiss, help: "Dismiss", action: dismiss)
            }
            if let signIn {
                Button("Sign In with GitHub…", action: signIn)
                    .help("Open the Accounts page in Settings")
                    .textSelection(.disabled)
            }
            if let command = standing.remedy {
                if signIn != nil {
                    Text(standing == .missing ? "Or install the GitHub CLI:" : "Or sign in to the GitHub CLI:")
                        .foregroundStyle(Color.part(.secondaryText))
                }
                HStack(spacing: 8) {
                    CopyableCommand(command: command)
                    Button(isChecking ? "Checking…" : "Check Again", action: check)
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.part(.secondaryText))
                        .disabled(isChecking)
                        .help("Look for the GitHub CLI again")
                }
                .textSelection(.disabled)
            }
        }
    }

    static func text(_ standing: GitHubCLI.Standing, canSignIn: Bool, hasPulls: Bool) -> String {
        let gain = hasPulls ? "keep pull requests up to date" : "see pull requests"
        if canSignIn { return "Sign in to GitHub to \(gain)." }
        return standing == .missing
            ? "Install the GitHub CLI to \(gain):" : "Sign in to the GitHub CLI to \(gain):"
    }
}

/// Why something could not be looked up, and where to do something about it.
struct AccessNote: View {
    let message: String
    var page: URL?
    var button = "Open in Browser"
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message)
                    .foregroundStyle(Color.part(.secondaryText))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                PanelHeaderButton(icon: .dismiss, help: "Dismiss", action: dismiss)
            }
            if let page, page.scheme == "https" {
                Button(button) { NSWorkspace.shared.open(page) }
                    .help(page.absoluteString)
            }
        }
        .textSelection(.disabled)
    }
}

/// Says that the sign-in to GitHub could not be read, and offers what to do about it.
struct SignInTroubleNote: View {
    let trouble: SignInTrouble
    /// Nil where it stays for as long as it is so.
    var dismiss: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text([trouble.message, trouble.detail].compactMap(\.self).joined(separator: " "))
                    .foregroundStyle(Color.part(.secondaryText))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let dismiss { PanelHeaderButton(icon: .dismiss, help: "Dismiss", action: dismiss) }
            }
            HStack(spacing: 8) {
                Button("Try Again", action: trouble.tryAgain).help("Read the sign-in from the Keychain again")
                if let useCLI = trouble.useCLI {
                    Button("Use GitHub CLI", action: useCLI)
                        .help("Use the account the GitHub CLI is signed in to until TTYrant quits, also to comment and to move tickets")
                }
            }
            .disabled(trouble.isBusy)
        }
        .textSelection(.disabled)
    }
}

/// A command to run in a terminal; a click copies it.
struct CopyableCommand: View {
    let command: String
    @State private var isCopied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            isCopied = true
        } label: {
            HStack(spacing: 6) {
                Text(command).monospaced()
                IconView(isCopied ? .checkmark : .copy, size: 14)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Copy")
        .accessibilityLabel("Copy \(command)")
        .task(id: isCopied) {
            guard isCopied else { return }
            try? await Task.sleep(for: .seconds(2))
            isCopied = false
        }
    }
}
