import PluginHost
import SwiftUI
import UniformTypeIdentifiers

/// The plugins in a list, with the chosen one's details beside it.
struct PluginsPane: View {
    let store: PluginStore
    let accounts: AccountStore
    let agents: AgentStore
    let showAccounts: () -> Void
    let openFile: (URL) -> Void

    @Binding var chosen: String?
    @State private var package: PluginPackage?
    @State private var isBusy = false
    /// Why a plugin could not be installed or removed.
    @State private var problem: (title: String, text: String, isLogged: Bool)?

    var body: some View {
        let entry = store.entries.first { $0.id == chosen } ?? store.entries.first
        Group {
            if let entry {
                SettingsListPage(section: .plugins) {
                    PluginList(store: store, chosen: Binding(get: { entry.id }, set: { chosen = $0 }))
                } footer: {
                    installButton
                } details: {
                    PluginDetails(
                        store: store, entry: entry, accounts: accounts, agents: agents, isBusy: isBusy,
                        showAccounts: showAccounts, remove: { remove(entry) }, show: show)
                        // So that one plugin's folds and scroll position are not the next one's.
                        // Not its id: an update is another entry with the same one.
                        .id(ObjectIdentifier(entry))
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsListTitle(section: .plugins)
                    VStack(spacing: 12) {
                        Text("There are no plugins.").foregroundStyle(.secondary)
                        installButton
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .sheet(item: $package) { package in
            PluginInstallSheet(package: package) { agreed in
                self.package = nil
                if agreed { install(package) } else { store.discard(package) }
            }
        }
        .alert(
            problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }),
            actions: {
                Button("OK") {}
                if problem?.isLogged == true { Button("Show Log") { show(store.problems) } }
            },
            message: { Text(problem?.text ?? "") })
    }

    private func show(_ log: PluginLog) {
        Task {
            await log.prepareToShow()
            openFile(log.url)
        }
    }

    private var installButton: some View {
        HStack(spacing: 10) {
            Button("Install from File…", action: chooseFile).disabled(isBusy)
            if isBusy { ProgressView().controlSize(.small) }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose a plugin, as a zip archive."
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let file = panel.url else { return }
        run("“\(file.lastPathComponent)” can’t be installed") { package = try await store.examine(file) }
    }

    private func install(_ package: PluginPackage) {
        run("\(package.plugin.manifest.name) could not be installed") {
            try await store.install(package)
            chosen = package.plugin.manifest.id
        }
    }

    private func remove(_ entry: PluginStore.Entry) {
        run("\(entry.name) could not be removed") { try await store.remove(entry) }
    }

    private func run(_ failure: String, _ work: @escaping @MainActor () async throws -> Void) {
        isBusy = true
        Task {
            do {
                try await work()
            } catch {
                let known = error as? PluginManifest.Problem
                problem = (failure, known?.description ?? error.localizedDescription, known?.detail != nil)
            }
            isBusy = false
        }
    }
}

/// Asks before a plugin is installed, with what is known of it.
struct PluginInstallSheet: View {
    let package: PluginPackage
    let answer: (Bool) -> Void

    var body: some View {
        let manifest = package.plugin.manifest
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                PluginLogo(logo: package.plugin.logo().flatMap(NSImage.init(data:)), size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(package.installed == nil ? "Install \(manifest.name)?" : "Update \(manifest.name)?")
                        .font(.title2.bold())
                    Text(facts).foregroundStyle(.secondary)
                    if let developer = package.developer { SignedBy(developer: developer) }
                }
            }
            if let former = package.formerDeveloper {
                warning(
                    "The version you have was signed by \(former.name). This one was \(package.developer.map { "signed by \($0.name)" } ?? "not").")
            } else if package.developer == nil, manifest.program != nil {
                // Says nothing of Apple: not even a notarized plugin was looked at by anyone there.
                warning("TTYrant could not verify who signed this plugin.")
            }
            if let summary = manifest.description { Text(summary) }
            if manifest.program == nil {
                Text(PluginManifest.runsNothing)
            } else {
                ScrollView { AbilityList(abilities: manifest.abilities(refusals: package.refusals)).padding(12) }
                    .scrollIndicatorsFlash(onAppear: true)
                    .frame(maxHeight: 200)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator) }
            }
            Text("Install it only if you trust where it came from.")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { answer(false) }.keyboardShortcut(.cancelAction)
                Button(package.installed == nil ? "Install" : "Update") { answer(true) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 440)
        // Closed only by its buttons, so that what was unpacked is always seen to.
        .interactiveDismissDisabled()
    }

    private func warning(_ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            IconView(.warning, size: 13).foregroundStyle(.orange)
        }
        .fontWeight(.medium)
    }

    private var facts: String {
        let manifest = package.plugin.manifest
        let version =
            if let old = package.installed?.version, old != manifest.version {
                "Version \(old) to \(manifest.version)"
            } else {
                "Version \(manifest.version)"
            }
        return [manifest.maker, version].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Says what is known and no more: the signature is on the plugin's program,
/// not on its name, icon or description.
private struct SignedBy: View {
    let developer: PluginDeveloper

    var body: some View {
        Badge(
            title: "Program signed by \(developer.name)",
            note: "With a valid Apple certificate. It confirms who signed the program, not that the plugin is safe.")
    }
}

private struct Badge: View {
    let title: String
    let note: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            IconView(.badgeCheck, size: 14).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PluginList: View {
    let store: PluginStore
    @Binding var chosen: String

    var body: some View {
        SettingsList(items: store.entries, chosen: $chosen, name: \.name) { entry in
            PluginLogo(logo: entry.logo, size: 28).opacity(entry.isOn ? 1 : 0.5)
        } note: { entry, isChosen in
            if entry.needsAttention {
                Label("Not working", icon: .warning, size: 11).font(.caption)
            } else if let note = entry.isOn ? entry.version : "Off" {
                SettingsListNote(text: note, isChosen: isChosen)
            }
        }
    }
}

struct PluginLogo: View {
    let logo: NSImage?
    let size: CGFloat

    var body: some View {
        if let logo {
            // On white, as most logos are made for it.
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(.white)
                .frame(width: size, height: size)
                .overlay { Image(nsImage: logo).resizable().scaledToFit().padding(size * 0.14) }
        } else {
            // Not read yet, or a plugin that cannot be used.
            SidebarTile(icon: .plug, color: .gray, size: size)
        }
    }
}

private struct PluginDetails: View {
    let store: PluginStore
    let entry: PluginStore.Entry
    let accounts: AccountStore
    let agents: AgentStore
    let isBusy: Bool
    let showAccounts: () -> Void
    let remove: () -> Void
    let show: (PluginLog) -> Void

    @State private var confirmsRemove = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    PluginLogo(logo: entry.logo, size: 48)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.name).font(.title2.bold())
                        let facts = [entry.maker, entry.version.map { "Version \($0)" }].compactMap { $0 }
                        if !facts.isEmpty {
                            Text(facts.joined(separator: " · ")).foregroundStyle(.secondary)
                        }
                        if entry.isOurs {
                            Badge(title: "Made by TTYrant", note: "It comes with the app.")
                        } else if let developer = entry.developer {
                            SignedBy(developer: developer)
                        }
                    }
                    Spacer(minLength: 0)
                    Toggle(entry.name, isOn: Binding(
                        get: { entry.isOn && entry.supervisor != nil }, set: { store.turn(entry, on: $0) }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .disabled(entry.supervisor == nil)
                        .padding(.top, 4)
                }

                if let summary = entry.summary { Text(summary) }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if entry.needsAttention { IconView(.warning, size: 13).foregroundStyle(.orange) }
                    Text(entry.statusText)
                        .foregroundStyle(entry.needsAttention ? .primary : .secondary)
                }

                HStack {
                    if let supervisor = entry.supervisor {
                        if entry.canRestart { Button("Restart") { supervisor.restart() } }
                    }
                    Button("Show Log") { show(entry.supervisor?.log ?? store.problems) }
                    if entry.isInstalled { Button("Remove…") { confirmsRemove = true }.disabled(isBusy) }
                }

                ForEach(entry.accounts, id: \.self) { account in
                    Divider()
                    PluginAccountRow(account: account, accounts: accounts, agents: agents, showAccounts: showAccounts)
                }

                if let account = entry.ownAccount {
                    Divider()
                    let use = entry.accountUse
                    AccountRow(
                        name: account.name, text: use.text, isProblem: use.isProblem, needsSignIn: use.needsSignIn,
                        showAccounts: showAccounts
                    ) { PluginAccountMark(entry: entry, size: 20) }
                }

                if entry.hasSettings {
                    // The form that scrolls is the page, not this one in it.
                    Form { PluginSettingsRows(store: store, entry: entry) }
                        .formStyle(.grouped)
                        .scrollDisabled(true)
                        .scrollContentBackground(.hidden)
                        // Out to the text around it: a grouped form has margins of its own.
                        .padding(.horizontal, -20)
                        .padding(.vertical, -10)
                }

                if let manifest = entry.supervisor?.plugin.manifest {
                    Divider()
                    if manifest.program == nil {
                        Text(PluginManifest.runsNothing)
                    } else {
                        AbilityList(abilities: entry.abilities)
                    }
                }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
        .loadsSettings(of: entry.hasSettings || entry.ownAccount != nil ? entry : nil, in: store)
        .confirmationDialog("Remove \(entry.name)?", isPresented: $confirmsRemove) {
            Button("Remove", role: .destructive, action: remove)
        } message: {
            Text("Its settings, saved passwords and data are deleted too.")
        }
    }
}

/// An account of the app's that a plugin uses. Signing in is on the Accounts page.
private struct PluginAccountRow: View {
    let account: PluginAccount
    let accounts: AccountStore
    let agents: AgentStore
    let showAccounts: () -> Void

    var body: some View {
        let use = accounts.use(with: agents.gitHub)
        AccountRow(
            name: account.name, text: use.text, isProblem: use.isProblem, needsSignIn: use.needsSignIn,
            showAccounts: showAccounts
        ) { IconView(.gitHub, size: 20) }
        // Later changes are heard of without asking.
        .task { if accounts.gitHub == nil { await accounts.check() } }
    }
}

private struct AccountRow<Logo: View>: View {
    let name: String
    let text: String
    let isProblem: Bool
    let needsSignIn: Bool
    let showAccounts: () -> Void
    @ViewBuilder let logo: Logo

    var body: some View {
        HStack(spacing: 10) {
            logo
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fontWeight(.medium)
                Text(text)
                    .font(.callout)
                    .foregroundStyle(isProblem ? .red : .secondary)
            }
            Spacer(minLength: 0)
            Button(needsSignIn ? "Sign In…" : "Show Account", action: showAccounts)
        }
    }
}

extension PluginManifest {
    /// Said of a plugin without a program, in place of what it can do.
    fileprivate static let runsNothing = "This plugin has no program, so it runs nothing on your Mac."
}

private struct AbilityList: View {
    let abilities: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("This plugin can:").fontWeight(.semibold)
            ForEach(abilities, id: \.self) { ability in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•").foregroundStyle(.secondary)
                    Text(ability)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
