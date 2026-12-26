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

    var body: some View {
        Section {
            HStack {
                Button("Open Config File") {
                    store.ensureFileExists()
                    openFile(AppearanceStore.fileURL)
                }
                Spacer()
                if let defaults {
                    Button("Restore Defaults") { store.edit { $0 = defaults($0) } }
                        .disabled(store.appearance == defaults(store.appearance))
                }
            }
        }
    }
}

/// How every terminal acts. How it looks is the theme's, on the Appearance page.
struct TerminalSettingsPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

    private var copiesOnSelect: Binding<Bool> { store.setting(\.copyOnSelect) }

    private var scrollbackNote: String {
        let memory = "Every 1,000 lines take 1 to 2 MB in each terminal, more in a wide one: a million take 1 to 2 GB."
        return appearance.scrollbackIsUnlimited
            ? "Each terminal keeps every line until it is cleared, to scroll back to and to search, in memory only. \(memory) Turning this off drops all but the newest \(appearance.scrollbackLines.formatted()) at once."
            : "What each terminal keeps to scroll back to and to search, in memory only. Past that, the oldest lines are gone for good. \(memory) A lower number drops the oldest at once."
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
                Toggle("Unlimited", isOn: store.setting(\.scrollbackIsUnlimited))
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

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultTerminal)
        }
    }
}
