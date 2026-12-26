import SwiftUI
import TTYrantKit

/// What the config file and the themes' files had that could not be used.
struct AppearanceProblems: View {
    let problems: [String]

    var body: some View {
        if !problems.isEmpty {
            Section("Skipped Entries in Your Files") {
                ForEach(problems, id: \.self) { problem in
                    Label {
                        Text(problem)
                    } icon: {
                        IconView(.warning).foregroundStyle(.yellow)
                    }
                }
            }
        }
    }
}

extension AppearanceStore {
    /// A binding to one of the settings, saved as it changes.
    func setting<Value>(_ path: WritableKeyPath<Appearance, Value>) -> Binding<Value> {
        Binding(get: { self.appearance[keyPath: path] }, set: { value in self.edit { $0[keyPath: path] = value } })
    }
}

/// The last row of each page that edits the config file.
struct AppearanceFileButtons: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void
    /// The settings with this page's part put back to the defaults. Nil when the page has a way of its own.
    var defaults: ((Appearance) -> Appearance)?
    /// Makes that change, for a page that asks about it first.
    var restore: (() -> Void)?

    var body: some View {
        Section {
            HStack {
                Button("Open Config File") {
                    store.ensureFileExists()
                    openFile(AppearanceStore.fileURL)
                }
                Spacer()
                if let defaults {
                    Button("Restore Defaults") {
                        if let restore { restore() } else { store.edit { $0 = defaults($0) } }
                    }
                        .disabled(store.appearance == defaults(store.appearance))
                }
            }
        }
    }
}

/// A change of the settings that ends the unlimited scrollback, and the
/// lines the open terminals lose by it. They can't be brought back, so it
/// waits for a yes.
struct ScrollbackDrop {
    let change: (inout Appearance) -> Void
    let lines: Int

    /// Nil when the change can be made without asking.
    init?(
        from appearance: Appearance, linesOver: (Int) -> Int, change: @escaping (inout Appearance) -> Void
    ) {
        var after = appearance
        change(&after)
        guard appearance.scrollbackIsUnlimited, let limit = after.scrollbackLimit else { return nil }
        lines = linesOver(limit)
        guard lines > 0 else { return nil }
        self.change = change
    }

    var message: String {
        "The oldest \(lines == 1 ? "line" : "\(lines.formatted()) lines") in your open terminals will be gone for good."
    }
}

/// How every terminal acts. How it looks is the theme's, on the Appearance page.
struct TerminalSettingsPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void
    /// How many lines the open terminals would drop if each kept this many.
    let linesOver: (Int) -> Int

    @State private var drop: ScrollbackDrop?
    @State private var asksToDrop = false

    private var appearance: Appearance { store.appearance }

    /// Makes a change, once the user agrees to the lines it drops.
    private func edit(_ change: @escaping (inout Appearance) -> Void) {
        drop = ScrollbackDrop(from: appearance, linesOver: linesOver, change: change)
        if drop == nil { store.edit(change) } else { asksToDrop = true }
    }

    private var isUnlimited: Binding<Bool> {
        Binding(get: { appearance.scrollbackIsUnlimited }, set: { value in edit { $0.scrollbackIsUnlimited = value } })
    }

    private var copiesOnSelect: Binding<Bool> { store.setting(\.copyOnSelect) }

    private var scrollbackNote: String {
        let memory = "Every 1,000 lines take 1 to 2 MB in each terminal, more in a wide one: a million take 1 to 2 GB."
        return appearance.scrollbackIsUnlimited
            ? "Each terminal keeps every line until it is cleared, to scroll back to and to search, in memory. \(memory) Turning this off drops all but the newest \(appearance.scrollbackLines.formatted()) at once."
            : "What each terminal keeps to scroll back to and to search, in memory. Past that, the oldest lines are gone for good. \(memory) A lower number drops the oldest at once."
    }

    var body: some View {
        SettingsPage(section: .terminal) {
            AppearanceProblems(problems: store.problems)

            Section {
                Toggle("Copy text as soon as it is selected", isOn: copiesOnSelect)
            } header: {
                Text("Selection")
            } footer: {
                Text("Selecting text in the terminal replaces what is on the clipboard.")
            }

            Section {
                Toggle("Unlimited", isOn: isUnlimited)
                if !appearance.scrollbackIsUnlimited {
                    CountField(
                        title: "Lines to keep", unit: "lines", value: appearance.scrollbackLines,
                        range: Appearance.scrollbackLinesRange
                    ) { value in store.edit { $0.scrollbackLines = value } }
                }
            } header: {
                Text("Scrollback")
            } footer: {
                Text(scrollbackNote)
            }

            Section {
                Toggle("Save the history of open terminals", isOn: store.setting(\.savesScrollback))
            } footer: {
                Text(
                    "Brings back what each terminal showed when TTYrant opens again. It is stored on this Mac's disk, while terminals work and not only when you quit, where only your account can read it. It is not encrypted and can include secrets that were printed, such as passwords, tokens and keys. Turning this off deletes what was saved."
                )
            }

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultTerminal) {
                edit { $0 = $0.withDefaultTerminal }
            }
        }
        .confirmationDialog("Drop the older lines?", isPresented: $asksToDrop, presenting: drop) { drop in
            Button("Drop Lines", role: .destructive) { store.edit(drop.change) }
        } message: { drop in
            Text(drop.message)
        }
    }
}
